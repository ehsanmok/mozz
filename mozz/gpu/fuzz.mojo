"""Fuzzing on a GPU, for parsers and decoders that run on a GPU.

Each thread takes an input from a corpus in device memory, mutates it and runs
the target. The target's result is the feedback: a negative number is a crash,
and any other number says how far the input got. An input that produces a new
number joins the corpus, so the search builds on it.
"""

from max.gpu import global_idx
from max.gpu.host import DeviceBuffer, DeviceContext
from std.atomic import Atomic
from std.os.path import exists, isdir
from std.time import perf_counter_ns

from ..corpus import Corpus, _list_bin_files, _read_file
from ..isolate import OutcomeKind
from ..minimize import ddmin
from ..rng import resolve_seed
from ..runner import (
    Crash,
    FuzzConfig,
    FuzzReport,
    _Progress,
    _load_seeds,
    _save_crash,
    _save_results,
    _update_saved,
    _warn,
)
from ..show import counted
from .draws import Draws


comptime DeviceTarget = def(Span[UInt8, ImmAnyOrigin]) thin -> Int
"""A function to fuzz on a device. Returns a negative number for a failure,
and otherwise a number that says which path the input took."""

comptime CODES = 4_096
"""Results are told apart modulo this."""

comptime _BLOCK = 256
comptime _BATCH = 1 << 20
comptime _MAX_SEEDS = 4_096


def fuzz[
    target: DeviceTarget, *, size: Int = 64
](
    config: FuzzConfig = FuzzConfig(max_runs=1 << 26),
    seeds: List[List[UInt8]] = List[List[UInt8]](),
    ctx: Optional[DeviceContext[]] = None,
) raises:
    """Fuzz a function on a GPU and raise if it fails.

    ```mojo
    from mozz.gpu import fuzz

    def parse(data: Span[UInt8, ImmAnyOrigin]) -> Int:
        if len(data) < 2 or data[0] != 0x7F:
            return 0          # rejected at the magic byte
        if data[1] > 4:
            return 1          # got as far as the version
        return 2 + Int(data[1])

    def main() raises:
        fuzz[parse]()
    ```

    Parameters:
        target: The function. It runs on the device, so it cannot raise or
            allocate. Return a different number for each stage or branch
            reached: that is the only guidance the search has.
        size:   Longest input, in bytes. It is a parameter because every
            thread holds one in private memory.

    Args:
        config: `max_runs`, `seed`, `corpus_dir`, `crash_dir`,
            `verbose`, `report_file` and `minimize` apply; the rest
            concern processes.
        seeds:  Extra starting inputs, cut to `size`.
        ctx:    Device to use; the default accelerator if omitted.

    Raises:
        Error: If the target returned a negative number, or there is no device.
    """
    var report = run_fuzz[target, size=size](config, seeds, ctx)
    if len(report.crashes) == 0:
        return
    raise Error(
        "mozz: ",
        counted(len(report.crashes), "distinct failure"),
        " found on the device in ",
        counted(report.runs, "run"),
        " with seed ",
        report.seed,
        "\n[mozz] ",
        report.crashes[0],
    )


def run_fuzz[
    target: DeviceTarget, *, size: Int = 64
](
    config: FuzzConfig = FuzzConfig(max_runs=1 << 26),
    seeds: List[List[UInt8]] = List[List[UInt8]](),
    ctx: Optional[DeviceContext[]] = None,
) raises -> FuzzReport:
    """Fuzz a function on a GPU and return what happened.

    Parameters:
        target: The function; see `fuzz`.
        size:   Longest input, in bytes.

    Args:
        config: Run configuration; see `fuzz`.
        seeds:  Extra starting inputs, cut to `size`.
        ctx:    Device to use; the default accelerator if omitted.

    Returns:
        Counts and every distinct failure. `runs` is rounded up to whole
        dispatches.

    Raises:
        Error: If there is no device.
    """
    var device = ctx.value() if ctx else DeviceContext()
    var known = Corpus.default()
    for seed in seeds:
        _ = known.insert(Span(seed))
    _load_seeds(config, known)

    var report = FuzzReport(resolve_seed(config.seed))
    var pool = _Pool[size](device)
    for i in range(known.size()):
        pool.add(known.view(i))
    var paths = device.enqueue_create_buffer[DType.uint32](CODES)
    var failures = device.enqueue_create_buffer[DType.uint32](CODES)
    var hits = device.enqueue_create_buffer[DType.uint32](CODES)
    var seen_paths = List[Bool](length=CODES, fill=False)
    # Where each failure code is in `report.crashes`.
    var crash_of = List[Int](length=CODES, fill=-1)

    var start = perf_counter_ns()
    var progress = _Progress(config.verbose, config.max_runs, Int(start))
    while report.runs < config.max_runs:
        var groups = (
            min(config.max_runs - report.runs, _BATCH) + _BLOCK - 1
        ) // _BLOCK
        paths.enqueue_fill(UInt32.max)
        failures.enqueue_fill(UInt32.max)
        hits.enqueue_fill(0)
        pool.upload()
        device.enqueue_function[_fuzz_kernel[target, size]](
            pool.bytes.unsafe_ptr(),
            pool.lengths.unsafe_ptr(),
            UInt32(pool.count),
            paths.unsafe_ptr(),
            failures.unsafe_ptr(),
            hits.unsafe_ptr(),
            report.seed,
            UInt64(report.runs),
            grid_dim=groups,
            block_dim=_BLOCK,
        )
        # Rebuild new finds from their thread numbers before the pool changes.
        var finds = List[List[UInt8]]()
        with failures.map_to_host() as host:
            for code in range(CODES):
                if host[code] == UInt32.max or crash_of[code] >= 0:
                    continue
                var input = pool.rebuild(
                    report.seed, UInt64(report.runs) + UInt64(host[code])
                )
                var crash = Crash(
                    OutcomeKind.DEVICE,
                    String("the target returned ", -1 - code),
                    input^,
                )
                crash._options = String(", size=", size)
                if config.crash_dir:
                    crash.path = _save_crash(crash, config)
                crash.hits = 0  # counted below
                crash_of[code] = len(report.crashes)
                report.crashes.append(crash^)
        with paths.map_to_host() as host:
            for code in range(CODES):
                if host[code] == UInt32.max or seen_paths[code]:
                    continue
                seen_paths[code] = True
                finds.append(
                    pool.rebuild(
                        report.seed, UInt64(report.runs) + UInt64(host[code])
                    )
                )
        with hits.map_to_host() as host:
            for code in range(CODES):
                var count = Int(host[code])
                if count > 0:
                    report.crash_hits += count
                    report.crashes[crash_of[code]].hits += count
        for find in finds:
            _ = known.insert(Span(find))
            pool.add(Span(find))
        report.runs += groups * _BLOCK
        if progress.due():
            progress.show(report.runs, report.crash_hits, pool.count, 0)
    report.seconds = Float64(perf_counter_ns() - start) / 1e9
    report.ok = report.runs - report.crash_hits
    report.corpus_size = known.size()

    var probe = _Runner(device, size)
    for ref crash in report.crashes:
        try:
            if config.minimize:
                var wanted = probe.run[target](crash.input)

                def fails(
                    data: List[UInt8],
                ) raises {mut probe, var wanted} -> Bool:
                    return probe.run[target](data) == wanted

                if wanted < 0:
                    crash.input = ddmin(crash.input, fails, max_checks=2_000)
                else:
                    crash.reproducible = False
            if crash.path:
                _update_saved(crash, config.crash_dir)
        except e:
            _warn(config, "minimize a crash", e)
    _save_results(config, report, known)
    return report^


def replay[
    target: DeviceTarget, *, size: Int = 64
](path: String, ctx: Optional[DeviceContext[]] = None) raises:
    """Run saved inputs on the device and raise if any still fails.

    Parameters:
        target: The function the inputs were found with.
        size:   Longest input, in bytes.

    Args:
        path: A `.bin` file, or a directory of them.
        ctx:  Device to use; the default accelerator if omitted.

    Raises:
        Error: Listing every input that still fails, or if a file is longer
            than `size`.
    """
    var files: List[String]
    if isdir(path):
        files = _list_bin_files(path)
    elif exists(path):
        files = [path]
    else:
        raise Error("mozz: no such file or directory: ", path)
    var runner = _Runner(ctx.value() if ctx else DeviceContext(), size)
    var failures = String()
    for file in files:
        var input = _read_file(file)
        if len(input) > size:
            raise Error(
                "mozz: ",
                file,
                " has ",
                len(input),
                " bytes; replay it with size=",
                len(input),
                " or more",
            )
        var code = runner.run[target](input)
        if code < 0:
            failures += String("\n  ", file, ": the target returned ", code)
    if failures:
        raise Error("mozz: saved inputs still fail:", failures)


# ── On the device ─────────────────────────────────────────────────────────────


def _fuzz_kernel[
    target: DeviceTarget, size: Int
](
    bytes: Pointer[UInt8, MutAnyOrigin],
    lengths: Pointer[UInt32, MutAnyOrigin],
    count: UInt32,
    paths: Pointer[UInt32, MutAnyOrigin],
    failures: Pointer[UInt32, MutAnyOrigin],
    hits: Pointer[UInt32, MutAnyOrigin],
    seed: UInt64,
    start: UInt64,
):
    var thread = UInt32(global_idx.x)
    var draws = Draws(seed, start + UInt64(thread))
    var input = Array[UInt8, size](fill=0)
    var length = _mutate[size](bytes, lengths, count, draws, input)
    var code = target(
        Span[UInt8, ImmAnyOrigin](
            unsafe_ptr=input.unsafe_ptr()
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmAnyOrigin](),
            length=length,
        )
    )
    var table = paths
    if code < 0:
        table = failures
        code = -1 - code
        _ = Atomic[UInt32].fetch_add(hits.unsafe_offset(code % CODES), 1)
    var slot = table.unsafe_offset(code % CODES)
    # Most results are old news, and a plain read is far cheaper.
    if thread < slot[]:
        Atomic[UInt32].min(slot, thread)


def _mutate[
    size: Int
](
    bytes: Pointer[UInt8, MutAnyOrigin],
    lengths: Pointer[UInt32, MutAnyOrigin],
    count: UInt32,
    mut draws: Draws,
    mut out: Array[UInt8, size],
) -> Int:
    """Copy a seed into `out` and change it one to eight times.

    Runs on the device, and on the host to rebuild an input, so it must not
    depend on anything but its arguments.
    """
    # Every other input starts from the newest quarter of the pool.
    var pick = UInt64(count - 1)
    if draws.next(1) == 0:
        pick -= draws.next(pick / 4)
    else:
        pick = draws.next(pick)
    var base = Int(pick) * size
    var length = Int(lengths.unsafe_offset(Int(pick))[])
    for i in range(length):
        out[i] = bytes.unsafe_offset(base + i)[]

    var changes = 1 << Int(draws.next(3))
    for _ in range(changes):
        var kind = draws.next(7)
        if length == 0 or (kind == 0 and length < size):
            # Insert a byte.
            var at = Int(draws.next(UInt64(length)))
            for i in range(length, at, -1):
                out[i] = out[i - 1]
            out[at] = _interesting(draws)
            length += 1
            continue
        var at = Int(draws.next(UInt64(length - 1)))
        if kind == 1:
            # Remove a run of bytes.
            var run = min(1 + Int(draws.next(7)), length - at)
            for i in range(at, length - run):
                out[i] = out[i + run]
            length -= run
        elif kind == 2:
            # Copy a run over another place.
            var source = Int(draws.next(UInt64(length - 1)))
            var run = 1 + Int(draws.next(15))
            run = min(run, min(length - at, length - source))
            for i in range(run):
                out[at + i] = out[source + i]
        elif kind == 3:
            # Continue with another seed.
            var other = Int(draws.next(UInt64(count - 1)))
            var end = Int(lengths.unsafe_offset(other)[])
            for i in range(at, end):
                out[i] = bytes.unsafe_offset(other * size + i)[]
            length = max(at, end)
        elif kind == 4:
            out[at] ^= UInt8(1) << UInt8(draws.next(7))
        elif kind == 5:
            out[at] += UInt8(draws.next(31)) - 16
        else:
            out[at] = _interesting(draws)
    return length


def _interesting(mut draws: Draws) -> UInt8:
    """Draw a byte; half of them are limits or common separators."""
    var bits = draws.bits()
    if bits & 1 == 0:
        return UInt8(bits >> 8 & 0xFF)
    # Eight bytes packed into one word, because devices lack global tables.
    comptime LIMITS: UInt64 = 0x0001_7F80_FF20_0A22
    return UInt8((LIMITS >> ((bits >> 1 & 7) * 8)) & 0xFF)


def _run_kernel[
    target: DeviceTarget
](
    bytes: Pointer[UInt8, MutAnyOrigin],
    length: UInt32,
    result: Pointer[Int32, MutAnyOrigin],
):
    if global_idx.x == 0:
        result[] = Int32(
            target(
                Span[UInt8, ImmAnyOrigin](
                    unsafe_ptr=bytes.unsafe_mut_cast[
                        False
                    ]().unsafe_origin_cast[ImmAnyOrigin](),
                    length=Int(length),
                )
            )
        )


# ── On the host ───────────────────────────────────────────────────────────────


struct _Pool[size: Int](Movable):
    """The corpus, in host memory and on the device."""

    var bytes: DeviceBuffer[DType.uint8]
    var lengths: DeviceBuffer[DType.uint32]
    var host_bytes: List[UInt8]
    var host_lengths: List[UInt32]
    var count: Int
    var next: Int
    var changed: Bool

    def __init__(out self, ctx: DeviceContext[]) raises:
        self.bytes = ctx.enqueue_create_buffer[DType.uint8](
            _MAX_SEEDS * Self.size
        )
        self.lengths = ctx.enqueue_create_buffer[DType.uint32](_MAX_SEEDS)
        self.host_bytes = List[UInt8](length=_MAX_SEEDS * Self.size, fill=0)
        self.host_lengths = List[UInt32](length=_MAX_SEEDS, fill=0)
        self.count = 0
        self.next = 0
        self.changed = False

    def add(mut self, input: ImmSpan[UInt8, _]):
        """Add a seed, replacing the oldest once the pool is full."""
        var length = min(len(input), Self.size)
        for i in range(length):
            self.host_bytes[self.next * Self.size + i] = input[i]
        self.host_lengths[self.next] = UInt32(length)
        self.next = (self.next + 1) % _MAX_SEEDS
        self.count = min(self.count + 1, _MAX_SEEDS)
        self.changed = True

    def upload(mut self) raises:
        """Bring the device's copy up to date."""
        if not self.changed:
            return
        self.changed = False
        with self.bytes.map_to_host() as host:
            for i in range(self.count * Self.size):
                host[i] = self.host_bytes[i]
        with self.lengths.map_to_host() as host:
            for i in range(self.count):
                host[i] = self.host_lengths[i]

    def rebuild(mut self, seed: UInt64, trial: UInt64) -> List[UInt8]:
        """Repeat the mutation of one thread."""
        var draws = Draws(seed, trial)
        var out = Array[UInt8, Self.size](fill=0)
        var length = _mutate[Self.size](
            self.host_bytes.unsafe_ptr().unsafe_origin_cast[MutAnyOrigin](),
            self.host_lengths.unsafe_ptr().unsafe_origin_cast[MutAnyOrigin](),
            UInt32(self.count),
            draws,
            out,
        )
        return List[UInt8](Span(out)[:length])


struct _Runner(Movable):
    """Runs a target on the device for one input."""

    var ctx: DeviceContext[]
    var bytes: DeviceBuffer[DType.uint8]
    var result: DeviceBuffer[DType.int32]
    var size: Int

    def __init__(out self, ctx: DeviceContext[], size: Int) raises:
        self.ctx = ctx
        self.size = size
        self.bytes = ctx.enqueue_create_buffer[DType.uint8](size)
        self.result = ctx.enqueue_create_buffer[DType.int32](1)

    def run[target: DeviceTarget](mut self, input: List[UInt8]) raises -> Int:
        """Return what the target returns for `input`."""
        var length = len(input)
        if length > self.size:
            raise Error("mozz: input is longer than size=", self.size)
        with self.bytes.map_to_host() as host:
            for i in range(length):
                host[i] = input[i]
        self.ctx.enqueue_function[_run_kernel[target]](
            self.bytes.unsafe_ptr(),
            UInt32(length),
            self.result.unsafe_ptr(),
            grid_dim=1,
            block_dim=1,
        )
        with self.result.map_to_host() as host:
            return Int(host[0])
