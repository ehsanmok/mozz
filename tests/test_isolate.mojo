"""Tests for running code in a forked child."""

from std.os import abort
from std.testing import TestSuite, assert_equal, assert_true
from std.time import perf_counter_ns

from mozz.isolate import OutcomeKind, SharedMemory, run_isolated


def test_return_and_output() raises:
    """A normal return is reported along with what was printed."""

    def body() raises:
        print("hello from the child")

    var outcome = run_isolated(body)
    assert_true(outcome.kind == OutcomeKind.RETURNED)
    assert_true("hello from the child" in outcome.output)
    assert_equal(outcome.message, "")


def test_raise_carries_the_message() raises:
    """A raised error keeps its text."""

    def body() raises:
        raise Error("bad header")

    var outcome = run_isolated(body)
    assert_true(outcome.kind == OutcomeKind.RAISED)
    assert_equal(outcome.message, "bad header")


def test_abort_is_survived() raises:
    """The caller outlives an abort and gets its message."""

    def body() raises:
        abort("reached the unreachable")

    var outcome = run_isolated(body)
    assert_true(outcome.kind == OutcomeKind.ABORTED)
    assert_true("reached the unreachable" in outcome.message)


def test_out_of_bounds_is_survived() raises:
    """A failed bounds check is an abort."""
    var items: List[Int] = [1, 2, 3]
    var index = 7

    def body() raises {var items^, var index}:
        print(items[index])

    assert_true(run_isolated(body).kind == OutcomeKind.ABORTED)


def test_timeout_kills_the_child() raises:
    """An endless loop is stopped close to its limit."""

    def body() raises:
        var x: UInt64 = 1
        while x != 0:
            x = x * 6364136223846793005 | 1

    var start = perf_counter_ns()
    var outcome = run_isolated(body, timeout_ms=100)
    var spent = (perf_counter_ns() - start) // 1_000_000
    assert_true(outcome.kind == OutcomeKind.TIMED_OUT)
    assert_true(spent >= 100 and spent < 2000)


def test_large_output_does_not_block() raises:
    """A child that prints more than a pipe holds still finishes."""

    def body() raises:
        for _ in range(20_000):
            print("0123456789")

    var outcome = run_isolated(body, timeout_ms=20_000)
    assert_true(outcome.kind == OutcomeKind.RETURNED)
    assert_equal(outcome.output.byte_length(), 220_000)


def test_child_writes_stay_in_the_child() raises:
    """Only shared memory crosses back."""
    var shared = SharedMemory(4096)
    var local = 0

    def body() raises {imm shared, mut local}:
        local = 5
        shared.store(3, 99)

    _ = run_isolated(body)
    assert_equal(local, 0)
    assert_equal(shared.load(3), 99)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
