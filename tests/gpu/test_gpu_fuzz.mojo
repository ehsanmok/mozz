"""Tests for fuzzing on a device. Needs an accelerator."""

from std.tempfile import TemporaryDirectory
from std.testing import (
    TestSuite,
    assert_equal,
    assert_raises,
    assert_true,
)

from mozz import FuzzConfig
from mozz.gpu import fuzz, replay, run_fuzz


def quiet(
    max_runs: Int = 1 << 22, seed: UInt64 = 1, crash_dir: String = ""
) -> FuzzConfig:
    return FuzzConfig(
        max_runs=max_runs, seed=seed, crash_dir=crash_dir, verbose=False
    )


def safe(data: Span[UInt8, ImmAnyOrigin]) -> Int:
    return min(len(data), 8)


def magic(data: Span[UInt8, ImmAnyOrigin]) -> Int:
    """Six exact bytes in a row: 1 in 2^48 for blind guessing."""
    comptime want = "FUZZ42"
    if len(data) < 6:
        return 0
    comptime bytes = want.as_bytes()
    comptime for i in range(6):
        comptime byte = bytes[i]
        if data[i] != byte:
            return i
    return -1


def two_bugs(data: Span[UInt8, ImmAnyOrigin]) -> Int:
    for i in range(len(data)):
        if data[i] == 0xEE:
            return -7
        if data[i] == 0xDD:
            return -9
    return 0


def test_safe_target() raises:
    fuzz[safe](quiet())
    var report = run_fuzz[safe](quiet())
    assert_equal(report.runs, 1 << 22)
    assert_equal(report.crash_hits, 0)


def test_feedback_finds_a_long_magic_value() raises:
    var report = run_fuzz[magic](quiet(1 << 25))
    assert_equal(len(report.crashes), 1)
    assert_equal(String(from_utf8=report.crashes[0].input), "FUZZ42")


def test_failures_are_told_apart_and_minimized() raises:
    var report = run_fuzz[two_bugs](quiet())
    assert_equal(len(report.crashes), 2)
    assert_equal(
        report.crashes[0].hits + report.crashes[1].hits, report.crash_hits
    )
    assert_true(min(report.crashes[0].hits, report.crashes[1].hits) > 1)
    for crash in report.crashes:
        assert_equal(len(crash.input), 1)
        var byte = crash.input[0]
        assert_true(
            ("-7" in crash.message and byte == 0xEE)
            or ("-9" in crash.message and byte == 0xDD)
        )


def test_same_seed_same_result() raises:
    var a = run_fuzz[two_bugs](quiet(1 << 21, seed=5))
    var b = run_fuzz[two_bugs](quiet(1 << 21, seed=5))
    assert_equal(a.crash_hits, b.crash_hits)
    assert_equal(a.corpus_size, b.corpus_size)
    assert_equal(a.crashes[0].original, b.crashes[0].original)


def test_replay_saved_failures() raises:
    with TemporaryDirectory() as dir:
        with assert_raises(contains="the target returned"):
            fuzz[two_bugs](quiet(crash_dir=dir))
        with assert_raises(contains="still fail"):
            replay[two_bugs](dir)
        replay[safe](dir)


def test_replay_needs_a_large_enough_size() raises:
    with TemporaryDirectory() as dir:
        var report = run_fuzz[two_bugs, size=32](quiet(crash_dir=dir))
        assert_true("[target, size=32](" in String(report.crashes[0]))
        with open(dir + "/crash_0001.bin", "w") as f:
            f.write("x" * 40)
        with assert_raises(contains="size=40 or more"):
            replay[two_bugs, size=32](dir + "/crash_0001.bin")
        replay[two_bugs, size=40](dir + "/crash_0001.bin")


def test_results_survive_a_failure_to_save_them() raises:
    with TemporaryDirectory() as dir:
        var config = quiet()
        config.report_file = dir + "/missing/report.txt"
        assert_equal(len(run_fuzz[two_bugs](config).crashes), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
