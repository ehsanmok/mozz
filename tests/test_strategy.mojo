"""Tests that strategies stay in range, cover it, and replay exactly."""

from std.math import isinf, isnan
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from mozz import (
    Source,
    Strategy,
    binary,
    booleans,
    dicts,
    find,
    floats,
    from_function,
    integers,
    just,
    lists,
    one_of,
    optionals,
    sample,
    sampled_from,
    scalars,
    show_value,
    text,
    tuples,
)
from mozz.rng import Xoshiro256
from mozz.source import format_tape, parse_tape

comptime N = 5_000


def test_integers_cover_a_small_range() raises:
    var seen = List[Int](length=11, fill=0)
    for v in sample(integers(-5, 5), N, seed=1):
        assert_true(v >= -5 and v <= 5)
        seen[v + 5] += 1
    for count in seen:
        assert_true(count > 0)


def test_integers_reach_both_ends() raises:
    var ranges: List[Tuple[Int, Int]] = [
        (0, 1_000_000),
        (-1_000_000, -3),
        (Int.min, Int.max),
        (Int.max - 1, Int.max),
        (7, 7),
        (Int.min, -1),
    ]
    for r in ranges:
        var low = False
        var high = False
        for v in sample(integers(r[0], r[1]), N, seed=2):
            assert_true(v >= r[0] and v <= r[1])
            low |= v == r[0]
            high |= v == r[1]
        assert_true(low and high, String(r[0], " to ", r[1]))


def test_every_integer_width() raises:
    comptime types: List[DType] = [
        .int8,
        .int16,
        .int32,
        .int64,
        .uint8,
        .uint16,
        .uint32,
        .uint64,
    ]
    comptime for i in range(len(types)):
        comptime assert types[i].is_integral()
        comptime T = Scalar[types[i]]
        var low = False
        var high = False
        for v in sample(scalars[types[i]](), N, seed=3):
            low |= v == T.min
            high |= v == T.max
        assert_true(low and high)


def test_empty_ranges_are_errors() raises:
    with assert_raises(contains="empty range"):
        _ = integers(5, 4)
    with assert_raises(contains="empty range"):
        _ = floats(1, 0)
    with assert_raises(contains="length"):
        _ = lists(integers(), min_len=3, max_len=2)
    with assert_raises(contains="at least one"):
        _ = sampled_from(List[Int]())


def test_floats_stay_in_range() raises:
    for v in sample(floats(-1.5, 2.25), N, seed=4):
        assert_true(v >= -1.5 and v <= 2.25)
    for v in sample(floats[DType.float32](0.1, 0.2), N, seed=5):
        var wide = Float64(v)
        assert_true(wide >= 0.1 and wide <= 0.2, String(v))
    for v in sample(floats[DType.float16](), N, seed=6):
        assert_false(isnan(v) or isinf(v))


def test_special_floats_need_permission() raises:
    var nans = 0
    var infinities = 0
    for v in sample(floats(), N, seed=7):
        assert_false(isnan(v) or isinf(v))
    for v in sample(floats(allow_nan=True, allow_infinity=True), N, seed=7):
        nans += Int(isnan(v))
        infinities += Int(isinf(v))
    assert_true(nans > 0 and infinities > 0)
    # A limit on one side rules out infinity there.
    for v in sample(floats(0, allow_infinity=True), N, seed=8):
        assert_true(v >= 0)


def test_text_is_valid_and_bounded() raises:
    var wide = 0
    for s in sample(text(min_len=2, max_len=6), N, seed=9):
        _ = String(from_utf8=s.as_bytes())  # raises if malformed
        var n = s.count_codepoints()
        assert_true(n >= 2 and n <= 6)
        wide += Int(n < s.byte_length())
    assert_true(wide > 0)


def test_text_keeps_to_its_alphabet() raises:
    for s in sample(text("xyé"), 500, seed=10):
        for c in s.codepoint_slices():
            assert_true(c == "x" or c == "y" or c == "é")


def test_lengths() raises:
    var longest = 0
    var empty = 0
    for xs in sample(lists(booleans(), max_len=20), N, seed=11):
        longest = max(longest, len(xs))
        empty += Int(len(xs) == 0)
    assert_equal(longest, 20)
    assert_true(empty > 0)
    for data in sample(binary(min_len=3, max_len=3), 100, seed=12):
        assert_equal(len(data), 3)


def test_dict_keys_are_distinct() raises:
    for d in sample(
        dicts(integers(0, 20), text(), min_len=5, max_len=10), 500, seed=13
    ):
        assert_true(len(d) >= 5 and len(d) <= 10)
    # Only three keys exist, so ten entries are impossible.
    with assert_raises(contains="rejected"):
        _ = sample(dicts(integers(0, 2), booleans(), min_len=10), 1, seed=14)


def test_optionals_and_choices() raises:
    var none = 0
    for v in sample(optionals(just(3)), 1_000, seed=15):
        none += Int(not v)
        assert_equal(v.or_else(3), 3)
    assert_true(none > 100 and none < 500)
    var seen = List[Int](length=5, fill=0)
    for v in sample(
        one_of(just(0), integers(1, 2), sampled_from([3, 4])), 1_000, seed=16
    ):
        seen[v] += 1
    for count in seen:
        assert_true(count > 0)


def test_combinators() raises:
    var strategy = (
        integers(1, 50)
        .filter(lambda (v: Int) -> Bool: v % 7 == 0)
        .map(lambda (var v: Int) -> Int: v * 10)
    )
    for v in sample(strategy, 1_000, seed=17):
        assert_true(v % 70 == 0 and v > 0)

    def of_length(var n: Int) raises -> type_of(lists(booleans())):
        return lists(booleans(), min_len=n, max_len=n)

    for xs in sample(integers(2, 4).flat_map(of_length), 500, seed=18):
        assert_true(len(xs) >= 2 and len(xs) <= 4)


def test_strategies_own_their_values() raises:
    """A tuple moves its parts in and out without copying or leaking."""
    for item in sample(
        tuples(text(min_len=1), lists(text(), max_len=3), integers()),
        2_000,
        seed=19,
    ):
        assert_true(item[0].byte_length() > 0)
        assert_true(len(item[1]) <= 3)


def _check_replay[S: Strategy](strategy: S, name: String) raises:
    """A recorded value must come back from its tape, and the tape must
    survive being written out."""
    var rng = Xoshiro256(77)
    for _ in range(300):
        var recorded = Source(rng, record=True)
        var value = show_value(strategy.draw(recorded))
        # Recording must not change what is drawn.
        var live = Source(rng)
        assert_equal(show_value(strategy.draw(live)), value, name)
        var tape = parse_tape(format_tape(recorded.tape))
        assert_equal(tape, recorded.tape)
        var replayed = Source(replay=tape^)
        assert_equal(show_value(strategy.draw(replayed)), value, name)
        assert_equal(replayed.tape, recorded.tape, name)
        rng = live.rng


def test_replay_is_exact() raises:
    _check_replay(integers(), "integers")
    _check_replay(floats(allow_nan=True, allow_infinity=True), "floats")
    _check_replay(text(), "text")
    _check_replay(lists(lists(integers(0, 9))), "nested lists")
    _check_replay(dicts(integers(0, 5), text()), "dicts")
    _check_replay(tuples(booleans(), optionals(binary())), "tuples")
    _check_replay(
        integers(0, 99).filter(lambda (v: Int) -> Bool: v % 9 == 0), "filter"
    )

    def pair(mut src: Source) raises -> Tuple[Int, Int]:
        var low = src.draw(integers(0, 100))
        return (low, src.draw(integers(low, 100)))

    _check_replay(
        from_function(pair).filter(
            lambda (p: Tuple[Int, Int]) -> Bool: p[0] != p[1]
        ),
        "from_function",
    )


def test_any_tape_gives_a_value() raises:
    """Shrinking edits tapes blindly, so none may be invalid."""
    var strategy = tuples(
        integers(5, 10), lists(text(max_len=3), max_len=4), floats(1, 2)
    )
    var rng = Xoshiro256(5)
    for _ in range(3_000):
        var tape = List[UInt64]()
        for _ in range(Int(rng.next_below(12))):
            tape.append(rng.next_u64() >> rng.next_below(64))
        var src = Source(replay=tape^)
        var value = strategy.draw(src)
        assert_true(value[0] >= 5 and value[0] <= 10)
        assert_true(len(value[1]) <= 4)
        assert_true(value[2] >= 1 and value[2] <= 2)


def test_parse_tape_rejects_garbage() raises:
    for bad in ["", "1..2", "xyz", "1.2.", "11111111111111111"]:
        with assert_raises(contains="replay string"):
            _ = parse_tape(bad)


@fieldwise_init
struct Plain(Copyable):
    var id: Int
    var tags: List[String]


def test_show_value() raises:
    assert_equal(
        show_value(Plain(3, ["a", "b\n"])), "Plain(id=3, tags=['a', 'b\\n'])"
    )
    assert_equal(show_value(("x", 1)), "('x', 1)")
    assert_equal(show_value(Optional[String]("q")), "'q'")
    assert_equal(show_value({"k": 1}), "{'k': 1}")


def test_wide_integers_stay_in_range() raises:
    var low = UInt128(1) << 70
    for v in sample(scalars[DType.uint128](low, low + 10), 500, seed=1):
        assert_true(v >= low and v <= low + 10, String(v))
    var bound = Int256(1) << 200
    var signs = [0, 0]
    for v in sample(scalars[DType.int256](-bound, bound), 500, seed=1):
        assert_true(v >= -bound and v <= bound, String(v))
        signs[Int(v < 0)] += 1
    assert_true(signs[0] > 100 and signs[1] > 100)
    for v in sample(scalars[DType.int128](high=Int128(-5)), 500, seed=1):
        assert_true(v <= -5, String(v))


def test_wide_integers_shrink_to_the_boundary() raises:
    var least = (UInt256(1) << 130) + 7
    assert_equal(
        find(
            scalars[DType.uint256](),
            lambda (v: UInt256) {var least} -> Bool: v >= least,
            seed=1,
        ),
        least,
    )
    assert_equal(
        find(
            scalars[DType.int128](),
            lambda (v: Int128) -> Bool: v < -(Int128(1) << 100),
            seed=1,
        ),
        -(Int128(1) << 100) - 1,
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
