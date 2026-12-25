"""Strategies: descriptions of what values to generate.

Start from a basic one such as `integers(0, 100)` and combine:

```mojo
from mozz import forall, integers, lists

def main() raises:
    var evens = integers(0, 1_000).map(lambda (v: Int) -> Int: v * 2)
    forall(
        lists(evens^, max_len=20),
        lambda (xs: List[Int]) -> Bool: sum_is_even(xs),
    )

def sum_is_even(xs: List[Int]) -> Bool:
    var total = 0
    for x in xs:
        total += x
    return total % 2 == 0
```

Every strategy shrinks, including mapped, filtered and hand-written ones,
because shrinking works on the random choices and not on the value. See
`mozz.source`.
"""

from std.builtin.rebind import downcast
from std.math import ceil, floor, isfinite, nan
from std.memory import MaybeUninit, bitcast
from std.sys import size_of
from std.utils.numerics import FPUtils

from .source import REJECTED, Source


comptime Generable = Movable & Deinitable
"""What a type needs so that a strategy can produce it."""


# ── The trait and its combinators ─────────────────────────────────────────────


trait Strategy(Deinitable, Movable):
    """Something that can generate values.

    Implement `draw` to write your own. `from_function` is shorter when
    there is nothing to configure.
    """

    comptime Value: Generable
    """The type generated."""

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one value.

        Args:
            src: Where to take random choices from.

        Returns:
            The value.

        Raises:
            Error: To reject the trial, as `assume` does.
        """
        ...

    def map[
        Result: Generable, Function: def(var Self.Value) raises -> Result
    ](deinit self, var f: Function) -> Mapped[Self, Result, Function]:
        """Transform every value.

        Parameters:
            Result:   Result type.
            Function: Type of the function.

        Args:
            f: Function to apply.

        Returns:
            A strategy for the results.
        """
        return Mapped[Self, Result, Function](self^, f^)

    def filter[
        Function: def(Self.Value) raises -> Bool
    ](deinit self, var f: Function) -> Filtered[Self, Function]:
        """Keep only values that satisfy `f`.

        Tries 100 values before giving up on the trial. Prefer building valid
        values with `map` when few would pass.

        Parameters:
            Function: Type of the predicate.

        Args:
            f: Predicate.

        Returns:
            A strategy for the values that pass.
        """
        return Filtered[Self, Function](self^, f^)

    def flat_map[
        Next: Strategy, Function: def(var Self.Value) raises -> Next
    ](deinit self, var f: Function) -> FlatMapped[Self, Next, Function]:
        """Choose the next strategy from a generated value.

        Parameters:
            Next:     Type of the resulting strategy.
            Function: Type of the function.

        Args:
            f: Returns the strategy to draw from.

        Returns:
            A strategy for the final values.
        """
        return FlatMapped[Self, Next, Function](self^, f^)


struct Mapped[S_: Strategy, U_: Generable, F_: def(var S_.Value) raises -> U_](
    Strategy
):
    """Result of `Strategy.map`.

    Parameters:
        S_: Source strategy.
        U_: Result type.
        F_: Function type.
    """

    comptime Value = Self.U_
    """The type generated."""
    var _source: Self.S_
    var _f: Self.F_

    @doc_hidden
    def __init__(out self, var source: Self.S_, var f: Self.F_):
        self._source = source^
        self._f = f^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one value.

        Args:
            src: Where to take random choices from.

        Returns:
            The transformed value.

        Raises:
            Error: Whatever the source or the function raises.
        """
        return self._f(self._source.draw(src))


struct Filtered[S_: Strategy, F_: def(S_.Value) raises -> Bool](Strategy):
    """Result of `Strategy.filter`.

    Parameters:
        S_: Source strategy.
        F_: Predicate type.
    """

    comptime Value = Self.S_.Value
    """The type generated."""
    var _source: Self.S_
    var _f: Self.F_

    @doc_hidden
    def __init__(out self, var source: Self.S_, var f: Self.F_):
        self._source = source^
        self._f = f^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one value that satisfies the predicate.

        Args:
            src: Where to take random choices from.

        Returns:
            The value.

        Raises:
            Error: If 100 values in a row are turned down.
        """
        for _ in range(100):
            var start = src.checkpoint()
            src.begin()
            var value = self._source.draw(src)
            src.end()
            if self._f(value):
                return value^
            src.forget_since(start)
        raise Error(REJECTED)


struct FlatMapped[
    S_: Strategy, T_: Strategy, F_: def(var S_.Value) raises -> T_
](Strategy):
    """Result of `Strategy.flat_map`.

    Parameters:
        S_: Source strategy.
        T_: Resulting strategy type.
        F_: Function type.
    """

    comptime Value = Self.T_.Value
    """The type generated."""
    var _source: Self.S_
    var _f: Self.F_

    @doc_hidden
    def __init__(out self, var source: Self.S_, var f: Self.F_):
        self._source = source^
        self._f = f^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one value.

        Args:
            src: Where to take random choices from.

        Returns:
            A value of the chosen strategy.

        Raises:
            Error: Whatever either strategy or the function raises.
        """
        var next = self._f(self._source.draw(src))
        return next.draw(src)


# ── Numbers ───────────────────────────────────────────────────────────────────


@always_inline
def _draw_integer[
    dtype: DType
](mut src: Source, low: Scalar[dtype], high: Scalar[dtype]) -> Scalar[
    dtype
] where dtype.is_integral():
    """Draw from `[low, high]`; shrinks toward 0, or the end nearest it.

    A range with both signs uses two numbers, sign then magnitude, so that a
    negative value first tries to become positive and then shrinks in size.
    """
    if low >= high:
        return low
    comptime if size_of[Scalar[dtype]]() > 8:
        return _draw_wide_integer(src, low, high)
    # Wrapping 64-bit arithmetic keeps every width and sign exact.
    var lo = low.cast[DType.uint64]()
    var hi = high.cast[DType.uint64]()
    comptime if dtype.is_signed():
        if high <= 0:
            return (hi - src.choose_near(hi - lo)).cast[dtype]()
        if low < 0:
            if src.choose(1) == 1:
                return (0 - src.choose_near(0 - lo)).cast[dtype]()
            return src.choose_near(hi).cast[dtype]()
    return (lo + src.choose_near(hi - lo)).cast[dtype]()


def _draw_wide_integer[
    dtype: DType
](mut src: Source, low: Scalar[dtype], high: Scalar[dtype]) -> Scalar[
    dtype
] where dtype.is_integral():
    """Like `_draw_integer`, for more than 64 bits."""
    comptime Wide = DType.uint128 if size_of[
        Scalar[dtype]
    ]() == 16 else DType.uint256
    comptime assert Wide.is_integral()
    var lo = low.cast[Wide]()
    var hi = high.cast[Wide]()
    comptime if dtype.is_signed():
        if high <= 0:
            return (hi - _draw_words(src, hi - lo)).cast[dtype]()
        if low < 0:
            if src.choose(1) == 1:
                return (0 - _draw_words(src, 0 - lo)).cast[dtype]()
            return _draw_words(src, hi).cast[dtype]()
    return (lo + _draw_words(src, hi - lo)).cast[dtype]()


def _draw_words[
    dtype: DType
](mut src: Source, limit: Scalar[dtype]) -> Scalar[
    dtype
] where dtype.is_integral():
    """Draw from 0 to `limit`, a 64-bit word at a time, the highest first."""
    var out = Scalar[dtype](0)
    # While the words so far equal those of the limit, the next one is bounded.
    var at_limit = True
    for i in range(size_of[Scalar[dtype]]() // 8 - 1, -1, -1):
        var most = (limit >> Scalar[dtype](64 * i)).cast[DType.uint64]()
        var word = src.choose_near(most if at_limit else UInt64.max)
        at_limit = at_limit and word == most
        out = (out << 64) | word.cast[dtype]()
    return out


struct Scalars[dtype: DType](Strategy) where dtype.is_integral():
    """Integers of one width in a range.

    Parameters:
        dtype: Integer type.
    """

    comptime Value = Scalar[Self.dtype]
    """The type generated."""
    var _low: Scalar[Self.dtype]
    var _high: Scalar[Self.dtype]

    @doc_hidden
    def __init__(out self, low: Scalar[Self.dtype], high: Scalar[Self.dtype]):
        self._low = low
        self._high = high

    @always_inline
    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one integer.

        Args:
            src: Where to take random choices from.

        Returns:
            An integer in the range.

        Raises:
            Error: Never.
        """
        return _draw_integer(src, self._low, self._high)


def integers(
    low: Int = Int.min, high: Int = Int.max
) raises -> Scalars[DType.int]:
    """Generate `Int` values. They shrink toward 0, or the end nearest it.

    Args:
        low:  Smallest value.
        high: Largest value, included.

    Returns:
        A strategy.

    Raises:
        Error: If the range is empty.
    """
    return scalars[DType.int](low, high)


def scalars[
    dtype: DType
](
    low: Scalar[dtype] = Scalar[dtype].min,
    high: Scalar[dtype] = Scalar[dtype].max,
) raises -> Scalars[dtype] where dtype.is_integral():
    """Generate integers of a given width, such as `scalars[DType.uint8]()`.

    Parameters:
        dtype: Integer type.

    Args:
        low:  Smallest value.
        high: Largest value, included.

    Returns:
        A strategy.

    Raises:
        Error: If the range is empty.
    """
    if low > high:
        raise Error("mozz: empty range [", low, ", ", high, "]")
    return Scalars[dtype](low, high)


struct Booleans(Strategy):
    """`True` and `False`."""

    comptime Value = Bool
    """The type generated."""

    @doc_hidden
    def __init__(out self):
        pass

    @always_inline
    def draw(self, mut src: Source) raises -> Bool:
        """Generate one value.

        Args:
            src: Where to take random choices from.

        Returns:
            `True` half the time.

        Raises:
            Error: Never.
        """
        return src.choose(1) == 1


def booleans() -> Booleans:
    """Generate `True` and `False`. Shrinks toward `False`.

    Returns:
        A strategy.
    """
    return Booleans()


struct Floats[dtype: DType](Strategy) where dtype.is_floating_point():
    """Floating-point numbers in a range.

    Parameters:
        dtype: Float type.
    """

    comptime Value = Scalar[Self.dtype]
    """The type generated."""
    comptime _EXACT = Float64(1 << FPUtils[Self.dtype].mantissa_width())
    """Whole numbers up to here are exact."""
    var _low: Float64
    var _high: Float64
    var _nan: Bool
    var _infinity: Bool

    @doc_hidden
    def __init__(
        out self, low: Float64, high: Float64, nan: Bool, infinity: Bool
    ):
        self._low = low
        self._high = high
        self._nan = nan
        self._infinity = infinity

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one number.

        Draws a sign, how plain the number is (whole, a simple fraction,
        anything in range, or special) and then the number itself. Every kind
        starts with the same draws, so shrinking can switch to a plainer kind
        and keep the size.

        Args:
            src: Where to take random choices from.

        Returns:
            A number in the range, or NaN or infinity if allowed.

        Raises:
            Error: Never.
        """
        var negative = self._high <= 0 and self._low < 0
        if self._low < 0 and self._high > 0:
            negative = src.choose(1) == 1
        # From here on work with sizes, from the one nearest 0.
        var near = max(-self._high if negative else self._low, 0)
        var far = -self._low if negative else self._high
        var size = self._draw_size(src, near, far, negative)
        return -size if negative else size

    def _draw_size(
        self, mut src: Source, near: Float64, far: Float64, negative: Bool
    ) -> Self.Value:
        """Draw from `[near, far]`, both at least 0."""
        var kind = src.choose(7)
        if kind == 7:
            var special = self._special(src, near, far, negative)
            # Fill up to the four draws a fraction takes. A tape may only get
            # shorter, so shrinking could not switch to a longer kind.
            _ = src.choose(0)
            if special:
                return special.value()
        var first = ceil(near)
        var last = min(floor(far), Self._EXACT)
        if kind <= 4 and first <= last:
            var whole = first + Float64(src.choose_near(UInt64(last - first)))
            if kind >= 3:
                whole += Self._fraction(src)
            return Self._clamp(whole, near, far)

        var bits = src.choose(UInt64.max)
        _ = src.choose(0)
        if far - near > 1e6:
            # Reading the bits as a number covers every magnitude.
            comptime Bits = FPUtils[Self.dtype].uint_type
            var wide = abs(bitcast[Self.dtype](bits.cast[Bits]()))
            if isfinite(wide):
                return Self._clamp(wide.cast[DType.float64](), near, far)
        var unit = Float64(bits >> 11) / Float64(1 << 53)
        return Self._clamp(near * (1 - unit) + far * unit, near, far)

    @staticmethod
    def _fraction(mut src: Source) -> Float64:
        """Draw from [0, 1), with halves and quarters first."""
        var n = src.choose(1002)
        if n < 4:
            return [0.0, 0.5, 0.25, 0.75][Int(n)]
        return Float64(n - 3) / 1000

    @staticmethod
    def _clamp(value: Float64, near: Float64, far: Float64) -> Self.Value:
        """Round to this width without leaving the range."""
        var bounded = min(max(value, near), far)
        var out = bounded.cast[Self.dtype]()
        if out.cast[DType.float64]() > far:
            return Self._next(out, up=False)
        if out.cast[DType.float64]() < near:
            return Self._next(out, up=True)
        return out

    @staticmethod
    def _next(value: Self.Value, *, up: Bool) -> Self.Value:
        """Return the neighbor of a number that is at least 0."""
        comptime Bits = FPUtils[Self.dtype].uint_type
        var bits = bitcast[Bits](value)
        return bitcast[Self.dtype](bits + 1 if up else bits - 1)

    def _special(
        self, mut src: Source, near: Float64, far: Float64, negative: Bool
    ) -> Optional[Self.Value]:
        """Draw a size that often breaks code, if it is allowed."""
        var pick = src.choose(5)
        if pick == 0:
            return Self._clamp(far, near, far)
        if pick == 1:
            return Self._clamp(near, near, far)
        if pick == 2:
            return Self._clamp(
                Self._next(0, up=True).cast[DType.float64](), near, far
            )
        if pick == 3:
            return Self._clamp(
                Self._next(1, up=True).cast[DType.float64](), near, far
            )
        if pick == 4 and self._infinity:
            comptime top = Self.Value.max_finite.cast[DType.float64]()
            if far >= top:
                return Self.Value.max
        if pick == 5 and self._nan:
            return nan[Self.dtype]()
        return None


comptime _LARGEST = Float64.max_finite


def floats[
    dtype: DType = DType.float64
](
    low: Float64 = -_LARGEST,
    high: Float64 = _LARGEST,
    *,
    allow_nan: Bool = False,
    allow_infinity: Bool = False,
) raises -> Floats[dtype] where dtype.is_floating_point():
    """Generate floating-point numbers.

    Shrinks toward small whole numbers, then simple fractions. NaN and
    infinity are left out unless asked for.

    Parameters:
        dtype: Float type.

    Args:
        low:            Smallest value.
        high:           Largest value, included.
        allow_nan:      Also generate NaN.
        allow_infinity: Also generate infinity, on sides without a limit.

    Returns:
        A strategy.

    Raises:
        Error: If the range is empty.
    """
    if not low <= high:
        raise Error("mozz: empty range [", low, ", ", high, "]")
    comptime top = Scalar[dtype].max_finite.cast[DType.float64]()
    var lo = low if low > -_LARGEST else -top
    var hi = high if high < _LARGEST else top
    return Floats[dtype](
        lo,
        hi,
        allow_nan,
        allow_infinity,
    )


# ── Text and bytes ────────────────────────────────────────────────────────────


comptime _SIMPLE_CHARACTERS = (
    "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    " _-.,:;!?'\"()[]{}<>@#$%^&*+=/\\|~`\t\n\r"
)


struct Text(Strategy):
    """Strings of valid UTF-8."""

    comptime Value = String
    """The type generated."""
    var _alphabet: List[Codepoint]
    var _unicode: Bool
    var _low: Int
    var _high: Int

    @doc_hidden
    def __init__(out self, alphabet: String, low: Int, high: Int):
        self._unicode = alphabet.byte_length() == 0
        self._alphabet = List[Codepoint]()
        var from_text = String(
            _SIMPLE_CHARACTERS
        ) if self._unicode else alphabet
        for c in from_text.codepoints():
            self._alphabet.append(c)
        self._low = low
        self._high = high

    def draw(self, mut src: Source) raises -> String:
        """Generate one string.

        Args:
            src: Where to take random choices from.

        Returns:
            Valid UTF-8 text.

        Raises:
            Error: Never.
        """
        var out = String()
        var length = src.choose_length(self._low, self._high)
        var have = 0
        while True:
            src.begin()
            if not src.more(length, have, self._low, self._high):
                src.end()
                return out^
            have += 1
            # One character in eight comes from the rest of Unicode.
            if self._unicode and src.choose(7) == 7:
                out += chr(
                    _wide_character(Int(src.choose_near(_WIDE_COUNT - 1)))
                )
            else:
                var i = src.choose(UInt64(len(self._alphabet) - 1))
                out += String(self._alphabet[Int(i)])
            src.end()


comptime _WIDE_COUNT: UInt64 = 32 + 1 + 1920 + 61440 + 1048576


def _wide_character(n: Int) -> Int:
    """Map `[0, _WIDE_COUNT)` to code points outside printable ASCII.

    Control characters come first, then two-, three- and four-byte characters;
    surrogates are skipped.
    """
    if n < 32:
        return n
    if n == 32:
        return 0x7F
    var c = 0x80 + (n - 33)
    return c if c < 0xD800 else c + 0x800


def text(
    alphabet: String = "", *, min_len: Int = 0, max_len: Int = 64
) raises -> Text:
    """Generate strings. They shrink toward short runs of `a`.

    Args:
        alphabet: Characters to use; empty means all of Unicode, mostly ASCII.
            Earlier characters count as simpler.
        min_len:  Fewest characters.
        max_len:  Most characters.

    Returns:
        A strategy.

    Raises:
        Error: If `min_len` exceeds `max_len`.
    """
    _check_lengths(min_len, max_len)
    return Text(alphabet, min_len, max_len)


struct Binary(Strategy):
    """Raw bytes."""

    comptime Value = List[UInt8]
    """The type generated."""
    var _low: Int
    var _high: Int

    @doc_hidden
    def __init__(out self, low: Int, high: Int):
        self._low = low
        self._high = high

    def draw(self, mut src: Source) raises -> List[UInt8]:
        """Generate one byte string.

        Args:
            src: Where to take random choices from.

        Returns:
            The bytes.

        Raises:
            Error: Never.
        """
        var length = src.choose_length(self._low, self._high)
        var out = List[UInt8](capacity=max(length, 0))
        while True:
            src.begin()
            if not src.more(length, len(out), self._low, self._high):
                src.end()
                return out^
            out.append(UInt8(src.choose(255)))
            src.end()


def binary(*, min_len: Int = 0, max_len: Int = 256) raises -> Binary:
    """Generate `List[UInt8]`. Shrinks toward short runs of zero.

    `forall_bytes` is faster when raw bytes are the only input.

    Args:
        min_len: Fewest bytes.
        max_len: Most bytes.

    Returns:
        A strategy.

    Raises:
        Error: If `min_len` exceeds `max_len`.
    """
    _check_lengths(min_len, max_len)
    return Binary(min_len, max_len)


def _check_lengths(low: Int, high: Int) raises:
    if low < 0 or low > high:
        raise Error("mozz: bad length range [", low, ", ", high, "]")


# ── Containers ────────────────────────────────────────────────────────────────


struct Lists[S_: Strategy](Strategy):
    """Lists of values from one strategy.

    Parameters:
        S_: Element strategy.
    """

    comptime Value = List[Self.S_.Value]
    """The type generated."""
    var _element: Self.S_
    var _low: Int
    var _high: Int

    @doc_hidden
    def __init__(out self, var element: Self.S_, low: Int, high: Int):
        self._element = element^
        self._low = low
        self._high = high

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one list.

        Args:
            src: Where to take random choices from.

        Returns:
            The list.

        Raises:
            Error: Whatever the element strategy raises.
        """
        var length = src.choose_length(self._low, self._high)
        var out = Self.Value(capacity=max(length, 0))
        while True:
            src.begin()
            if not src.more(length, len(out), self._low, self._high):
                src.end()
                return out^
            out.append(self._element.draw(src))
            src.end()


def lists[
    S: Strategy
](var element: S, *, min_len: Int = 0, max_len: Int = 32) raises -> Lists[S]:
    """Generate lists. Shrinks by dropping elements, then simplifying them.

    Parameters:
        S: Type of the element strategy.

    Args:
        element: Strategy for each element.
        min_len: Fewest elements.
        max_len: Most elements.

    Returns:
        A strategy.

    Raises:
        Error: If `min_len` exceeds `max_len`.
    """
    _check_lengths(min_len, max_len)
    return Lists[S](element^, min_len, max_len)


struct Dicts[K_: Strategy, V_: Strategy](Strategy) where conforms_to(
    K_.Value, KeyElement
):
    """Dictionaries with keys and values from two strategies.

    Parameters:
        K_: Key strategy.
        V_: Value strategy.
    """

    comptime Key = downcast[Self.K_.Value, KeyElement & Generable]
    """The key type."""
    comptime Value = Dict[Self.Key, Self.V_.Value]
    """The type generated."""
    var _key: Self.K_
    var _value: Self.V_
    var _low: Int
    var _high: Int

    @doc_hidden
    def __init__(
        out self, var key: Self.K_, var value: Self.V_, low: Int, high: Int
    ):
        self._key = key^
        self._value = value^
        self._low = low
        self._high = high

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one dictionary.

        Args:
            src: Where to take random choices from.

        Returns:
            The dictionary.

        Raises:
            Error: If too few distinct keys come up to reach the minimum.
        """
        var out = Self.Value()
        var length = src.choose_length(self._low, self._high)
        var repeats = 0
        while True:
            src.begin()
            if not src.more(length, len(out), self._low, self._high):
                src.end()
                return out^
            var key = rebind_var[Self.Key](self._key.draw(src))
            if key in out:
                src.end()
                repeats += 1
                if repeats == 100:
                    if len(out) >= self._low:
                        return out^
                    raise Error(REJECTED)
                continue
            out[key^] = self._value.draw(src)
            src.end()


def dicts[
    K: Strategy, V: Strategy
](
    var keys: K, var values: V, *, min_len: Int = 0, max_len: Int = 16
) raises -> Dicts[K, V] where conforms_to(K.Value, KeyElement):
    """Generate dictionaries with distinct keys.

    Parameters:
        K: Type of the key strategy.
        V: Type of the value strategy.

    Args:
        keys:    Strategy for the keys.
        values:  Strategy for the values.
        min_len: Fewest entries.
        max_len: Most entries.

    Returns:
        A strategy.

    Raises:
        Error: If `min_len` exceeds `max_len`.
    """
    _check_lengths(min_len, max_len)
    return Dicts[K, V](keys^, values^, min_len, max_len)


struct Optionals[S_: Strategy](Strategy):
    """Values that may be missing.

    Parameters:
        S_: Strategy for a present value.
    """

    comptime Value = Optional[Self.S_.Value]
    """The type generated."""
    var _inner: Self.S_

    @doc_hidden
    def __init__(out self, var inner: Self.S_):
        self._inner = inner^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one optional.

        Args:
            src: Where to take random choices from.

        Returns:
            `None` one time in four.

        Raises:
            Error: Whatever the inner strategy raises.
        """
        if src.choose(3) == 0:
            return Self.Value(None)
        return Self.Value(self._inner.draw(src))


def optionals[S: Strategy](var inner: S) -> Optionals[S]:
    """Generate `Optional` values. Shrinks toward `None`.

    Parameters:
        S: Type of the inner strategy.

    Args:
        inner: Strategy for a present value.

    Returns:
        A strategy.
    """
    return Optionals[S](inner^)


comptime _ValueOf[S: Strategy]: Generable = S.Value


struct Tuples[*S_: Strategy](Strategy):
    """Tuples with one strategy per position.

    Parameters:
        S_: Strategies, in order.
    """

    comptime Value = Tuple[*Self.S_.Map[_ValueOf]()]
    """The type generated."""
    var _parts: Tuple[*Self.S_]

    @doc_hidden
    def __init__(out self, *, var parts: Tuple[*Self.S_]):
        self._parts = parts^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Generate one tuple, left to right.

        Args:
            src: Where to take random choices from.

        Returns:
            The tuple.

        Raises:
            Error: Whatever a part raises.
        """
        var slot = MaybeUninit[Self.Value]()
        try:
            ref out = slot.unsafe_assume_init()
            comptime for i in range(Self.S_.length):
                src.begin()
                Pointer(to=out[i]).unsafe_bitcast[
                    Self.S_[i].Value
                ]().unsafe_write(self._parts[i].draw(src))
                src.end()
        except e:
            slot^.unsafe_forget()
            raise e^
        return slot^.unsafe_assume_init()


def tuples[*S: Strategy](var *parts: *S) -> Tuples[*S]:
    """Generate tuples, such as `tuples(integers(), text())`.

    Parameters:
        S: Types of the strategies.

    Args:
        parts: One strategy per position.

    Returns:
        A strategy.
    """
    var slot = MaybeUninit[Tuple[*S]]()
    var at = Pointer(to=slot.unsafe_assume_init()).unsafe_origin_cast[
        MutUntrackedOrigin
    ]()
    parts^.consume_elements(
        lambda [i: Int](var item: S[i]) {var at} -> None: Pointer(
            to=at[][i]
        ).unsafe_write(item^)
    )
    return Tuples[*S](parts=slot^.unsafe_assume_init())


# ── Choices ───────────────────────────────────────────────────────────────────


struct Just[T_: Copyable & Deinitable](Strategy):
    """One fixed value.

    Parameters:
        T_: Type of the value.
    """

    comptime Value = Self.T_
    """The type generated."""
    var _value: Self.T_

    @doc_hidden
    def __init__(out self, var value: Self.T_):
        self._value = value^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Return the value.

        Args:
            src: Unused.

        Returns:
            A copy of the value.

        Raises:
            Error: Never.
        """
        return self._value.copy()


def just[T: Copyable & Deinitable](var value: T) -> Just[T]:
    """Always generate `value`.

    Parameters:
        T: Type of the value.

    Args:
        value: The value.

    Returns:
        A strategy.
    """
    return Just[T](value^)


struct SampledFrom[T_: Copyable & Deinitable](Strategy):
    """Values picked from a list.

    Parameters:
        T_: Type of the values.
    """

    comptime Value = Self.T_
    """The type generated."""
    var _values: List[Self.T_]

    @doc_hidden
    def __init__(out self, var values: List[Self.T_]):
        self._values = values^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Pick one value.

        Args:
            src: Where to take random choices from.

        Returns:
            A copy of the value picked.

        Raises:
            Error: Never.
        """
        var i = Int(src.choose(UInt64(len(self._values) - 1)))
        return self._values[i].copy()


def sampled_from[
    T: Copyable & Deinitable
](var values: List[T]) raises -> SampledFrom[T]:
    """Pick from a list. Shrinks toward its start.

    Parameters:
        T: Type of the values.

    Args:
        values: What to pick from.

    Returns:
        A strategy.

    Raises:
        Error: If the list is empty.
    """
    if len(values) == 0:
        raise Error("mozz: sampled_from needs at least one value")
    return SampledFrom[T](values^)


struct OneOf[*S_: Strategy](Strategy):
    """Values from one of several strategies.

    Parameters:
        S_: Strategies, all for the same type.
    """

    comptime Value = Self.S_[0].Value
    """The type generated."""
    var _options: Tuple[*Self.S_]

    @doc_hidden
    def __init__(out self, *, var options: Tuple[*Self.S_]):
        self._options = options^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Pick a strategy and generate one value from it.

        Args:
            src: Where to take random choices from.

        Returns:
            The value.

        Raises:
            Error: Whatever the picked strategy raises.
        """
        var pick = Int(src.choose(UInt64(Self.S_.length - 1)))
        comptime for i in range(Self.S_.length):
            comptime assert (
                Self.S_[i].Value == Self.Value
            ), "one_of: every strategy must generate the same type"
            if pick == i:
                return rebind_var[Self.Value](self._options[i].draw(src))
        raise Error(REJECTED)


def one_of[*S: Strategy](var *options: *S) -> OneOf[*S]:
    """Generate from one of several strategies. Shrinks toward the first.

    Parameters:
        S: Types of the strategies.

    Args:
        options: Strategies for the same type, simplest first.

    Returns:
        A strategy.
    """
    var slot = MaybeUninit[Tuple[*S]]()
    var at = Pointer(to=slot.unsafe_assume_init()).unsafe_origin_cast[
        MutUntrackedOrigin
    ]()
    options^.consume_elements(
        lambda [i: Int](var item: S[i]) {var at} -> None: Pointer(
            to=at[][i]
        ).unsafe_write(item^)
    )
    return OneOf[*S](options=slot^.unsafe_assume_init())


# ── Custom generators ─────────────────────────────────────────────────────────


struct FromFunction[T_: Generable, F_: def(mut Source) raises -> T_](Strategy):
    """Values built by a function.

    Parameters:
        T_: Type generated.
        F_: Type of the function.
    """

    comptime Value = Self.T_
    """The type generated."""
    var _f: Self.F_

    @doc_hidden
    def __init__(out self, var f: Self.F_):
        self._f = f^

    def draw(self, mut src: Source) raises -> Self.Value:
        """Call the function.

        Args:
            src: Where to take random choices from.

        Returns:
            What the function returns.

        Raises:
            Error: Whatever the function raises.
        """
        return self._f(src)


def from_function[
    T: Generable, F: def(mut Source) raises -> T
](var f: F) -> FromFunction[T, F]:
    """Generate with your own code, for values whose parts depend on each
    other.

    ```mojo
    from mozz import Source, forall, from_function, integers

    @fieldwise_init
    struct Range(Copyable, Writable):
        var low: Int
        var high: Int

    def ranges(mut src: Source) raises -> Range:
        var low = src.draw(integers(0, 100))
        return Range(low, src.draw(integers(low, 100)))

    def main() raises:
        forall(from_function(ranges), lambda (r: Range) -> Bool: r.low <= r.high)
    ```

    Parameters:
        T: Type generated.
        F: Type of the function.

    Args:
        f: Draws from the source and returns a value.

    Returns:
        A strategy.
    """
    return FromFunction[T, F](f^)
