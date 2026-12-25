"""Tests for property testing on a device. Needs an accelerator."""

from std.sys import is_gpu
from std.testing import (
    TestSuite,
    assert_equal,
    assert_raises,
    assert_true,
)

from mozz import show_value
from mozz.gpu import (
    Chooser,
    DeviceArbitrary,
    agree,
    draw_integer,
    draw_value,
    forall,
)
from mozz.gpu.draws import Draws


struct Particle(ImplicitlyCopyable, RegisterPassable, Writable):
    var mass: Float32
    var speed: SIMD[DType.float32, 2]
    var kind: UInt8


struct Slice(DeviceArbitrary, ImplicitlyCopyable, RegisterPassable, Writable):
    var start: Int32
    var end: Int32

    def __init__(out self, start: Int32, end: Int32):
        self.start = start
        self.end = end

    @staticmethod
    def arbitrary[C: Chooser](mut src: C) -> Self:
        var start = draw_integer[DType.int32](src, 0, 1_000)
        return Self(start, draw_integer(src, start, 1_000))


def _error(run: Some[def() raises -> None]) raises -> String:
    try:
        run()
    except e:
        return String(e)
    raise Error("expected a failure")


def always(v: UInt32) -> Bool:
    return True


def below_million(v: UInt32) -> Bool:
    return v < 1_000_000


def rare(v: UInt32) -> Bool:
    return (v & 0xFFFFFF) != 0xABCDEF


def light_or_slow(p: Particle) -> Bool:
    return p.mass < 100 or p.speed[1] > -3 or p.kind == 0


def is_ordered(s: Slice) -> Bool:
    return s.start <= s.end


def is_short(s: Slice) -> Bool:
    return s.end - s.start < 50


def test_passing_property() raises:
    forall[always](trials=1 << 22, seed=1)


def test_failure_shrinks_to_the_boundary() raises:
    var report = _error(lambda () raises -> None: forall[below_million](seed=1))
    assert_true("value:    1000000\n" in report, report)
    assert_true("seed:     1\n" in report, report)
    assert_equal(
        report, _error(lambda () raises -> None: forall[below_million](seed=1))
    )


def test_replay() raises:
    with assert_raises(contains="value:    1000000\n"):
        forall[below_million](replay="f4240")
    forall[below_million](replay="f423f")


def test_rare_failure_is_found() raises:
    """One value in 16 million fails; that is a quick job for a device."""
    with assert_raises(contains="value:    11259375\n"):
        forall[rare](trials=1 << 28, seed=3)


def test_struct_is_derived_and_shrunk() raises:
    var report = _error(lambda () raises -> None: forall[light_or_slow](seed=1))
    assert_true(
        "value:    Particle(mass=100.0, speed=[0.0, -3.0], kind=1)\n" in report,
        report,
    )


def differs_from_host(v: UInt32) -> Bool:
    comptime if is_gpu():
        return v < 9
    return True


def test_host_disagreement_is_pointed_out() raises:
    with assert_raises(contains="passes on the host"):
        forall[differs_from_host](seed=1)


def test_device_arbitrary() raises:
    forall[is_ordered](trials=1 << 22, seed=1)
    with assert_raises(contains="Slice(start=0, end=50)"):
        forall[is_short](seed=1)


def test_trial_count_is_exact_across_batches() raises:
    """The device's first failure must be the host's first failure, also past
    the first batch."""
    var report = _error(
        lambda () raises -> None: forall[rare](trials=1 << 28, seed=3)
    )
    var number = atol(report.split("after ")[1].split(" ")[0]) - 1
    assert_true(number > 1 << 22, report)
    for i in range(number + 1):
        var draws = Draws(3, UInt64(i))
        assert_equal(rare(draw_value[UInt32](draws)), i != number)


def mixed(p: Particle) -> SIMD[DType.uint32, 2]:
    return SIMD[DType.uint32, 2](UInt32(p.kind) * 77, UInt32(p.mass > 1_000))


def differs(v: Int32) -> Int32:
    comptime if is_gpu():
        return v if v < 500 else 0
    return v


def test_agree() raises:
    agree[mixed](trials=1 << 18, seed=1)
    var report = _error(lambda () raises -> None: agree[differs](seed=1))
    assert_true("value:    500\n" in report, report)
    assert_true("0 on the device, 500 on the host" in report, report)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
