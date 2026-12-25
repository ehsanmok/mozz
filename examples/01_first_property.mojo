"""A property, a bug, and the report that comes out.

Run:
    pixi run run examples/01_first_property.mojo
"""

from mozz import forall, integers


def average(a: Int32, b: Int32) -> Int32:
    """Correct for small numbers, wrong once ``a + b`` overflows."""
    return (a + b) // 2


def average_is_between(pair: Tuple[Int32, Int32]) -> Bool:
    var low = min(pair[0], pair[1])
    var high = max(pair[0], pair[1])
    var middle = average(low, high)
    return low <= middle and middle <= high


def main() raises:
    # Holds for every value tried.
    forall(integers(-1_000, 1_000), lambda (v: Int) -> Bool: v * v >= 0)

    # Does not. The tuple is generated from its type.
    try:
        forall[Tuple[Int32, Int32]](average_is_between, seed=1)
    except e:
        print(e)
        return
    raise Error("expected a failure")
