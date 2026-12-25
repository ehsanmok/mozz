"""End-to-end engine throughput, written against the API 0.2.3 also has.

Because nothing here is new in 0.3, the same file measures both versions:
build it with ``-I`` pointing at either tree. Each row is the best of
several repeats, so background load does not decide the result.

Run:
    pixi run bench-engine
"""

from std.benchmark import keep
from std.time import perf_counter_ns

from mozz import FuzzConfig, forall, forall_bytes, fuzz
from mozz.arbitrary import FuzzableInt
from mozz.corpus import Corpus
from mozz.mutator import default_mutator
from mozz.rng import Xoshiro256

comptime REPEATS = 5


def _use(data: List[UInt8]):
    """Make the contents observable, or the compiler skips producing them."""
    keep(data.unsafe_ptr())
    keep(len(data))


def _target(data: List[UInt8]) raises:
    _use(data)


def _bytes_ok(data: List[UInt8]) raises -> Bool:
    _use(data)
    return True


def _int_ok(v: Int) raises -> Bool:
    keep(v)
    return True


def _gen_int(mut rng: Xoshiro256) -> Int:
    return FuzzableInt.generate(rng)


def _min_int(v: Int) -> List[Int]:
    return FuzzableInt.minimize(v)


def _seeds(count: Int, size: Int) -> List[List[UInt8]]:
    var rng = Xoshiro256(seed=11)
    var out = List[List[UInt8]](capacity=count)
    for _ in range(count):
        var one = List[UInt8](length=size, fill=UInt8(0))
        rng.fill(one)
        out.append(one^)
    return out^


def _report(name: String, best_ns: Int, ops: Int):
    var ns = Float64(best_ns) / Float64(ops)
    print(name, "|", round(ns, 1), "ns/op |", round(1000.0 / ns, 3), "M op/s")


def _fuzz_row(name: String, seeds: List[List[UInt8]], runs: Int) raises:
    var best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        fuzz(_target, FuzzConfig(max_runs=runs, seed=42, verbose=False), seeds)
        best = min(best, Int(perf_counter_ns() - start))
    _report(name, best, runs)


def main() raises:
    _fuzz_row("fuzz, default corpus", List[List[UInt8]](), 50_000)
    _fuzz_row("fuzz, 1000 seeds x 256 B", _seeds(1000, 256), 50_000)
    _fuzz_row("fuzz, 1000 seeds x 4 KB", _seeds(1000, 4096), 10_000)

    var best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        forall_bytes(_bytes_ok, max_len=1024, trials=20_000, seed=7)
        best = min(best, Int(perf_counter_ns() - start))
    _report("forall_bytes, up to 1 KB", best, 20_000)

    best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        forall[Int](_int_ok, _gen_int, _min_int, trials=500_000, seed=7)
        best = min(best, Int(perf_counter_ns() - start))
    _report("forall[Int], 3 functions", best, 500_000)

    var seeds = _seeds(5000, 64)
    best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        var corpus = Corpus(seeds)
        keep(corpus.size())
        best = min(best, Int(perf_counter_ns() - start))
    _report("corpus insert, 5000 seeds", best, 5000)
