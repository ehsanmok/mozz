"""Tests for derived generators, derived minimizers and shrink strategies."""

from std.collections import Deque, Set
from std.os import abort
from std.tempfile import TemporaryDirectory
from std.testing import (
    TestSuite,
    assert_equal,
    assert_raises,
    assert_true,
)

from mozz import (
    Arbitrary,
    BoundaryShrink,
    Fuzzable,
    Gen,
    NeutralShrink,
    RemoveElement,
    ShrinkStrategy,
    Source,
    arbitrary,
    assume,
    compose_shrink,
    find,
    forall,
    integers,
    lists,
    minimize_value,
    sample,
    show_value,
)
from mozz.isolate import OutcomeKind, run_isolated
from mozz.rng import Xoshiro256


@fieldwise_init
struct Color(Equatable, ImplicitlyCopyable, Writable):
    var r: UInt8
    var g: UInt8
    var b: UInt8

    def inverted(self) -> Self:
        return Self(255 - self.r, 255 - self.g, 255 - self.b)


@fieldwise_init
struct Order(Copyable):
    var id: Int
    var customer: String
    var colors: List[Color]
    var discount: Optional[Float32]
    var stock: Dict[String, Int32]
    var position: Tuple[Int16, Bool]
    var tags: Set[Int]


@fieldwise_init
struct Numbers(Copyable):
    var a: Int8
    var b: Int16
    var c: Int32
    var d: Int64
    var e: Int128
    var f: UInt16
    var g: UInt32
    var h: UInt64
    var i: UInt256
    var j: Float16
    var k: Float32
    var l: Float64
    var m: Bool


@fieldwise_init
struct Interval(Arbitrary, Copyable):
    var low: Int
    var high: Int

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        var low = src.draw(integers(0, 100))
        return Self(low, src.draw(integers(low, 100)))


@fieldwise_init
struct Even(Fuzzable, ImplicitlyCopyable, Writable):
    """A type written for 0.2."""

    var value: Int

    @staticmethod
    def generate(mut rng: Xoshiro256) -> Self:
        return Self(Int(rng.next_below(1_000)) * 2)

    @staticmethod
    def minimize(value: Self) -> List[Self]:
        if value.value == 0:
            return []
        return [Self(0), Self(value.value // 4 * 2), Self(value.value - 2)]


def test_forall_type() raises:
    forall[Color](lambda (c: Color) -> Bool: c.inverted().inverted() == c)
    with assert_raises(contains="value:    Color(r=0, g=200, b=0)\n"):
        forall[Color](lambda (c: Color) -> Bool: c.g < 200, seed=1)


def test_every_field_is_generated() raises:
    var ids = 0
    var customers = 0
    var colors = 0
    var discounts = 0
    var stock = 0
    var flags = 0
    var tags = 0
    for order in sample(arbitrary[Order](), 500, seed=1):
        ids += Int(order.id != 0)
        customers += Int(order.customer.byte_length() > 0)
        colors += len(order.colors)
        discounts += Int(Bool(order.discount))
        stock += len(order.stock)
        flags += Int(order.position[1])
        tags += len(order.tags)
    for count in [ids, customers, colors, discounts, stock, flags, tags]:
        assert_true(count > 50)


def test_nested_struct_shrinks_field_by_field() raises:
    def wanted(order: Order) -> Bool:
        return (
            len(order.colors) >= 1
            and order.colors[0].b > 9
            and order.position[0] < -4
        )

    assert_equal(
        show_value(find(arbitrary[Order](), wanted, seed=2)),
        (
            "Order(id=0, customer='', colors=[Color(r=0, g=0, b=10)],"
            " discount=None, stock={}, position=(-5, False), tags={})"
        ),
    )


def test_every_number_type() raises:
    var negative = 0
    var wide = 0
    for n in sample(arbitrary[Numbers](), 500, seed=3):
        negative += Int(n.e < 0)
        wide += Int(n.i > UInt256(UInt64.max))
    assert_true(negative > 100 and wide > 100)
    assert_equal(
        show_value(
            find(
                arbitrary[Numbers](),
                lambda (n: Numbers) -> Bool: n.e < -1_000 and n.k > 2,
                seed=3,
            )
        ),
        (
            "Numbers(a=0, b=0, c=0, d=0, e=-1001, f=0, g=0, h=0, i=0, j=0.0,"
            " k=3.0, l=0.0, m=False)"
        ),
    )


def test_custom_arbitrary_is_used_at_any_depth() raises:
    forall[Interval](lambda (i: Interval) -> Bool: i.low <= i.high)
    forall[List[Interval]](all_ordered)
    with assert_raises(contains="Interval(low=0, high=10)"):
        forall[Interval](
            lambda (i: Interval) -> Bool: i.high - i.low < 10, seed=1
        )


def all_ordered(xs: List[Interval]) -> Bool:
    for x in xs:
        if x.low > x.high:
            return False
    return True


def test_fuzzable_types_work_unchanged() raises:
    forall[Even](lambda (e: Even) -> Bool: e.value % 2 == 0)
    with assert_raises(contains="value:    Even(value=300)\n"):
        forall[Even](lambda (e: Even) -> Bool: e.value < 300, seed=1)


def test_minimize_value() raises:
    assert_equal(minimize_value(UInt8(100)), [UInt8(0), 50, 75, 88, 94, 97, 99])
    assert_equal(minimize_value(-4), [0, 4, -2, -3])
    assert_equal(minimize_value(True), [False])
    assert_equal(minimize_value(Float64(2.75)), [0.0, 2.0, 2.5])
    assert_equal(len(minimize_value(Color(0, 0, 0))), 0)
    # The first field comes first.
    assert_equal(
        minimize_value(Color(2, 1, 0)),
        [Color(0, 1, 0), Color(1, 1, 0), Color(2, 0, 0)],
    )
    var pair: List[Int] = [1, 2]
    assert_equal(
        minimize_value(pair), [List[Int](), [1], [2], [0, 2], [1, 0], [1, 1]]
    )
    assert_equal(show_value(minimize_value(Optional(2))), "[None, 0, 1]")


def test_gen_handles_structs() raises:
    var rng = Xoshiro256(seed=4)
    var first = Gen[Color].generate(rng)
    var second = Gen[Color].generate(rng)
    assert_true(first != second)
    assert_true(len(Gen[Color].minimize(Color(1, 1, 1))) == 3)
    # The whole 0.2 form, now without any generator or minimizer to write.
    with assert_raises(contains="Color(r=100, g=0, b=0)"):
        forall[Color](
            lambda (c: Color) -> Bool: c.r < 100,
            Gen[Color].generate,
            Gen[Color].minimize,
            seed=5,
        )


def test_boundary_shrink() raises:
    with assert_raises(contains="value:    65535\n"):
        forall[UInt16](
            lambda (v: UInt16) -> Bool: v < 5_000,
            shrink=BoundaryShrink[UInt16](),
            seed=1,
        )
    with assert_raises(contains="value:    5000\n"):
        forall[UInt16](
            lambda (v: UInt16) -> Bool: v < 5_000,
            shrink=NeutralShrink[UInt16](),
            seed=1,
        )


def test_remove_element_keeps_elements() raises:
    def few_large(xs: List[Int]) -> Bool:
        var large = 0
        for x in xs:
            large += Int(x > 500)
        return large < 2

    try:
        forall(
            lists(integers(0, 1_000)),
            few_large,
            shrink=RemoveElement[Int](),
            seed=1,
        )
    except e:
        var report = String(e)
        var value = report.split("value:    ")[1].split("\n")[0]
        assert_equal(len(value.split(",")), 2, report)
        assert_true("501" not in value, report)
        return
    raise Error("expected a failure")


def test_compose_shrink() raises:
    var strategy = compose_shrink[Color](
        BoundaryShrink[UInt8](), NeutralShrink[UInt8](), NeutralShrink[UInt8]()
    )
    with assert_raises(contains="value:    Color(r=255, g=30, b=0)\n"):
        forall[Color](
            lambda (c: Color) -> Bool: c.r < 100 or c.g < 30,
            shrink=strategy,
            seed=2,
        )


struct TowardBlue(ShrinkStrategy):
    comptime Value = Color

    def __init__(out self):
        pass

    def shrink(self, value: Color) raises -> List[Color]:
        if value.b == 255:
            return []
        return [Color(value.r, value.g, 255)]


def test_custom_shrink_strategy() raises:
    with assert_raises(contains="b=255)\n"):
        forall[Color](
            lambda (c: Color) -> Bool: False, shrink=TowardBlue(), seed=1
        )


def test_shrink_strategy_keeps_the_same_failure() raises:
    def prop(v: Int) raises -> Bool:
        if v > 1_000:
            raise Error("too large")
        if v > 10:
            raise Error("not implemented")
        return True

    with assert_raises(contains="value:    1001\n"):
        forall(
            integers(5_000, 1_000_000),
            prop,
            shrink=NeutralShrink[Int](),
            seed=1,
        )


def test_fuzzable_types_remember_failures() raises:
    with TemporaryDirectory() as dir:
        var file = dir + "/even.txt"
        with assert_raises(contains="Even(value=300)"):
            forall[Even](
                lambda (e: Even) -> Bool: e.value < 300,
                seed=1,
                regressions=file,
            )
        # A single trial finds it again only by reading the file.
        with assert_raises(contains="failed after 1 trial\n"):
            forall[Even](
                lambda (e: Even) -> Bool: e.value < 300,
                trials=1,
                seed=2,
                regressions=file,
            )


def test_fuzzable_types_can_be_isolated() raises:
    def prop(e: Even) -> Bool:
        if e.value >= 300:
            abort("too large")
        return True

    with assert_raises(contains="value:    Even(value=300)\n"):
        forall[Even](prop, seed=1, isolate=True)
    with assert_raises(contains="failed on examples[0]"):
        forall[Even](prop, examples=[Even(400)], isolate=True)


def test_own_shrinking_reports_a_flaky_failure() raises:
    var calls = 0

    def prop(v: Int) raises {mut calls} -> Bool:
        calls += 1
        if calls == 5:
            raise Error("only once")
        return True

    try:
        forall(integers(), prop, shrink=NeutralShrink[Int](), seed=1)
    except e:
        assert_true("then passed on the same value" in String(e), String(e))
        assert_true("only once" in String(e), String(e))
        return
    raise Error("expected a failure")


def test_minimize_value_keeps_containers_whole() raises:
    var stock: Dict[String, Int] = {"a": 1, "b": 2}
    var simpler = minimize_value(stock)
    assert_equal(show_value(simpler), "[{}, {'b': 2}, {'a': 1}]")
    assert_true("a" in simpler[2] and "a" not in simpler[1])
    var tags: Set[Int] = {1, 2}
    assert_equal(show_value(minimize_value(tags)), "[{}, {2}, {1}]")
    assert_equal(len(minimize_value(Set[Int]())), 0)
    # The standard library's own structs have rules of their own.
    var queue = Deque[Int](1, 2)
    assert_equal(len(minimize_value(queue)), 0)


def test_minimize_value_respects_arbitrary() raises:
    assert_equal(len(minimize_value(Interval(5, 9))), 0)


@fieldwise_init
struct Picky(Arbitrary, ImplicitlyCopyable):
    var value: Int

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        var value = src.draw(integers(0, 9))
        assume(value == 3)
        return Self(value)


@fieldwise_init
struct Broken(Arbitrary, ImplicitlyCopyable):
    var value: Int

    @staticmethod
    def arbitrary(mut src: Source) raises -> Self:
        raise Error("no table loaded")


def test_gen_gives_up_on_an_error() raises:
    var rng = Xoshiro256(seed=1)
    assert_equal(Gen[Picky].generate(rng).value, 3)

    def body() raises:
        var rng = Xoshiro256(seed=1)
        _ = Gen[Broken].generate(rng)

    var outcome = run_isolated(body, timeout_ms=5_000)
    assert_true(outcome.kind == OutcomeKind.ABORTED)
    assert_true("no table loaded" in outcome.message, outcome.message)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
