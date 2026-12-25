"""Generators and minimizers for built-in types.

Each ``Fuzzable*`` struct pairs a ``generate`` with a ``minimize``. They work
with the three-function form of ``forall`` and in any code that has an
``Xoshiro256``. For properties over your own types, ``forall[T](prop)`` and the
strategies in ``mozz.strategy`` need neither function.

Example:
    ```mojo
    from mozz import FuzzableString, FuzzableUInt16
    from mozz.rng import Xoshiro256

    def main() raises:
        var rng = Xoshiro256(seed=99)
        print(FuzzableUInt16.generate(rng))  # corner cases come up often
        print(FuzzableString.generate(rng))  # valid UTF-8
        print(FuzzableUInt16.minimize(100))  # [0, 50, 75, 88, 94, 97, 99]
    ```
"""

from std.memory import Layout, alloc

from .rng import Xoshiro256


# ── Fuzzable trait ─────────────────────────────────────────────────────────────


trait Fuzzable(Copyable, Movable):
    """Trait for types that can generate random instances of themselves.

    Implement ``generate(rng)`` to produce a random value and optionally
    ``minimize(value)`` to return simpler variants for counterexample
    minimization.

    Types implementing ``Fuzzable`` work automatically with ``forall[T]()``
    and ``forall_bytes()``.

    Note:
        Requires ``Copyable`` and ``Movable`` because ``minimize()`` returns
        ``List[Self]``, which requires ``Self: Copyable``.
    """

    @staticmethod
    def generate(mut rng: Xoshiro256) -> Self:
        """Generate a random instance of ``Self``.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random value of type ``Self``.
        """
        ...

    @staticmethod
    def minimize(value: Self) -> List[Self]:
        """Return simpler variants of ``value`` for counterexample minimization.

        The default implementation returns an empty list (no minimization).
        Override to provide problem-specific simplifications.

        Args:
            value: The counterexample to simplify.

        Returns:
            A list of simpler variants (may be empty).
        """
        return List[Self]()


# ── Primitive implementations ──────────────────────────────────────────────────


struct FuzzableBool:
    """``Fuzzable`` implementation for ``Bool``."""

    @staticmethod
    def generate(mut rng: Xoshiro256) -> Bool:
        """Generate a uniformly random boolean.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            ``True`` or ``False`` with equal probability.
        """
        return rng.next_bool()

    @staticmethod
    def minimize(value: Bool) -> List[Bool]:
        """Minimize: ``True`` → ``[False]``, ``False`` → ``[]``.

        Args:
            value: The value to minimize.

        Returns:
            A simpler variant list.
        """
        var out = List[Bool]()
        if value:
            out.append(False)
        return out^


# ── Integers ──────────────────────────────────────────────────────────────────


@always_inline
def _random_integer[
    dtype: DType
](mut rng: Xoshiro256) -> Scalar[dtype] where dtype.is_integral():
    """Draw an integer that is often a corner case or small.

    One draw in five is within 2 of a power of two, zero or an end of the
    range; two in five have a random bit width, so small values are common;
    the rest are uniform.

    Parameters:
        dtype: Integer type.

    Args:
        rng: PRNG state (advanced in-place).

    Returns:
        A pseudo-random integer.
    """
    var bits = rng.next_u64()
    var kind = bits % 5
    var value = rng.next_u64()
    if kind == 0:
        # Powers of two include 0 (shifted out), the sign bit and, less one,
        # the largest value.
        var power = UInt64(1) << (value & 63) if value & 64 == 0 else UInt64(0)
        value = power + ((value >> 8) % 5) - 2
    elif kind <= 2:
        value >>= (bits >> 8) & 63
        if (bits >> 16) & 1 == 1:
            value = ~value + 1
    return value.cast[dtype]()


def _simpler_integers[
    dtype: DType
](value: Scalar[dtype]) -> List[Scalar[dtype]] where dtype.is_integral():
    """List values between 0 and ``value``, simplest first.

    The distances to ``value`` halve down to 1, so repeatedly taking the first
    candidate that still fails is a binary search that ends exactly on the
    boundary.

    Parameters:
        dtype: Integer type.

    Args:
        value: Value to simplify.

    Returns:
        Candidates, or nothing for 0.
    """
    var out = List[Scalar[dtype]]()
    if value == 0:
        return out^
    out.append(0)
    comptime if dtype.is_signed():
        if value < 0 and value != Scalar[dtype].min:
            out.append(-value)
    # Division rounds toward zero here, unlike Mojo's floor division.
    var distance = value
    while True:
        distance = _halve(distance)
        if distance == 0:
            return out^
        out.append(value - distance)


@always_inline
def _halve[
    dtype: DType
](value: Scalar[dtype]) -> Scalar[dtype] where dtype.is_integral():
    """Halve, rounding toward zero."""
    comptime if dtype.is_signed():
        if value < 0:
            return -(-(value + 1) >> 1) if value & 1 != 0 else value >> 1
    return value >> 1


struct FuzzableUInt8:
    """``Fuzzable`` implementation for ``UInt8``."""

    @staticmethod
    def generate(mut rng: Xoshiro256) -> UInt8:
        """Generate a ``UInt8``, favoring corner cases and small values.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random ``UInt8``.
        """
        return _random_integer[DType.uint8](rng)

    @staticmethod
    def minimize(value: UInt8) -> List[UInt8]:
        """List simpler values: 0 first, then ever closer to ``value``.

        Args:
            value: Value to minimize.

        Returns:
            Simpler ``UInt8`` values.
        """
        return _simpler_integers(value)


struct FuzzableUInt16:
    """``Fuzzable`` implementation for ``UInt16``."""

    @staticmethod
    def generate(mut rng: Xoshiro256) -> UInt16:
        """Generate a ``UInt16``, favoring corner cases and small values.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random ``UInt16``.
        """
        return _random_integer[DType.uint16](rng)

    @staticmethod
    def minimize(value: UInt16) -> List[UInt16]:
        """List simpler values: 0 first, then ever closer to ``value``.

        Args:
            value: Value to minimize.

        Returns:
            Simpler ``UInt16`` values.
        """
        return _simpler_integers(value)


struct FuzzableUInt32:
    """``Fuzzable`` implementation for ``UInt32``."""

    @staticmethod
    def generate(mut rng: Xoshiro256) -> UInt32:
        """Generate a ``UInt32``, favoring corner cases and small values.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random ``UInt32``.
        """
        return _random_integer[DType.uint32](rng)

    @staticmethod
    def minimize(value: UInt32) -> List[UInt32]:
        """List simpler values: 0 first, then ever closer to ``value``.

        Args:
            value: Value to minimize.

        Returns:
            Simpler ``UInt32`` values.
        """
        return _simpler_integers(value)


struct FuzzableUInt64:
    """``Fuzzable`` implementation for ``UInt64``."""

    @staticmethod
    def generate(mut rng: Xoshiro256) -> UInt64:
        """Generate a ``UInt64``, favoring corner cases and small values.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random ``UInt64``.
        """
        return _random_integer[DType.uint64](rng)

    @staticmethod
    def minimize(value: UInt64) -> List[UInt64]:
        """List simpler values: 0 first, then ever closer to ``value``.

        Args:
            value: Value to minimize.

        Returns:
            Simpler ``UInt64`` values.
        """
        return _simpler_integers(value)


struct FuzzableInt:
    """``Fuzzable`` implementation for ``Int``."""

    @staticmethod
    def generate(mut rng: Xoshiro256) -> Int:
        """Generate an ``Int``, favoring corner cases and small values.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random ``Int``.
        """
        return _random_integer[DType.int](rng)

    @staticmethod
    def minimize(value: Int) -> List[Int]:
        """List simpler values: 0 first, then ever closer to ``value``.

        Args:
            value: Value to minimize.

        Returns:
            Simpler ``Int`` values.
        """
        return _simpler_integers(value)


# ── Text and bytes ────────────────────────────────────────────────────────────


struct FuzzableString:
    """``Fuzzable`` implementation for ``String``.

    Generates valid UTF-8 of up to 256 code points: 70% printable ASCII, 15%
    tabs and newlines, 15% two-byte characters.
    """

    @staticmethod
    def generate(mut rng: Xoshiro256) -> String:
        """Generate a random valid UTF-8 string.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A string of up to 256 code points (at most 512 bytes).
        """
        var out = String()
        for _ in range(Int(rng.next_below(257))):
            var kind = rng.next_below(20)
            if kind < 14:
                out += chr(0x20 + Int(rng.next_below(0x5F)))
            elif kind < 17:
                out += chr([9, 10, 13][Int(rng.next_below(3))])
            else:
                out += chr(0x80 + Int(rng.next_below(0x780)))
        return out^

    @staticmethod
    def minimize(value: String) -> List[String]:
        """List shorter strings, dropping whole characters only.

        Args:
            value: String to minimize.

        Returns:
            The empty string, then the string without its second half, its
            first half, a quarter, and so on down to single characters.
        """
        var starts = List[Int]()
        var bytes = value.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] & 0xC0 != 0x80:
                starts.append(i)
        var n = len(starts)
        starts.append(len(bytes))
        var out = List[String]()
        if n == 0:
            return out^
        out.append(String())
        var size = n // 2
        while size > 0:
            var end = n
            while end > 0:
                var start = max(0, end - size)
                out.append(
                    String(
                        StringSpan(unsafe_from_utf8=bytes[: starts[start]]),
                        StringSpan(unsafe_from_utf8=bytes[starts[end] :]),
                    )
                )
                end = start
            size //= 2
        return out^


struct FuzzableBytes:
    """``Fuzzable`` implementation for raw bytes ``List[UInt8]``.

    Generates 0 to 256 uniformly random bytes.
    """

    @staticmethod
    def generate(mut rng: Xoshiro256) -> List[UInt8]:
        """Generate a random byte sequence of length 0 to 256.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            Pseudo-random bytes.
        """
        var out = List[UInt8]()
        out.resize(unsafe_uninit_length=Int(rng.next_below(257)))
        rng.fill(out)
        return out^

    @staticmethod
    def minimize(value: List[UInt8]) -> List[List[UInt8]]:
        """List shorter byte sequences.

        Args:
            value: Bytes to minimize.

        Returns:
            The empty list, then ``value`` without its second half, its first
            half, a quarter, and so on down to single bytes.
        """
        var n = len(value)
        var out = List[List[UInt8]]()
        if n == 0:
            return out^
        out.append(List[UInt8]())
        var size = n // 2
        while size > 0:
            var end = n
            while end > 0:
                var start = max(0, end - size)
                var shorter = List[UInt8](value[:start])
                shorter.extend(value[end:])
                out.append(shorter^)
                end = start
            size //= 2
        return out^


# ── Parametric generator / minimizer ──────────────────────────────────────────


struct Gen[T: ImplicitlyCopyable]:
    """Compile-time-dispatched generator and minimizer for built-in types.

    Provides a unified parametric API so callers write ``Gen[UInt8].generate(rng)``
    instead of ``FuzzableUInt8.generate(rng)``.  Supported type parameters:
    ``Bool``, ``UInt8``, ``UInt16``, ``UInt32``, ``UInt64``, ``Int``,
    ``String``.  For ``List[UInt8]`` use ``FuzzableBytes`` directly (generic
    list instantiations are not yet dispatchable via ``comptime if``).

    For user-defined types, write a companion ``FuzzableMyType`` struct
    following the same ``generate`` / ``minimize`` static-method pattern and
    pass it explicitly to ``forall()``.

    Example:
        ```mojo
        var rng = Xoshiro256(seed=1)
        var v = Gen[UInt16].generate(rng)      # boundary-biased UInt16
        var smaller = Gen[UInt16].minimize(v)   # simpler candidates
        ```
    """

    @staticmethod
    def generate(mut rng: Xoshiro256) -> Self.T:
        """Generate a random instance of ``T`` using boundary-biased sampling.

        Args:
            rng: PRNG state (advanced in-place).

        Returns:
            A pseudo-random value of type ``T``.
        """
        comptime if Self.T == Bool:
            return rebind[Self.T](FuzzableBool.generate(rng))
        elif Self.T == UInt8:
            return rebind[Self.T](FuzzableUInt8.generate(rng))
        elif Self.T == UInt16:
            return rebind[Self.T](FuzzableUInt16.generate(rng))
        elif Self.T == UInt32:
            return rebind[Self.T](FuzzableUInt32.generate(rng))
        elif Self.T == UInt64:
            return rebind[Self.T](FuzzableUInt64.generate(rng))
        elif Self.T == Int:
            return rebind[Self.T](FuzzableInt.generate(rng))
        elif Self.T == String:
            return rebind[Self.T](FuzzableString.generate(rng))
        else:
            comptime assert (
                False
            ), "Gen[T]: unsupported T; write a FuzzableXXX helper"
        return alloc(Layout[Self.T](length=1)).unsafe_leak()[]

    @staticmethod
    def minimize(value: Self.T) -> List[Self.T]:
        """Return simpler variants of ``value`` for counterexample minimization.

        Args:
            value: The counterexample to simplify.

        Returns:
            A list of simpler variants (may be empty).
        """
        comptime if Self.T == Bool:
            var r = FuzzableBool.minimize(rebind[Bool](value))
            return rebind_var[List[Self.T]](r^)
        elif Self.T == UInt8:
            var r = FuzzableUInt8.minimize(rebind[UInt8](value))
            return rebind_var[List[Self.T]](r^)
        elif Self.T == UInt16:
            var r = FuzzableUInt16.minimize(rebind[UInt16](value))
            return rebind_var[List[Self.T]](r^)
        elif Self.T == UInt32:
            var r = FuzzableUInt32.minimize(rebind[UInt32](value))
            return rebind_var[List[Self.T]](r^)
        elif Self.T == UInt64:
            var r = FuzzableUInt64.minimize(rebind[UInt64](value))
            return rebind_var[List[Self.T]](r^)
        elif Self.T == Int:
            var r = FuzzableInt.minimize(rebind[Int](value))
            return rebind_var[List[Self.T]](r^)
        elif Self.T == String:
            var r = FuzzableString.minimize(rebind[String](value))
            return rebind_var[List[Self.T]](r^)
        else:
            comptime assert (
                False
            ), "Gen[T]: unsupported T; write a FuzzableXXX helper"
            return List[Self.T]()
