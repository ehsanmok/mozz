"""Derives strategies from types.

``forall[Color](prop)`` and ``arbitrary[Color]()`` read the fields of ``Color``
at compile time and generate each one. Numbers, ``Bool``, ``String``, ``List``,
``Optional``, ``Dict``, ``Set``, ``Tuple`` and structs of these work without
any code. A type whose fields must agree with each other implements
``Arbitrary``:

```mojo
from mozz import Arbitrary, Source, forall, integers

@fieldwise_init
struct Interval(Arbitrary, Copyable, Writable):
    var low: Int
    var high: Int

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        var low = src.draw(integers(0, 100))
        return Self(low, src.draw(integers(low, 100)))

def main() raises:
    forall[Interval](lambda (i: Interval) -> Bool: i.low <= i.high)
```
"""

from std.builtin.rebind import downcast
from std.collections import Set
from std.memory import MaybeUninit
from std.sys import size_of

from .arbitrary import Fuzzable
from .rng import Xoshiro256
from .source import REJECTED, Source
from .strategy import (
    Binary,
    Booleans,
    Floats,
    Generable,
    Scalars,
    Strategy,
    Text,
    _draw_integer,
)


trait Arbitrary(Deinitable, Movable):
    """A type that knows how to generate itself.

    Needed only when some combinations of field values are invalid. It is used
    wherever the type appears, including inside other structs and lists.
    """

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        """Generate a value.

        Args:
            src: Where to take random choices from.

        Returns:
            A valid value.

        Raises:
            Error: To reject the trial, as ``assume`` does.
        """
        ...


struct Derived[T: Generable](Strategy):
    """Values of a type, generated from its fields.

    Parameters:
        T: The type.
    """

    comptime Value = Self.T
    """The type generated."""

    @doc_hidden
    def __init__(out self):
        pass

    @always_inline
    def draw(self, mut src: Source) raises -> Self.T:
        """Generate one value.

        Args:
            src: Where to take random choices from.

        Returns:
            The value.

        Raises:
            Error: If part of the value rejects the trial.
        """
        return _draw_type[Self.T](src)


def arbitrary[T: Generable]() -> Derived[T]:
    """Generate values of a type from its fields.

    Shrinks field by field, the first field first.

    Parameters:
        T: The type.

    Returns:
        A strategy.
    """
    return Derived[T]()


# ── Reading types ─────────────────────────────────────────────────────────────


trait _Container:
    """Marks the standard containers, which need their own way to be built."""

    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        """Construct a value in uninitialized memory."""
        ...


__extension List(_Container):
    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        comptime E = downcast[Self.T, Generable]
        slot.unsafe_bitcast[List[E]]().unsafe_write(_draw_list[E](src))


__extension Optional(_Container):
    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        comptime E = downcast[Self.T, Generable]
        var value = Optional[E](None)
        if src.choose(3) != 0:
            value = Optional[E](_draw_type[E](src))
        slot.unsafe_bitcast[Optional[E]]().unsafe_write(value^)


__extension Dict(_Container):
    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        comptime Key = downcast[Self.K, KeyElement & Generable]
        comptime Item = downcast[Self.V, Generable]
        comptime assert (
            Self.S == Dict[Key, Item].S
        ), "mozz: implement Arbitrary to use a Dict with its own hasher"
        var out = Dict[Key, Item]()
        var length = src.choose_length(0, _MAX_LENGTH)
        for tries in range(2 * _MAX_LENGTH):
            src.begin()
            if not src.more(length, tries, 0, 2 * _MAX_LENGTH):
                src.end()
                break
            # A repeated key replaces the entry, so the result may be shorter.
            var key = _draw_type[Key](src)
            out[key^] = _draw_type[Item](src)
            src.end()
        slot.unsafe_bitcast[Dict[Key, Item]]().unsafe_write(out^)


__extension Set(_Container):
    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        comptime E = downcast[Self.T, KeyElement & Generable]
        comptime assert (
            Self == Set[Self.T]
        ), "mozz: implement Arbitrary to use a Set with its own hasher"
        var out = Set[E]()
        for var item in _draw_list[E](src):
            out.add(item^)
        slot.unsafe_bitcast[Set[E]]().unsafe_write(out^)


__extension Tuple(_Container):
    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        comptime for i in range(Self.Ts.length):
            src.begin()
            _construct[Self.Ts[i]](Pointer(to=slot[][i]), src)
            src.end()


__extension SIMD(_Container):
    @staticmethod
    def _draw_into[
        o: MutOrigin
    ](slot: Pointer[Self, o], mut src: Source) raises:
        var out = Self(0)
        for lane in range(len(out)):
            out[lane] = _draw_type[Scalar[Self.dtype]](src)
        slot.unsafe_write(out)


comptime _MAX_LENGTH = 32
"""Most elements in a derived container."""

comptime _INTEGERS: List[DType] = [
    .int8,
    .int16,
    .int32,
    .int64,
    .int128,
    .int256,
    .int,
    .uint8,
    .uint16,
    .uint32,
    .uint64,
    .uint128,
    .uint256,
    .uint,
]
comptime _FLOATS: List[DType] = [.float16, .bfloat16, .float32, .float64]


def _draw_type[T: Generable](mut src: Source) raises -> T:
    """Generate a value of any supported type."""
    comptime if T == Int:
        return rebind_var[T](_draw_integer(src, Int.min, Int.max))
    elif T == Bool:
        return rebind_var[T](src.choose(1) == 1)
    elif T == String:
        return rebind_var[T](Text("", 0, _MAX_LENGTH).draw(src))
    else:
        var slot = MaybeUninit[T]()
        try:
            _construct[T](Pointer(to=slot.unsafe_assume_init()), src)
        except e:
            slot^.unsafe_forget()
            raise e^
        return slot^.unsafe_assume_init()


def _draw_list[E: Generable](mut src: Source) raises -> List[E]:
    var length = src.choose_length(0, _MAX_LENGTH)
    var out = List[E](capacity=max(length, 0))
    while True:
        src.begin()
        if not src.more(length, len(out), 0, _MAX_LENGTH):
            src.end()
            return out^
        out.append(_draw_type[E](src))
        src.end()


def _construct[
    T: AnyType, o: MutOrigin
](slot: Pointer[T, o], mut src: Source) raises:
    """Construct a ``T`` in uninitialized memory."""
    comptime integer = _position[T, _INTEGERS]()
    comptime float = _position[T, _FLOATS]()
    comptime if integer >= 0:
        comptime dtype = _INTEGERS[integer]
        comptime assert dtype.is_integral()
        var number: Scalar[dtype]
        comptime if size_of[Scalar[dtype]]() > 8:
            number = _draw_wide_integer[dtype](src)
        else:
            number = _draw_integer(src, Scalar[dtype].min, Scalar[dtype].max)
        slot.unsafe_bitcast[Scalar[dtype]]().unsafe_write(number)
    elif float >= 0:
        comptime dtype = _FLOATS[float]
        comptime assert dtype.is_floating_point()
        comptime top = Scalar[dtype].max_finite.cast[DType.float64]()
        slot.unsafe_bitcast[Scalar[dtype]]().unsafe_write(
            Floats[dtype](-top, top, False, False).draw(src)
        )
    elif T == Bool:
        slot.unsafe_bitcast[Bool]().unsafe_write(src.choose(1) == 1)
    elif T == String:
        slot.unsafe_bitcast[String]().unsafe_write(
            Text("", 0, _MAX_LENGTH).draw(src)
        )
    elif conforms_to(T, Arbitrary):
        comptime A = downcast[T, Arbitrary]
        slot.unsafe_bitcast[A]().unsafe_write(A.arbitrary(src))
    elif conforms_to(T, Fuzzable):
        # Its generator wants a PRNG, so one number stands for the whole value.
        comptime F = downcast[T, Fuzzable]
        var rng = Xoshiro256(src.choose(UInt64.max - 1) + 1)
        slot.unsafe_bitcast[F]().unsafe_write(F.generate(rng))
    elif conforms_to(T, _Container):
        comptime C = downcast[T, _Container]
        C._draw_into(slot.unsafe_bitcast[C](), src)
    elif reflect[T].is_struct() and reflect[T].field_count() > 0:
        comptime types = reflect[T].field_types()
        comptime for i in range(reflect[T].field_count()):
            src.begin()
            _construct(
                Pointer(to=reflect[T].field_ref[i](slot[])).unsafe_bitcast[
                    types[i]
                ](),
                src,
            )
            src.end()
    else:
        comptime assert False, (
            "mozz: cannot derive a generator for this type; implement"
            " Arbitrary for it, or for the struct that contains it"
        )


def _position[T: AnyType, dtypes: List[DType]]() -> Int:
    """Find which of ``dtypes`` ``T`` is a scalar of, or -1."""
    comptime for i in range(len(dtypes)):
        comptime if T == Scalar[dtypes[i]]:
            return i
    return -1


def _draw_wide_integer[
    dtype: DType
](mut src: Source) -> Scalar[dtype] where dtype.is_integral():
    """Draw an integer of more than 64 bits, a word at a time."""
    comptime words = size_of[Scalar[dtype]]() // 8
    var negative = False
    comptime if dtype.is_signed():
        negative = src.choose(1) == 1
    var size = Scalar[dtype](0)
    for i in range(words):
        # Leave the sign bit alone.
        var limit = UInt64.max >> UInt64(Int(dtype.is_signed() and i == 0))
        size = (size << 64) | src.choose_near(limit).cast[dtype]()
    return ~size if negative else size
