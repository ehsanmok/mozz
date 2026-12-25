"""Shrink strategies that work on values.

`forall` already shrinks every strategy by itself (see `mozz.shrink`), and
that is the right choice for almost all tests. Pass a `ShrinkStrategy` when
you want a particular kind of minimal value, or when only you know what
"simpler" means:

```mojo
from mozz import BoundaryShrink, NeutralShrink, compose_shrink, forall

@fieldwise_init
struct Packet(Copyable, Writable):
    var length: UInt16
    var body: String

def main() raises:
    forall[Packet](
        lambda (p: Packet) -> Bool: Int(p.length) <= 65_535,
        shrink=compose_shrink[Packet](
            BoundaryShrink[UInt16](), NeutralShrink[String]()
        ),
    )
```
"""

from std.builtin.rebind import downcast
from std.collections import Set
from std.math import isfinite, trunc
from std.memory import MaybeUninit
from std.sys import size_of

from .arbitrary import (
    Fuzzable,
    FuzzableString,
    _simpler_integers,
)
from .derive import Arbitrary, _FLOATS, _INTEGERS, _position
from .strategy import Generable


trait ShrinkStrategy(Deinitable, Movable):
    """Proposes simpler forms of a failing value.

    `forall` tests the candidates in order, moves to the first one that still
    fails, and asks again. A strategy therefore must not lead back to a value
    it came from. It does not decide what counts as a failure; `forall` does.
    """

    comptime Value: Generable
    """The type it simplifies."""

    def shrink(self, value: Self.Value) raises -> List[Self.Value]:
        """List simpler values, most promising first.

        Args:
            value: A value that fails.

        Returns:
            Candidates; empty if there is nothing simpler.

        Raises:
            Error: To stop shrinking.
        """
        ...


struct NeutralShrink[T: Copyable & Deinitable](ShrinkStrategy):
    """Moves toward the neutral value: 0, `False`, empty, `None`.

    Distances halve, so the search ends on the exact boundary. Structs shrink
    one field at a time, the first field first. This is also what
    `minimize_value` uses.

    Parameters:
        T: The type.
    """

    comptime Value = Self.T
    """The type it simplifies."""

    def __init__(out self):
        """Create the strategy."""
        pass

    def shrink(self, value: Self.T) raises -> List[Self.T]:
        """List values closer to neutral.

        Args:
            value: A value that fails.

        Returns:
            Candidates, simplest first.

        Raises:
            Error: Never.
        """
        return minimize_value(value)


struct BoundaryShrink[T: Copyable & Deinitable](ShrinkStrategy):
    """Moves integers to a well-known limit: 0, 1, -1, the ends of the range,
    then powers of two and their neighbors.

    A failure at 65535 says more about a 16-bit length than one at 51207.
    Values that fail at no limit stay as found.

    Parameters:
        T: An integer type.
    """

    comptime Value = Self.T
    """The type it simplifies."""

    def __init__(out self):
        """Create the strategy."""
        comptime assert (
            _position[Self.T, _INTEGERS]() >= 0
        ), "BoundaryShrink works on integers"

    def shrink(self, value: Self.T) raises -> List[Self.T]:
        """List the limits that rank before `value`.

        Args:
            value: A value that fails.

        Returns:
            Candidates, best known first.

        Raises:
            Error: Never.
        """
        comptime dtype = _INTEGERS[_position[Self.T, _INTEGERS]()]
        comptime Number = Scalar[dtype]
        ref number = rebind[Number](value)
        var limits: List[Number] = [0, 1, ~Number(0), Number.max, Number.min]
        for bit in range(1, size_of[Number]() * 8 - 1):
            var power = Number(1) << Number(bit)
            limits.extend([power, power - 1, power + 1])
        var out = List[Self.T]()
        for limit in limits:
            if limit == number:
                break
            out.append(rebind[Self.T](limit).copy())
        return out^


struct RemoveElement[E: Copyable & Deinitable](ShrinkStrategy):
    """Drops elements from a list and leaves the rest as they are.

    Useful when the elements are recorded data that should not be altered.

    Parameters:
        E: Element type.
    """

    comptime Value = List[Self.E]
    """The type it simplifies."""

    def __init__(out self):
        """Create the strategy."""
        pass

    def shrink(self, value: List[Self.E]) raises -> List[List[Self.E]]:
        """List shorter lists.

        Args:
            value: A list that fails.

        Returns:
            The empty list, then `value` without each half, each quarter, and
            so on down to single elements.

        Raises:
            Error: Never.
        """
        return _shorter_lists(value)


struct Composed[T: Copyable & Deinitable, *S: ShrinkStrategy](ShrinkStrategy):
    """Result of `compose_shrink`.

    Parameters:
        T: The struct.
        S: One strategy per field.
    """

    comptime Value = Self.T
    """The type it simplifies."""
    var _parts: Tuple[*Self.S]

    @doc_hidden
    def __init__(out self, *, var parts: Tuple[*Self.S]):
        self._parts = parts^

    def shrink(self, value: Self.T) raises -> List[Self.T]:
        """List copies of `value` with one field simplified.

        Args:
            value: A value that fails.

        Returns:
            Candidates for the first field, then the second, and so on.

        Raises:
            Error: Whatever a part raises.
        """
        comptime types = reflect[Self.T].field_types()
        comptime assert (
            reflect[Self.T].field_count() == Self.S.length
        ), "compose_shrink: give one strategy per field, in order"
        var out = List[Self.T]()
        comptime for i in range(Self.S.length):
            comptime Field = Self.S[i].Value
            comptime assert (
                types[i] == Field
            ), "compose_shrink: a strategy does not match its field's type"
            ref field = rebind[Field](reflect[Self.T].field_ref[i](value))
            for var simpler in self._parts[i].shrink(field):
                out.append(_with_field[i](value, simpler^))
        return out^


def compose_shrink[
    T: Copyable & Deinitable, *S: ShrinkStrategy
](var *parts: *S) -> Composed[T, *S]:
    """Shrink a struct with a strategy of your choice for each field.

    Parameters:
        T: The struct.
        S: Types of the strategies.

    Args:
        parts: One strategy per field, in declaration order.

    Returns:
        A strategy for the whole struct.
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
    return Composed[T, *S](parts=slot^.unsafe_assume_init())


# ── Deriving a minimizer ──────────────────────────────────────────────────────


def minimize_value[T: Copyable & Deinitable](value: T) -> List[T]:
    """List simpler forms of a value, derived from its type.

    Handles numbers, `Bool`, `String`, `List`, `Optional`, `Dict`, `Set` and
    structs of these, and calls `minimize` on types that are `Fuzzable`.

    Anything else has no simpler form. That includes `Arbitrary` types and
    structs with a private field, one whose name starts with an underscore:
    changing a field on its own could break a rule the type relies on.

    Parameters:
        T: The type.

    Args:
        value: Value to simplify.

    Returns:
        Candidates, simplest first.
    """
    comptime integer = _position[T, _INTEGERS]()
    comptime float = _position[T, _FLOATS]()
    comptime if integer >= 0:
        comptime dtype = _INTEGERS[integer]
        comptime assert dtype.is_integral()
        return rebind_var[List[T]](
            _simpler_integers(rebind[Scalar[dtype]](value))
        )
    elif float >= 0:
        comptime dtype = _FLOATS[float]
        comptime assert dtype.is_floating_point()
        return rebind_var[List[T]](
            _simpler_floats(rebind[Scalar[dtype]](value))
        )
    elif T == Bool:
        var out = List[Bool]()
        if rebind[Bool](value):
            out.append(False)
        return rebind_var[List[T]](out^)
    elif T == String:
        return rebind_var[List[T]](
            FuzzableString.minimize(rebind[String](value))
        )
    elif conforms_to(T, Fuzzable):
        comptime F = downcast[T, Fuzzable]
        return rebind_var[List[T]](F.minimize(rebind[F](value)))
    elif conforms_to(T, _Shrinks):
        comptime C = downcast[T, _Shrinks & Copyable & Deinitable]
        return rebind_var[List[T]](rebind[C](value)._simpler())
    elif _has_open_fields[T]():
        comptime types = reflect[T].field_types()
        var out = List[T]()
        comptime for i in range(reflect[T].field_count()):
            comptime if conforms_to(types[i], Copyable & Deinitable):
                comptime Field = downcast[types[i], Copyable & Deinitable]
                ref field = rebind[Field](reflect[T].field_ref[i](value))
                for var simpler in minimize_value(field):
                    out.append(_with_field[i](value, simpler^))
        return out^
    else:
        return List[T]()


def _has_open_fields[T: AnyType]() -> Bool:
    """Whether the fields of `T` can be changed one at a time."""
    comptime if conforms_to(T, Arbitrary) or not reflect[T].is_struct():
        return False
    else:
        comptime names = reflect[T].field_names()
        comptime for i in range(reflect[T].field_count()):
            comptime if names[i].startswith("_"):
                return False
        return True


trait _Shrinks:
    """Marks the containers `minimize_value` knows."""

    def _simpler(self) -> List[Self]:
        ...


__extension List(_Shrinks):
    def _simpler(self) -> List[Self]:
        comptime E = downcast[Self.T, Copyable & Deinitable]
        comptime if not conforms_to(Self.T, Copyable & Deinitable):
            return List[Self]()
        else:
            ref items = rebind[List[E]](self)
            var out = _shorter_lists(items)
            for i in range(len(items)):
                for var simpler in minimize_value(items[i]):
                    var changed = items.copy()
                    changed[i] = simpler^
                    out.append(changed^)
            return rebind_var[List[Self]](out^)


__extension Optional(_Shrinks):
    def _simpler(self) -> List[Self]:
        comptime E = downcast[Self.T, Copyable & Deinitable]
        comptime if not conforms_to(Self.T, Copyable & Deinitable):
            return List[Self]()
        else:
            ref present = rebind[Optional[E]](self)
            var out = List[Optional[E]]()
            if present:
                out.append(None)
                for var simpler in minimize_value(present.value()):
                    out.append(Optional(simpler^))
            return rebind_var[List[Self]](out^)


__extension Dict(_Shrinks):
    def _simpler(self) -> List[Self]:
        """Drop everything, then each entry on its own."""
        comptime K = downcast[Self.K, KeyElement & Generable]
        comptime V = downcast[Self.V, Generable]
        comptime if not conforms_to(Self.K, Generable) or not conforms_to(
            Self.V, Generable
        ) or Self.S != Dict[K, V].S:
            return List[Self]()
        else:
            ref whole = rebind[Dict[K, V]](self)
            var out = List[Dict[K, V]]()
            if len(whole) > 0:
                out.append(Dict[K, V]())
            for skipped in range(len(whole) if len(whole) > 1 else 0):
                var smaller = Dict[K, V]()
                var i = 0
                for item in whole.items():
                    if i != skipped:
                        smaller[item.key.copy()] = item.value.copy()
                    i += 1
                out.append(smaller^)
            return rebind_var[List[Self]](out^)


__extension Set(_Shrinks):
    def _simpler(self) -> List[Self]:
        """Drop everything, then each element on its own."""
        comptime E = downcast[Self.T, KeyElement & Generable]
        comptime if not conforms_to(Self.T, Generable) or Self != Set[E]:
            return List[Self]()
        else:
            ref whole = rebind[Set[E]](self)
            var out = List[Set[E]]()
            if len(whole) > 0:
                out.append(Set[E]())
            for skipped in range(len(whole) if len(whole) > 1 else 0):
                var smaller = Set[E]()
                var i = 0
                for item in whole:
                    if i != skipped:
                        smaller.add(item.copy())
                    i += 1
                out.append(smaller^)
            return rebind_var[List[Self]](out^)


def _with_field[
    i: Int, T: Copyable & Deinitable, Field: Generable
](value: T, var field: Field) -> T:
    """Copy a struct with field `i` replaced."""
    var out = value.copy()
    rebind[Field](reflect[T].field_ref[i](out)) = field^
    return out^


def _shorter_lists[E: Copyable & Deinitable](value: List[E]) -> List[List[E]]:
    var n = len(value)
    var out = List[List[E]]()
    if n == 0:
        return out^
    out.append(List[E]())
    var size = n // 2
    while size > 0:
        var end = n
        while end > 0:
            var start = max(0, end - size)
            var shorter = List[E](value[:start])
            shorter.extend(value[end:])
            out.append(shorter^)
            end = start
        size //= 2
    return out^


def _simpler_floats[
    dtype: DType
](value: Scalar[dtype]) -> List[Scalar[dtype]] where dtype.is_floating_point():
    """List plainer numbers: 0, the positive form, whole numbers, halves."""
    var out = List[Scalar[dtype]]()
    if value == 0:
        return out^
    out.append(0)
    if not isfinite(value):
        out.extend([1, Scalar[dtype].max_finite])
        return out^
    if value < 0:
        out.append(-value)
    var whole = trunc(value)
    if whole != value:
        out.append(whole)
        # Half steps are the plainest fractions; finer ones stay as they are.
        var halves = trunc(value * 2) / 2
        if halves != value and halves != whole:
            out.append(halves)
        return out^
    if abs(value.cast[DType.float64]()) >= 9e15:
        out.append(value / 2)
        return out^
    for step in _simpler_integers(Int64(value.cast[DType.float64]())):
        var number = step.cast[dtype]()
        if number != 0 and number != -value and number != value:
            out.append(number)
    return out^
