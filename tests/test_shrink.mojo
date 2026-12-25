"""Tests that failures shrink to their exact minimum and report it."""

from std.os import abort
from std.os.path import exists
from std.tempfile import TemporaryDirectory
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
    assume,
    booleans,
    distribution,
    find,
    floats,
    forall,
    forall_bytes,
    from_function,
    integers,
    lists,
    one_of,
    just,
    show_value,
    text,
    tuples,
)
from mozz.property import run_trials
from mozz.rng import Xoshiro256
from mozz.shrink import Attempt
from mozz.source import Mirror


def _minimum[
    S: Strategy
](strategy: S, condition: Some[def(S.Value) raises -> Bool]) raises -> String:
    """Shrink from five different starting points; all must agree."""
    var first = show_value(find(strategy, condition, seed=1))
    for seed in range(2, 6):
        assert_equal(
            show_value(find(strategy, condition, seed=UInt64(seed))), first
        )
    return first


def _sum(xs: List[Int]) -> Int:
    var total = 0
    for x in xs:
        total += x
    return total


def test_integers_stop_at_the_boundary() raises:
    assert_equal(_minimum(integers(), lambda (v: Int) -> Bool: v >= 100), "100")
    assert_equal(_minimum(integers(), lambda (v: Int) -> Bool: v <= -7), "-7")
    assert_equal(
        _minimum(integers(), lambda (v: Int) -> Bool: v > 5 or v < -5), "6"
    )
    assert_equal(
        _minimum(integers(10, 500), lambda (v: Int) -> Bool: True), "10"
    )
    assert_equal(
        _minimum(integers(-500, -10), lambda (v: Int) -> Bool: True), "-10"
    )


def test_integers_with_gaps() raises:
    """Bisection alone would get stuck on a condition that skips values."""
    assert_equal(
        _minimum(
            integers(0, 100_000),
            lambda (v: Int) -> Bool: v >= 100 and v % 7 == 0,
        ),
        "105",
    )


def test_integers_that_need_certain_bits() raises:
    assert_equal(
        _minimum(
            integers(0, 1 << 40), lambda (v: Int) -> Bool: v & 0x804 == 0x804
        ),
        "2052",
    )


def test_floats_prefer_whole_numbers() raises:
    assert_equal(
        _minimum(floats(), lambda (v: Float64) -> Bool: v > 1.3), "2.0"
    )
    assert_equal(
        _minimum(
            floats(),
            lambda (v: Float64) -> Bool: v != Float64(Int(v % 1024))
            and v > 0
            and v < 1000,
        ),
        "0.5",
    )


def test_lists() raises:
    assert_equal(
        _minimum(
            lists(integers()), lambda (xs: List[Int]) -> Bool: len(xs) >= 3
        ),
        "[0, 0, 0]",
    )
    assert_equal(
        _minimum(
            lists(integers()),
            lambda (xs: List[Int]) -> Bool: 42 in xs
            or _sum(xs) > 1_000
            and len(xs) > 1,
        ),
        "[0, 1001]",
    )
    # Two equal elements have to shrink together.
    assert_equal(
        _minimum(
            lists(integers(0, 20), max_len=30),
            lambda (xs: List[Int]) -> Bool: has_duplicate(xs),
        ),
        "[0, 0]",
    )
    assert_equal(
        _minimum(
            lists(integers(0, 100)),
            lambda (xs: List[Int]) -> Bool: not is_sorted(xs),
        ),
        "[1, 0]",
    )


def has_duplicate(xs: List[Int]) -> Bool:
    for i in range(len(xs)):
        for j in range(i):
            if xs[i] == xs[j]:
                return True
    return False


def is_sorted(xs: List[Int]) -> Bool:
    for i in range(1, len(xs)):
        if xs[i - 1] > xs[i]:
            return False
    return True


def test_nested_lists() raises:
    def total(xs: List[List[Int]]) -> Int:
        var n = 0
        for x in xs:
            n += len(x)
        return n

    assert_equal(
        _minimum(
            lists(lists(booleans().map(lambda (var b: Bool) -> Int: Int(b)))),
            lambda (xs: List[List[Int]]) -> Bool: total(xs) >= 3,
        ),
        "[[0, 0, 0]]",
    )


def test_text() raises:
    assert_equal(
        _minimum(text(), lambda (s: String) -> Bool: s.count_codepoints() >= 3),
        "'aaa'",
    )
    assert_equal(_minimum(text(), lambda (s: String) -> Bool: "Q" in s), "'Q'")


def test_shrinking_goes_through_map_and_filter() raises:
    var strategy = (
        integers(0, 10_000)
        .filter(lambda (v: Int) -> Bool: v % 3 == 0)
        .map(lambda (var v: Int) -> String: String("item-", v))
    )
    assert_equal(
        _minimum(strategy, lambda (s: String) -> Bool: s.byte_length() >= 8),
        "'item-102'",
    )


def test_shrinking_goes_through_custom_code() raises:
    """A count drawn up front must come down with the elements."""

    def counted(mut src: Source) raises -> List[Int]:
        var out = List[Int]()
        for _ in range(src.draw(integers(0, 20))):
            out.append(src.draw(integers(0, 1_000)))
        return out^

    assert_equal(
        _minimum(
            from_function(counted),
            lambda (xs: List[Int]) -> Bool: _sum(xs) >= 500,
        ),
        "[500]",
    )


def test_one_of_prefers_the_first() raises:
    assert_equal(
        _minimum(
            one_of(just(5), integers(1, 100), just(3)),
            lambda (v: Int) -> Bool: v != 5,
        ),
        "3",
    )
    # Both options take one draw, so the first wins however it was found.
    assert_equal(
        _minimum(
            one_of(integers(1, 100), integers(200, 300)),
            lambda (v: Int) -> Bool: v >= 50,
        ),
        "50",
    )


def test_shrinking_keeps_the_same_failure() raises:
    """A simpler value that fails for another reason must not take over."""

    def prop(v: Int) raises -> Bool:
        if v >= 1_000:
            raise Error("too large: ", v)
        if v >= 10:
            raise Error("not implemented: ", v)
        return True

    with assert_raises(contains="value:    1000\n"):
        forall(integers(10, 1_000_000), prop, seed=1)


def _error(run: Some[def() raises -> None]) raises -> String:
    try:
        run()
    except e:
        return String(e)
    raise Error("expected a failure")


def test_report() raises:
    def under_100(v: Int) raises -> Bool:
        if v >= 100:
            raise Error("expected at most 99, got ", v)
        return True

    def run() raises:
        forall(integers(), under_100, seed=1)

    var report = _error(run)
    assert_true("value:    100\n" in report, report)
    assert_true("found as: " in report, report)
    assert_true("error:    expected at most 99, got 100\n" in report, report)
    assert_true("seed:     1\n" in report, report)
    assert_true('replay="0.64"' in report, report)
    assert_equal(report, _error(run))

    # The replay string alone reproduces the value.
    with assert_raises(contains="value:    100\n"):
        forall(integers(), under_100, replay="0.64")
    forall(integers(), under_100, replay="0.63")


def test_fresh_seed_can_be_repeated() raises:
    def prop(v: Int) -> Bool:
        return v < 1_000_000

    var report = _error(lambda () raises -> None: forall(integers(), prop))
    var seed = UInt64(atol(report.split("seed:     ")[1].split("\n")[0]))
    assert_true(seed != 0)
    var again = _error(
        lambda () raises {var seed} -> None: forall(integers(), prop, seed=seed)
    )
    assert_equal(report, again)


def test_examples_run_first() raises:
    def prop(v: Int) -> Bool:
        return v != 123_456_789

    forall(integers(), prop, seed=1)
    with assert_raises(contains="examples[1]"):
        forall(integers(), prop, seed=1, examples=[5, 123_456_789])


def test_assume_skips() raises:
    var tested = 0

    def prop(v: Int) raises {mut tested} -> Bool:
        assume(v % 2 == 0)
        tested += 1
        return v % 2 == 0

    forall(integers(), prop, trials=200, seed=1)
    assert_equal(tested, 200)

    def never(v: Int) raises -> Bool:
        assume(False)
        return True

    with assert_raises(contains="gave up after 0 of 50"):
        forall(integers(), never, trials=50, seed=1)


def test_flaky_property_is_called_flaky() raises:
    var calls = 0

    def prop(v: Int) raises {mut calls} -> Bool:
        calls += 1
        return calls != 5

    with assert_raises(contains="passed on the same value"):
        forall(integers(), prop, seed=1)


def test_isolated_abort_shrinks() raises:
    def prop(xs: List[Int]) raises -> Bool:
        if _sum(xs) >= 1_000:
            abort("overflow")
        return True

    def run() raises:
        forall(
            lists(integers(0, 5_000)),
            prop,
            seed=1,
            isolate=True,
            max_shrinks=300,
        )

    var report = _error(run)
    assert_true("value:    [1000]\n" in report, report)
    assert_true("overflow" in report, report)


def test_isolation_gives_the_same_report() raises:
    def prop(v: Int) -> Bool:
        return v < 77

    assert_equal(
        _error(lambda () raises -> None: forall(integers(), prop, seed=9)),
        _error(
            lambda () raises -> None: forall(
                integers(), prop, seed=9, isolate=True
            )
        ),
    )
    forall(integers(0, 76), prop, seed=9, isolate=True)


def test_regressions_are_remembered() raises:
    def prop(v: Int) -> Bool:
        return v < 5_000

    def fixed(v: Int) -> Bool:
        return True

    with TemporaryDirectory() as dir:
        var path = dir + "/sub/limits.txt"
        with assert_raises(contains="value:    5000"):
            forall(integers(), prop, seed=1, regressions=path)
        assert_true(exists(path))
        # Zero trials: only the remembered value is left to find it.
        with assert_raises(contains="value:    5000"):
            forall(integers(), prop, trials=0, regressions=path)
        forall(integers(), fixed, trials=10, regressions=path)
        var text: String
        with open(path, "r") as f:
            text = f.read()
        assert_equal(len(text.splitlines()), 2)


def test_find_reports_absence() raises:
    with assert_raises(contains="no such value"):
        _ = find(integers(0, 5), lambda (v: Int) -> Bool: v > 5, trials=100)


def test_distribution() raises:
    var table = distribution(
        booleans(), lambda (b: Bool) -> String: "yes" if b else "no", seed=1
    )
    assert_true("yes" in table and "no" in table and "%" in table)


def test_forall_bytes_report() raises:
    def prop(data: List[UInt8]) -> Bool:
        return 0xAB not in data

    var report = _error(lambda () raises -> None: forall_bytes(prop, seed=3))
    assert_true("value:    ab (1 bytes" in report, report)
    assert_true("seed:     3" in report, report)


def test_failures_on_other_lines_are_other_failures() raises:
    def key(message: String) -> UInt64:
        var failure = Attempt(Source(Xoshiro256(1)))
        failure.fail(.ABORTED, message)
        return failure.key()

    var here = key("At: a.mojo:5:14: Assert Error: index 7 is out of bounds")
    assert_equal(
        here, key("At: a.mojo:5:14: Assert Error: index 92 is out of bounds")
    )
    assert_true(
        here != key("At: a.mojo:6:14: Assert Error: index 7 is out of bounds")
    )
    # What follows the description still shows the value.
    assert_equal(key("bad port: 12"), key("bad port: none"))


def test_isolated_shrinking_stays_on_the_same_line() raises:
    def prop(v: Int) -> Bool:
        var table: List[Int] = [1, 2, 3]
        if v > 1_000:
            _ = table[v]
        if v > 10:
            _ = table[v]
        return True

    with assert_raises(contains="value:    1001\n"):
        forall(integers(0, 1_000_000), prop, seed=1, isolate=True)


def test_find_ignores_values_the_condition_cannot_judge() raises:
    def condition(v: Int) raises -> Bool:
        if v < 50:
            raise Error("below the table")
        return v % 7 == 0

    assert_equal(find(integers(0, 1_000), condition, seed=1), 56)
    with assert_raises(contains="the condition raised: below the table"):
        _ = find(integers(0, 9), condition, trials=20, seed=1)


def test_isolated_trial_with_too_many_draws() raises:
    """A tape cut short must not pass for the whole trial."""

    def trial(mut src: Source) raises -> Bool:
        for _ in range(Mirror.MAX_DRAWS + 10):
            _ = src.choose(1)
        src.begin()
        _ = src.choose(1)
        src.end()
        abort("after many draws")

    def show(mut src: Source) raises -> Bool:
        return True

    try:
        run_trials(trial, show, trials=1, seed=1, max_shrinks=5, isolate=True)
    except e:
        assert_true("after many draws" in String(e), String(e))
        assert_true("too large to show" in String(e), String(e))
        assert_true("replay=" not in String(e), String(e))
        return
    raise Error("expected a failure")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
