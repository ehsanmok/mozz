"""Tests for crash isolation, grouping, minimization, workers and replay."""

from std.os import abort, listdir
from std.os.path import exists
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
from mozz.isolate import OutcomeKind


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
