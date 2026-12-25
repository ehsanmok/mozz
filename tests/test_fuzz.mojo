"""Tests for crash isolation, grouping, minimization, workers and replay."""

from std.ffi import c_int, external_call
from std.os import abort, listdir, mkdir
from std.os.path import exists
from std.sys import CompilationTarget
from std.tempfile import TemporaryDirectory
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)
from std.time import sleep

from mozz import (
    FuzzConfig,
    FuzzReport,
    MutatorChain,
    MutatorId,
    fuzz,
    replay,
    run_fuzz,
)
from mozz.corpus import _read_file
from mozz.isolate import OutcomeKind, SharedMemory


def quiet(
    max_runs: Int = 5_000,
    seed: UInt64 = 7,
    isolate: Bool = True,
    crash_dir: String = "",
    timeout_ms: Int = 0,
    workers: Int = 1,
    minimize: Bool = True,
    max_aborts: Int = 100,
) -> FuzzConfig:
    return FuzzConfig(
        max_runs=max_runs,
        seed=seed,
        isolate=isolate,
        crash_dir=crash_dir,
        timeout_ms=timeout_ms,
        workers=workers,
        minimize=minimize,
        max_aborts=max_aborts,
        verbose=False,
    )


def aborts_on_ff(data: List[UInt8]) raises:
    if 0xFF in data:
        abort("saw 0xFF")


def out_of_bounds(data: List[UInt8]) raises:
    if len(data) >= 2 and data[0] == 0x80:
        var table: List[Int] = [1, 2, 3]
        _ = table[Int(data[1]) + 3]


def panics_on_ff(data: List[UInt8]) raises:
    if 0xFF in data:
        raise Error("panic: bad byte at ", len(data))
    if len(data) == 0:
        raise Error("empty")


def hangs_on_7f(data: List[UInt8]) raises:
    if 0x7F in data:
        while True:
            sleep(0.01)


def _assert_same(a: FuzzReport, b: FuzzReport) raises:
    assert_equal(a.runs, b.runs)
    assert_equal(a.ok, b.ok)
    assert_equal(a.rejections, b.rejections)
    assert_equal(a.crash_hits, b.crash_hits)
    assert_equal(a.corpus_size, b.corpus_size)
    assert_equal(len(a.crashes), len(b.crashes))
    for i in range(len(a.crashes)):
        assert_equal(a.crashes[i].message, b.crashes[i].message)
        assert_equal(a.crashes[i].input, b.crashes[i].input)
        assert_equal(a.crashes[i].original, b.crashes[i].original)
        assert_equal(a.crashes[i].hits, b.crashes[i].hits)


def test_abort_is_saved_and_minimized() raises:
    with TemporaryDirectory() as dir:
        var report = run_fuzz(
            aborts_on_ff, quiet(2_000, crash_dir=dir, max_aborts=1000)
        )
        assert_equal(report.runs, 2_000)
        assert_equal(len(report.crashes), 1)
        ref crash = report.crashes[0]
        assert_true(crash.kind == OutcomeKind.ABORTED)
        assert_true("saw 0xFF" in crash.message, crash.message)
        assert_equal(crash.input, [UInt8(0xFF)])
        assert_true(crash.hits > 1)
        assert_equal(_read_file(crash.path), [UInt8(0xFF)])
        assert_equal(report.ok + report.crash_hits, 2_000)


def test_out_of_bounds_is_caught() raises:
    var seeds: List[List[UInt8]] = [[0x80, 0]]
    var report = run_fuzz(out_of_bounds, quiet(500), seeds)
    assert_true(len(report.crashes) >= 1)
    assert_equal(len(report.crashes[0].input), 2)
    assert_equal(report.crashes[0].input[0], 0x80)


def test_hang_is_killed_and_saved() raises:
    with TemporaryDirectory() as dir:
        var report = run_fuzz(
            hangs_on_7f,
            quiet(300, crash_dir=dir, timeout_ms=30, max_aborts=2),
        )
        assert_equal(len(report.crashes), 1)
        assert_true(report.crashes[0].kind == OutcomeKind.TIMED_OUT)
        assert_true("hang_0001.bin" in report.crashes[0].path)
        assert_equal(report.crashes[0].input, [UInt8(0x7F)])


def test_max_aborts_stops_the_run() raises:
    var report = run_fuzz(aborts_on_ff, quiet(1_000_000, max_aborts=3))
    assert_true(report.stopped_early)
    assert_equal(report.crash_hits, 3)
    assert_true(report.runs < 1_000_000)


def test_numbers_do_not_split_crashes() raises:
    var report = run_fuzz(panics_on_ff, quiet())
    assert_equal(len(report.crashes), 1)
    assert_equal(report.crashes[0].input, [UInt8(0xFF)])


def two_bad_reads(data: List[UInt8]) raises:
    if len(data) == 0:
        raise Error("empty")
    var table: List[Int] = [1, 2, 3]
    if data[0] >= 0x80:
        _ = table[Int(data[0])]
    if data[0] == 0x01:
        _ = table[-Int(data[0]) if len(data) == 1 else 5]


def test_each_source_line_is_its_own_crash() raises:
    # The second one also shows that a sign does not split a crash.
    var report = run_fuzz(two_bad_reads, quiet(20_000, max_aborts=2_000))
    assert_equal(len(report.crashes), 2)


def test_message_matches_the_minimized_input() raises:
    # `panics_on_ff` puts the length in its message.
    for isolate in [True, False]:
        var report = run_fuzz(panics_on_ff, quiet(isolate=isolate))
        assert_equal(report.crashes[0].message, "panic: bad byte at 1")


def test_isolation_does_not_change_results() raises:
    for seed in range(1, 6):
        _assert_same(
            run_fuzz(panics_on_ff, quiet(seed=UInt64(seed))),
            run_fuzz(panics_on_ff, quiet(seed=UInt64(seed), isolate=False)),
        )


def test_same_seed_same_result_after_aborts() raises:
    var config = quiet(3_000, max_aborts=1000)
    _assert_same(run_fuzz(aborts_on_ff, config), run_fuzz(aborts_on_ff, config))


def test_workers() raises:
    var report = run_fuzz(panics_on_ff, quiet(10_001, workers=3))
    assert_equal(report.runs, 10_001)
    assert_equal(report.ok + report.rejections + report.crash_hits, report.runs)
    assert_equal(len(report.crashes), 1)
    _assert_same(report, run_fuzz(panics_on_ff, quiet(10_001, workers=3)))


def test_workers_leave_one_file_per_crash() raises:
    with TemporaryDirectory() as dir:
        _ = run_fuzz(panics_on_ff, quiet(crash_dir=dir, workers=4))
        assert_equal(len(listdir(dir)), 1)
        # A second run finds the same crash and must not pile up copies.
        _ = run_fuzz(panics_on_ff, quiet(crash_dir=dir, seed=99))
        assert_equal(len(listdir(dir)), 1)


def test_minimize_can_be_turned_off() raises:
    var report = run_fuzz(panics_on_ff, quiet(minimize=False))
    assert_equal(report.crashes[0].input, report.crashes[0].original)


def test_replay() raises:
    with TemporaryDirectory() as dir:
        var report = run_fuzz(aborts_on_ff, quiet(crash_dir=dir, max_aborts=1))
        with assert_raises(contains="saw 0xFF"):
            replay(aborts_on_ff, report.crashes[0].path)
        with assert_raises(contains="crash_0001.bin"):
            replay(aborts_on_ff, dir)

        # Once fixed, the saved input passes.
        def fixed(data: List[UInt8]) raises:
            if 0xFF in data:
                raise Error("invalid byte")

        replay(fixed, dir)
        with assert_raises(contains="no such file"):
            replay(fixed, dir + "/missing.bin")


def test_dictionary_reaches_a_keyword() raises:
    def needs_keyword(data: List[UInt8]) raises:
        if "SELECT" in String(from_utf8_lossy=data):
            raise Error("panic: keyword")

    var config = FuzzConfig(
        max_runs=20_000,
        seed=3,
        crash_dir="",
        verbose=False,
        dictionary=["SELECT"],
    )
    var report = run_fuzz(needs_keyword, config)
    assert_equal(len(report.crashes), 1)
    assert_equal(String(from_utf8=report.crashes[0].input), "SELECT")


def test_custom_mutator_is_used() raises:
    # A chain that only flips bits never changes the length.
    var chain = MutatorChain([MutatorId.BIT_FLIP], [1])

    def fixed_length(data: List[UInt8]) raises:
        if len(data) != 8:
            raise Error("panic: length changed")

    var config = FuzzConfig(
        max_runs=2_000, seed=5, crash_dir="", verbose=False, mutator=chain^
    )
    var report = run_fuzz(fixed_length, config, [List[UInt8](length=8, fill=0)])
    assert_true(report.ok > 0)


def test_closure_target() raises:
    var forbidden = UInt8(0x41)

    def target(data: List[UInt8]) raises {var forbidden}:
        if forbidden in data:
            raise Error("assertion failed: forbidden byte")

    with assert_raises(contains="assertion failed"):
        fuzz(target, quiet())


def test_stateful_target_is_reported_as_unreproducible() raises:
    var calls = List[Int]()

    def target(data: List[UInt8]) raises {mut calls}:
        calls.append(1)
        if len(calls) == 500:
            abort("leaked state")

    var report = run_fuzz(target, quiet(600))
    assert_equal(len(report.crashes), 1)
    assert_false(report.crashes[0].reproducible)


def test_fresh_seed_is_reported() raises:
    def target(data: List[UInt8]) raises:
        pass

    var first = run_fuzz(target, quiet(10, seed=0))
    assert_true(first.seed != 0)
    var again = run_fuzz(target, quiet(10, seed=first.seed))
    assert_equal(first.seed, again.seed)
    assert_equal(first.corpus_size, again.corpus_size)


def test_bad_config() raises:
    def target(data: List[UInt8]) raises:
        pass

    with assert_raises(contains="isolate"):
        _ = run_fuzz(target, quiet(isolate=False, workers=2))
    with assert_raises(contains="isolate"):
        _ = run_fuzz(target, quiet(isolate=False, timeout_ms=5))
    with assert_raises(contains="workers"):
        _ = run_fuzz(target, quiet(workers=0))


def test_large_inputs_fill_the_journal() raises:
    """Many new large seeds force the child to stop and be drained."""

    def target(data: List[UInt8]) raises:
        # Each first byte and length class is a new message.
        raise Error(
            "kind ",
            chr(65 + Int(data[0]) % 26) if data else "none",
            chr(65 + Int(data[1]) % 26) if len(data) > 1 else "none",
        )

    var seeds: List[List[UInt8]] = [List[UInt8](length=60_000, fill=1)]
    var config = quiet(4_000, seed=11)
    var a = run_fuzz(target, config, seeds)
    config.isolate = False
    _assert_same(a, run_fuzz(target, config, seeds))


def test_inputs_as_slow_as_the_timeout() raises:
    """Whichever way each one falls, the run goes on and counts them all."""

    def target(data: List[UInt8]) raises:
        sleep(0.004)

    var report = run_fuzz(target, quiet(150, timeout_ms=4, max_aborts=1_000))
    assert_equal(report.runs, 150)
    assert_equal(report.ok + report.crash_hits, 150)
    for crash in report.crashes:
        assert_true(crash.kind == OutcomeKind.TIMED_OUT)


def test_hang_replay_line_has_the_timeout() raises:
    with TemporaryDirectory() as dir:
        var report = run_fuzz(
            hangs_on_7f,
            quiet(300, crash_dir=dir, timeout_ms=30, max_aborts=1),
        )
        assert_true('.bin", timeout_ms=30)' in String(report.crashes[0]))


def test_results_survive_a_failure_to_save_them() raises:
    with TemporaryDirectory() as dir:
        with open(dir + "/file", "w") as f:
            f.write("not a directory")
        var config = quiet()
        config.report_file = dir + "/missing/report.txt"
        config.corpus_dir = dir + "/file"
        assert_equal(len(run_fuzz(panics_on_ff, config).crashes), 1)


def test_unreadable_seed_is_skipped() raises:
    with TemporaryDirectory() as dir:
        mkdir(dir + "/a.bin")  # listed first, and not readable as a file
        with open(dir + "/b.bin", "w") as f:
            f.write("a saved seed")

        def target(data: List[UInt8]) raises:
            if "saved" in String(from_utf8_lossy=data):
                raise Error("panic: found it")

        var config = quiet(2_000)
        config.corpus_dir = dir
        assert_equal(len(run_fuzz(target, config).crashes), 1)


def test_stateful_error_is_reported_as_unreproducible() raises:
    var calls = List[Int]()

    def target(data: List[UInt8]) raises {mut calls}:
        calls.append(1)
        if len(calls) == 500:
            raise Error("panic: leaked state")

    var report = run_fuzz(target, quiet(600))
    assert_equal(len(report.crashes), 1)
    assert_false(report.crashes[0].reproducible)
    assert_equal(report.crashes[0].input, report.crashes[0].original)


def test_minimized_input_fails_on_its_own() raises:
    """The search runs in one process, where a stateful target gets looser."""
    var failed = List[Int]()

    def target(data: List[UInt8]) raises {mut failed}:
        if 0xFF in data or len(failed) > 0:
            failed.append(1)
            raise Error("panic: poisoned")

    var report = run_fuzz(target, quiet(3_000))
    assert_equal(len(report.crashes), 1)
    assert_true(0xFF in report.crashes[0].input)


def test_no_worker_outlives_an_error() raises:
    comptime SIGCHLD = 20 if CompilationTarget.is_macos() else 17
    var slow = SharedMemory(64)

    def target(data: List[UInt8]) raises {imm slow}:
        var pid = UInt64(external_call["getpid", c_int]())
        if slow.load(0) == 0:
            slow.store(0, pid)
        if slow.load(0) == pid:
            sleep(0.01)

    # Ignoring SIGCHLD makes the first worker to end impossible to collect.
    _ = external_call["signal", Int](c_int(SIGCHLD), 1)
    var message = String()
    try:
        _ = run_fuzz(target, quiet(2_000, workers=2))
    except e:
        message = String(e)
    _ = external_call["signal", Int](c_int(SIGCHLD), 0)
    assert_true("lost track" in message, message)
    var pid = c_int(slow.load(0))
    assert_equal(external_call["kill", c_int](pid, c_int(0)), -1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
