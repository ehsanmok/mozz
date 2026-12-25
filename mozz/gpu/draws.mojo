"""Random choices that a device and the host make identically.

Every trial has its own stream, computed from the seed and the trial number
alone. A device can therefore run millions of trials with no state in memory,
and the host can rebuild any one of them from its number.
"""

from std.bit import count_leading_zeros
from std.builtin.rebind import downcast
from std.memory import MaybeUninit, bitcast
from std.sys import size_of
from std.utils.numerics import FPUtils

from ..derive import _FLOATS, _INTEGERS, _position
from ..rng import _GAMMA, _mix64
from ..source import Source


comptime DeviceValue = ImplicitlyCopyable & Deinitable & RegisterPassable
"""What a value needs to live on a device: plain data without pointers."""


trait Chooser:
    """A source of bounded random numbers, on the host or on a device."""

    def next(mut self, limit: UInt64) -> UInt64:
        """Draw a number from 0 to `limit`, both included.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        ...

    def next_near(mut self, limit: UInt64) -> UInt64:
        """Draw like `next`, but favor small numbers and both ends.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        ...


struct Draws(Chooser, ImplicitlyCopyable, RegisterPassable):
    """The random stream of one trial."""

    var _state: UInt64

    @always_inline
    def __init__(out self, seed: UInt64, trial: UInt64):
        """Start the stream of a trial.

        Args:
            seed:  Seed of the run.
            trial: Number of the trial.
        """
        self._state = _mix64[1](seed ^ _mix64[1](trial * _GAMMA + 1))

    @always_inline
    def bits(mut self) -> UInt64:
        """Draw 64 random bits.

        Returns:
            The bits.
        """
        self._state += _GAMMA
        return _mix64[1](self._state)

    @always_inline
    def next(mut self, limit: UInt64) -> UInt64:
        """Draw a number from 0 to `limit`, both included.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        var bits = self.bits()
        if limit == UInt64.max:
            return bits
        # The bias is below limit / 2^64, far too small to matter here.
        return bits % (limit + 1)

    @always_inline
    def next_near(mut self, limit: UInt64) -> UInt64:
        """Draw like `next`, but favor small numbers and both ends.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        if limit < 16:
            return self.next(limit)
        var bits = self.bits()
        var kind = bits & 15
        if kind == 0:
            return limit - ((bits >> 4) & 1)
        if kind <= 7:
            var width = 64 - UInt64(count_leading_zeros(limit))
            var keep = (bits >> 8) % (width + 1)
            if keep == 0:
                return 0
            return min(limit, self.bits() >> (64 - keep))
        return self.next(limit)


struct TapeWriter(Chooser):
    """Repeats a trial on the host and writes its choices down."""

    var draws: Draws
    """The trial's stream."""
    var tape: List[UInt64]
    """Choices made so far."""

    def __init__(out self, draws: Draws):
        """Start recording.

        Args:
            draws: Stream of the trial to repeat.
        """
        self.draws = draws
        self.tape = List[UInt64]()

    def next(mut self, limit: UInt64) -> UInt64:
        """Draw a number and record it.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        var value = self.draws.next(limit)
        self.tape.append(value)
        return value

    def next_near(mut self, limit: UInt64) -> UInt64:
        """Draw a number, favoring small ones and both ends, and record it.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        var value = self.draws.next_near(limit)
        self.tape.append(value)
        return value


struct SourceChooser[origin: MutOrigin](Chooser):
    """Lets the shrinker's `Source` feed a device generator.

    Parameters:
        origin: Origin of the source.
    """

    var _src: Pointer[Source, Self.origin]

    def __init__(out self, ref[Self.origin] src: Source):
        """Wrap a source.

        Args:
            src: The source.
        """
        self._src = Pointer(to=src)

    def next(mut self, limit: UInt64) -> UInt64:
        """Draw a number.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        return self._src[].choose(limit)

    def next_near(mut self, limit: UInt64) -> UInt64:
        """Draw a number.

        Args:
            limit: Largest result.

        Returns:
            The number.
        """
        return self._src[].choose_near(limit)


trait DeviceArbitrary:
    """A device type that knows how to generate itself.

    Needed only when some combinations of field values are invalid. The code
    runs on the device, so it cannot raise or allocate.
    """

    @staticmethod
    def arbitrary[C: Chooser](mut src: C) -> Self:
        """Generate a value.

        Parameters:
            C: Type of the source.

        Args:
            src: Where to take random choices from.

        Returns:
            A valid value.
        """
        ...


trait _DeviceVector:
    @staticmethod
    def _draw_lanes[C: Chooser](mut src: C) -> Self:
        ...


__extension SIMD(_DeviceVector):
    @staticmethod
    @always_inline
    def _draw_lanes[C: Chooser](mut src: C) -> Self:
        var out = Self(0)
        comptime for lane in range(Int(Self.length)):
            out[lane] = draw_value[Scalar[Self.dtype]](src)
        return out


@always_inline
def draw_value[T: DeviceValue, C: Chooser](mut src: C) -> T:
    """Generate a value of a type from its fields.

    Supports numbers, `Bool`, `SIMD` vectors, and structs of these.

    Parameters:
        T: The type.
        C: Type of the source.

    Args:
        src: Where to take random choices from.

    Returns:
        The value.
    """
    var slot = MaybeUninit[T]()
    _construct(Pointer(to=slot.unsafe_assume_init()), src)
    return slot^.unsafe_assume_init()


@always_inline
def _construct[
    T: AnyType, o: MutOrigin, C: Chooser
](slot: Pointer[T, o], mut src: C):
    """Build a `T` in uninitialized memory. Works on a device."""
    comptime integer = _position[T, _INTEGERS]()
    comptime float = _position[T, _FLOATS]()
    comptime if integer >= 0:
        comptime dtype = _INTEGERS[integer]
        comptime assert dtype.is_integral()
        slot.unsafe_bitcast[Scalar[dtype]]().unsafe_write(
            draw_integer(src, Scalar[dtype].min, Scalar[dtype].max)
        )
    elif float >= 0:
        comptime dtype = _FLOATS[float]
        comptime assert dtype.is_floating_point()
        slot.unsafe_bitcast[Scalar[dtype]]().unsafe_write(
            _draw_float[dtype](src)
        )
    elif T == Bool:
        slot.unsafe_bitcast[Bool]().unsafe_write(src.next(1) == 1)
    elif conforms_to(T, DeviceArbitrary):
        comptime A = downcast[T, DeviceArbitrary & Movable]
        slot.unsafe_bitcast[A]().unsafe_write(A.arbitrary(src))
    elif conforms_to(T, _DeviceVector):
        comptime V = downcast[T, _DeviceVector & Movable]
        slot.unsafe_bitcast[V]().unsafe_write(V._draw_lanes(src))
    elif reflect[T].is_struct() and reflect[T].field_count() > 0:
        comptime types = reflect[T].field_types()
        comptime for i in range(reflect[T].field_count()):
            _construct(
                Pointer(to=reflect[T].field_ref[i](slot[])).unsafe_bitcast[
                    types[i]
                ](),
                src,
            )
    else:
        comptime assert False, (
            "mozz.gpu: cannot derive a generator for this type; implement"
            " DeviceArbitrary for it, or for the struct that contains it"
        )


@always_inline
def draw_integer[
    dtype: DType, C: Chooser
](mut src: C, low: Scalar[dtype], high: Scalar[dtype]) -> Scalar[
    dtype
] where dtype.is_integral():
    """Generate an integer. Shrinks toward 0, or the end nearest it.

    Parameters:
        dtype: Integer type of up to 64 bits.
        C:     Type of the source.

    Args:
        src:  Where to take random choices from.
        low:  Smallest value.
        high: Largest value, included.

    Returns:
        The integer.
    """
    comptime assert size_of[Scalar[dtype]]() <= 8, (
        "mozz.gpu: integers wider than 64 bits are not supported; implement"
        " DeviceArbitrary for the struct that contains one"
    )
    var lo = low.cast[DType.uint64]()
    var hi = high.cast[DType.uint64]()
    comptime if dtype.is_signed():
        if high <= 0:
            return (hi - src.next_near(hi - lo)).cast[dtype]()
        if low < 0:
            if src.next(1) == 1:
                return (0 - src.next_near(0 - lo)).cast[dtype]()
            return src.next_near(hi).cast[dtype]()
    return (lo + src.next_near(hi - lo)).cast[dtype]()


@always_inline
def _draw_float[
    dtype: DType, C: Chooser
](mut src: C) -> Scalar[dtype] where dtype.is_floating_point():
    """Generate a finite float: whole, a quarter step, or any bit pattern."""
    var negative = src.next(1) == 1
    var kind = src.next(3)
    comptime Bits = FPUtils[dtype].uint_type
    comptime WHOLE = UInt64(1) << UInt64(
        min(FPUtils[dtype].mantissa_width(), 24)
    )
    var size: Scalar[dtype]
    if kind <= 1:
        size = src.next_near(WHOLE - 1).cast[Bits]().cast[dtype]()
        if kind == 1:
            size += src.next(3).cast[Bits]().cast[dtype]() * 0.25
    else:
        # Clearing the top exponent bit rules out infinity and NaN.
        comptime width = FPUtils[dtype].mantissa_width() + FPUtils[
            dtype
        ].exponent_width()
        var bits = src.next(UInt64.max >> UInt64(64 - (width - 1)))
        _ = src.next(0)
        size = bitcast[dtype](bits.cast[Bits]())
        if kind == 3:
            size = bitcast[dtype](
                bits.cast[Bits]() | (Scalar[Bits](1) << Scalar[Bits](width - 1))
            )
            # Exponent all ones: fold back below infinity.
            comptime TOP = bitcast[Bits](Scalar[dtype].max_finite)
            size = bitcast[dtype](min(bitcast[Bits](size), TOP))
    return -size if negative else size
