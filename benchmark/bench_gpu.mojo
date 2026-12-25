"""Throughput of ``mozz.gpu`` next to one CPU core running the same test.

Both sides generate the same values with the same code. Each row is the best
of several repeats, and passing properties are used so that every trial runs.

Run:
    pixi run -e gpu bench-gpu
"""

from max.gpu.host import DeviceContext
from std.benchmark import keep
from std.time import perf_counter_ns

from mozz import FuzzConfig
from mozz.gpu import draw_value, forall, run_fuzz
from mozz.gpu.draws import Draws

comptime REPEATS = 5


struct Particle(ImplicitlyCopyable, RegisterPassable):
    var position: SIMD[DType.float32, 4]
    var mass: Float32
    var kind: UInt8


def number(v: UInt32) -> Bool:
    # Not provably true, or the compiler would skip the whole trial.
    return (v ^ (v >> 15)) * 0x2C1B3C6D != 0x12345678


def particle(p: Particle) -> Bool:
    var sum = p.position.reduce_add() + p.mass + Float32(p.kind)
    return sum != 12345.678


def parse(data: Span[UInt8, ImmAnyOrigin]) -> Int:
    if len(data) < 4 or data[0] != 0x7F:
        return 0
    var total = 0
    for i in range(1, len(data)):
        total += Int(data[i])
    return 1 + total % 64


def _report(name: String, best_ns: Int, ops: Int):
    var ns = Float64(best_ns) / Float64(ops)
    print(name, "|", round(1.0 / ns, 3), "G op/s")


def main() raises:
    var ctx = DeviceContext()
    print("device:", ctx.api())
    comptime TRIALS = 1 << 28

    var best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        forall[number](ctx, trials=TRIALS, seed=1)
        best = min(best, Int(perf_counter_ns() - start))
    _report("gpu forall, UInt32", best, TRIALS)

    best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        for i in range(1 << 22):
            var draws = Draws(1, UInt64(i))
            keep(number(draw_value[UInt32](draws)))
        best = min(best, Int(perf_counter_ns() - start))
    _report("one core, UInt32", best, 1 << 22)

    best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        forall[particle](ctx, trials=TRIALS, seed=1)
        best = min(best, Int(perf_counter_ns() - start))
    _report("gpu forall, struct of 6 numbers", best, TRIALS)

    best = Int.max
    for _ in range(REPEATS):
        var start = perf_counter_ns()
        for i in range(1 << 21):
            var draws = Draws(1, UInt64(i))
            keep(particle(draw_value[Particle](draws)))
        best = min(best, Int(perf_counter_ns() - start))
    _report("one core, struct of 6 numbers", best, 1 << 21)

    comptime RUNS = 1 << 26
    best = Int.max
    for _ in range(REPEATS):
        var config = FuzzConfig(
            max_runs=RUNS, seed=1, crash_dir="", verbose=False
        )
        var start = perf_counter_ns()
        _ = run_fuzz[parse](config, ctx=ctx)
        best = min(best, Int(perf_counter_ns() - start))
    _report("gpu fuzz, 64-byte inputs", best, RUNS)
