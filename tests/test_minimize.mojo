"""Tests for the delta-debugging minimizer."""

from std.testing import TestSuite, assert_equal, assert_raises, assert_true

from mozz import minimize_bytes
from mozz.minimize import ddmin


def test_keeps_only_the_needed_byte() raises:
    var input = List[UInt8](length=1_000, fill=0)
    input[617] = 0xFF
    assert_equal(
        minimize_bytes(input, lambda (d: List[UInt8]) -> Bool: 0xFF in d),
        [UInt8(0xFF)],
    )


def test_keeps_scattered_bytes_in_order() raises:
    def needs_all(data: List[UInt8]) raises -> Bool:
        var want: List[UInt8] = [7, 8, 9]
        var at = 0
        for b in data:
            if at < 3 and b == want[at]:
                at += 1
        return at == 3

    var input = List[UInt8](length=300, fill=0)
    input[3] = 7
    input[150] = 8
    input[299] = 9
    assert_equal(minimize_bytes(input, needs_all), [UInt8(7), 8, 9])


def test_tries_the_empty_input() raises:
    """0.2.3 stopped at one byte."""

    def always(data: List[UInt8]) raises -> Bool:
        return True

    assert_equal(len(minimize_bytes([UInt8(1), 2, 3], always)), 0)


def test_error_counts_as_crash() raises:
    def raises_on_five(data: List[UInt8]) raises -> Bool:
        if 5 in data:
            raise Error("boom")
        return False

    assert_equal(minimize_bytes([UInt8(1), 5, 2], raises_on_five), [UInt8(5)])


def test_rejects_a_passing_input() raises:
    def never(data: List[UInt8]) raises -> Bool:
        return False

    with assert_raises(contains="does not trigger"):
        _ = minimize_bytes([UInt8(1)], never)


def test_result_is_one_minimal() raises:
    """Removing any one byte must make the failure go away."""

    def sums_high(data: List[UInt8]) raises -> Bool:
        var total = 0
        for b in data:
            total += Int(b)
        return total >= 100

    var input = List[UInt8]()
    for i in range(64):
        input.append(UInt8(i % 13))
    var small = minimize_bytes(input, sums_high)
    assert_true(sums_high(small))
    for i in range(len(small)):
        var shorter = small.copy()
        _ = shorter.pop(i)
        assert_true(not sums_high(shorter))


def test_check_limit() raises:
    var calls = 0

    def count(data: List[UInt8]) raises {mut calls} -> Bool:
        calls += 1
        return len(data) == 100

    var input = List[UInt8](length=100, fill=1)
    assert_equal(len(ddmin(input, count, max_checks=20)), 100)
    assert_equal(calls, 20)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
