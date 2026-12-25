"""The fuzzing loop, its configuration, and crash handling.

`fuzz()` mutates inputs, runs a target on them, and saves whatever breaks
it. An error the target raises is a normal rejection unless its text looks
like a failed assertion. An abort, a segfault or a hang is always a crash.

By default the target runs in a forked child. The child runs the whole
campaign and keeps its progress in shared memory, so isolation costs one
`fork()` per run plus one per process-ending crash, not one per input.

```mojo
from mozz import FuzzConfig, fuzz

def target(data: List[UInt8]) raises:
    if len(data) > 3 and data[0] == 0x7F:
        raise Error("bad magic")

def main() raises:
    fuzz(target, FuzzConfig(max_runs=100_000, seed=42))
```
"""

from std.bit import count_leading_zeros
from std.collections import Set
from std.memory import unsafe_memcpy
from std.os import remove
from std.os.path import exists, isdir
from std.time import perf_counter_ns, sleep

from .corpus import (
    Corpus,
    _hash_bytes,
    _list_bin_files,
    _mkdir,
    _read_file,
    _write_file,
    _zero_pad,
)
from .isolate import (
    Outcome,
    OutcomeKind,
    SharedMemory,
    _ends_with_mojo,
    _exit_child,
    _fork,
    _kill_child,
    _pause_child,
    _poll_child,
    _resume_child,
    _silence_output,
    run_isolated,
)
from .minimize import ddmin
from .mutator import MutatorChain, default_mutator
from .rng import _GAMMA, _mix64, Xoshiro256, resolve_seed
from .show import counted


comptime FuzzTarget = def(List[UInt8]) raises thin -> None
"""A plain function that can be fuzzed. `fuzz()` also accepts closures."""


# ── Configuration ─────────────────────────────────────────────────────────────


struct FuzzConfig(Copyable):
    """Configuration for a fuzzing run."""

    var max_runs: Int
    """Number of inputs to try."""
    var max_input_len: Int
    """Longest input to generate, in bytes."""
    var seed: UInt64
    """PRNG seed; 0 picks a fresh one, which the report prints."""
    var corpus_dir: String
    """Load seeds from here and save new ones back; empty keeps the corpus in
    memory."""
    var crash_dir: String
    """Where crashing inputs are saved; empty saves nothing."""
    var verbose: Bool
    """Print progress and the final report."""
    var report_file: String
    """Also write the final report to this file."""
    var timeout_ms: Int
    """Treat an input that runs longer than this as a hang; 0 never does.
    Needs `isolate`."""
    var isolate: Bool
    """Run the target in a forked child, so aborts and hangs are caught. The
    child's own output is hidden. Turn it off to see prints from the target, or
    for a target that relies on threads or a GPU driver started before
    `fuzz()` or must change memory the caller can see."""
    var workers: Int
    """Number of processes to fuzz with. Each has its own seed and corpus and
    a share of `max_runs`. Needs `isolate`."""
    var minimize: Bool
    """Shrink each distinct crash before saving it."""
    var max_aborts: Int
    """Stop a worker after this many process-ending crashes, each of which
    costs a new `fork()`."""
    var mutator: MutatorChain
    """How inputs are changed."""

    def __init__(
        out self,
        max_runs: Int = 100_000,
        max_input_len: Int = 65_540,
        seed: UInt64 = 0,
        corpus_dir: String = "",
        crash_dir: String = ".mozz_crashes",
        verbose: Bool = True,
        report_file: String = "",
        timeout_ms: Int = 0,
        *,
        isolate: Bool = True,
        workers: Int = 1,
        minimize: Bool = True,
        max_aborts: Int = 100,
        dictionary: List[String] = List[String](),
        var mutator: MutatorChain = default_mutator(),
    ):
        """Create a `FuzzConfig`.

        Args:
            max_runs:      Number of inputs to try.
            max_input_len: Longest input to generate, in bytes.
            seed:          PRNG seed (0 = pick one).
            corpus_dir:    Directory for a persistent corpus (empty = none).
            crash_dir:     Directory to save crash inputs (empty = none).
            verbose:       Print progress and the final report.
            report_file:   Path to write the final report to (empty = none).
            timeout_ms:    Per-input time limit (0 = none).
            isolate:       Run the target in a forked child.
            workers:       Number of processes to fuzz with.
            minimize:      Shrink crashes before saving them.
            max_aborts:    Stop a worker after this many aborts and hangs.
            dictionary:    Words of the input format to insert.
            mutator:       Mutators and their weights.
        """
        self.max_runs = max_runs
        self.max_input_len = max_input_len
        self.seed = seed
        self.corpus_dir = corpus_dir
        self.crash_dir = crash_dir
        self.verbose = verbose
        self.report_file = report_file
        self.timeout_ms = timeout_ms
        self.isolate = isolate
        self.workers = workers
        self.minimize = minimize
        self.max_aborts = max_aborts
        self.mutator = mutator^.with_dictionary(dictionary)


# ── Results ───────────────────────────────────────────────────────────────────


struct Crash(Copyable, Writable):
    """One distinct crash. Crashes with the same message count as one."""

    var kind: OutcomeKind
    """How the target failed."""
    var message: String
    """The error or abort text."""
    var input: List[UInt8]
    """The input, minimized unless that was turned off."""
    var original: List[UInt8]
    """The input as first found."""
    var hits: Int
    """How many inputs triggered it."""
    var path: String
    """Where the input was saved; empty if it was not."""
    var reproducible: Bool
    """Whether the input fails on its own. `False` means the failure needed
    state left behind by earlier inputs, or that a slow input was in time when
    run again."""
    var _options: String
    """What `replay` needs besides the path to see the same failure."""

    @doc_hidden
    def __init__(
        out self, kind: OutcomeKind, var message: String, var input: List[UInt8]
    ):
        self.kind = kind
        self.message = message^
        self.original = input.copy()
        self.input = input^
        self.hits = 1
        self.path = ""
        self.reproducible = True
        self._options = ""

    def write_to(self, mut writer: Some[Writer]):
        """Write the message, the input and where it was saved.

        Args:
            writer: Destination.
        """
        writer.write(self.kind, ": ", self.message, "\n")
        writer.write("[mozz]   input:  ", len(self.input), " bytes")
        if len(self.original) > len(self.input):
            writer.write(" (minimized from ", len(self.original), ")")
        writer.write(": ")
        write_bytes_literal(writer, self.input)
        writer.write("\n[mozz]   hits:   ", self.hits)
        if not self.reproducible:
            writer.write(
                "\n[mozz]   note:   ",
                "finished in time when run again" if self.kind
                == .TIMED_OUT else (
                    "does not fail on its own; the target keeps state between"
                    " inputs"
                ),
            )
        if self.path:
            writer.write("\n[mozz]   saved:  ", self.path)
            writer.write("\n[mozz]   replay: replay")
            if self.kind == .DEVICE:
                writer.write("[target", self._options, ']("', self.path, '")')
            else:
                writer.write('(target, "', self.path, '"', self._options, ")")


def write_bytes_literal(
    mut writer: Some[Writer], data: List[UInt8], limit: Int = 64
):
    """Write bytes as text where printable and `\\xNN` elsewhere.

    Args:
        writer: Destination.
        data:   Bytes to show.
        limit:  Show at most this many.
    """
    comptime HEX = "0123456789abcdef"
    writer.write('"')
    for i in range(min(len(data), limit)):
        var b = data[i]
        if b == 0x22 or b == 0x5C:
            writer.write("\\", chr(Int(b)))
        elif b >= 0x20 and b < 0x7F:
            writer.write(chr(Int(b)))
        else:
            writer.write("\\x", HEX[byte=Int(b >> 4)], HEX[byte=Int(b & 0xF)])
    writer.write('"')
    if len(data) > limit:
        writer.write("...")


struct FuzzReport(Copyable, Writable):
    """The result of a fuzzing run."""

    var seed: UInt64
    """The seed used; pass it back to repeat the run."""
    var runs: Int
    """Inputs tried."""
    var ok: Int
    """Inputs the target accepted."""
    var rejections: Int
    """Inputs the target rejected with an ordinary error."""
    var crash_hits: Int
    """Inputs that crashed the target, repeats included."""
    var corpus_size: Int
    """Seeds held at the end."""
    var crashes: List[Crash]
    """Each distinct crash, in the order found."""
    var seconds: Float64
    """Wall time of the campaign, without minimization."""
    var stopped_early: Bool
    """Whether `max_aborts` ended the run."""

    @doc_hidden
    def __init__(out self, seed: UInt64):
        self.seed = seed
        self.runs = 0
        self.ok = 0
        self.rejections = 0
        self.crash_hits = 0
        self.corpus_size = 0
        self.crashes = List[Crash]()
        self.seconds = 0
        self.stopped_early = False

    def write_to(self, mut writer: Some[Writer]):
        """Write the final report.

        Args:
            writer: Destination.
        """
        writer.write(
            "\n[mozz] ── final report ──────────────────────────────",
            "\n[mozz]   seed:           ",
            self.seed,
            "\n[mozz]   runs:           ",
            self.runs,
            "\n[mozz]   ok:             ",
            self.ok,
            "\n[mozz]   rejections:     ",
            self.rejections,
            "\n[mozz]   corpus:         ",
            self.corpus_size,
            " seeds",
            "\n[mozz]   crashes (hits): ",
            self.crash_hits,
            "\n[mozz]   crashes (uniq): ",
            len(self.crashes),
        )
        if self.seconds > 0:
            var rate = Int(Float64(self.runs) / self.seconds)
            writer.write("\n[mozz]   inputs/second:  ", rate)
        if self.stopped_early:
            writer.write("\n[mozz]   stopped early:  max_aborts reached")
        for i in range(len(self.crashes)):
            writer.write("\n[mozz]\n[mozz] crash ", i + 1, ": ")
            writer.write(self.crashes[i])
        writer.write("\n[mozz] ─────────────────────────────────────────────")


# ── Campaign state ────────────────────────────────────────────────────────────


struct _Campaign(Copyable):
    """Everything one worker needs to continue from where it is."""

    var rng: Xoshiro256
    var corpus: Corpus
    var known_errors: Set[UInt64]
    var length_buckets: UInt64
    var next_run: Int
    var last_run: Int
    var report: FuzzReport
    var crash_keys: Dict[UInt64, Int]
    var aborts: Int

    def __init__(
        out self, seed: UInt64, var corpus: Corpus, runs: Int, root_seed: UInt64
    ):
        self.rng = Xoshiro256(seed)
        self.corpus = corpus^
        self.known_errors = Set[UInt64]()
        self.length_buckets = 0
        self.next_run = 0
        self.last_run = runs
        self.report = FuzzReport(root_seed)
        self.crash_keys = Dict[UInt64, Int]()
        self.aborts = 0

    def record_crash(
        mut self,
        kind: OutcomeKind,
        message: String,
        input: Span[UInt8, _],
        config: FuzzConfig,
    ):
        """File a crash under its message, saving the first of each kind."""
        var key = _message_key(message.as_bytes()) ^ UInt64(kind._value)
        if key in self.crash_keys:
            try:
                self.report.crashes[self.crash_keys[key]].hits += 1
            except:
                pass
            return
        self.crash_keys[key] = len(self.report.crashes)
        var crash = Crash(kind, message, List[UInt8](input))
        if kind == .TIMED_OUT:
            crash._options = String(", timeout_ms=", config.timeout_ms)
        if config.crash_dir:
            crash.path = _save_crash(crash, config)
        self.report.crashes.append(crash^)


# ── Shared state layout ───────────────────────────────────────────────────────

comptime _W_RUN = 0
"""Index of the current run; the parent watches it for hangs."""
comptime _W_PHASE = 1
comptime _W_OK = 2
comptime _W_REJECTED = 3
comptime _W_HITS = 4
comptime _W_INPUT_LEN = 5
comptime _W_RNG = 6
"""Four words of generator state, as of the current run's target call."""
comptime _W_JOURNAL = 10
"""Bytes of journal published so far."""
comptime _HEADER_BYTES = 128

comptime _PHASE_ENGINE: UInt64 = 0
comptime _PHASE_TARGET: UInt64 = 1

comptime _JOURNAL_BYTES = 1 << 24

comptime _EVENT_SEED: UInt64 = 1
comptime _EVENT_ERROR: UInt64 = 2
comptime _EVENT_CRASH: UInt64 = 3

comptime _EXIT_DONE = 0
comptime _EXIT_JOURNAL_FULL = 3


struct _Link(Movable):
    """One worker's shared memory and the parent's place in its journal.

    Layout: header words, the input under test, then a journal of discoveries.
    A journal entry is three words (kind, length a, length b) and two byte
    strings, padded to eight bytes.
    """

    var memory: SharedMemory
    var journal_at: Int
    var consumed: Int
    var pid: Int
    var watched_run: UInt64
    var watched_since: Int
    var finished: Bool

    def __init__(out self, max_input_len: Int) raises:
        self.journal_at = _HEADER_BYTES + _align(max_input_len)
        # Room past the journal limit for the entries of one last run.
        var slack = 4 * _align(max_input_len) + (1 << 18)
        self.memory = SharedMemory(self.journal_at + _JOURNAL_BYTES + slack)
        self.consumed = 0
        self.pid = 0
        self.watched_run = UInt64.max
        self.watched_since = 0
        self.finished = False

    @always_inline
    def publish_input(self, run: Int, input: List[UInt8], rng: Xoshiro256):
        """Record the input about to run, so it survives the process."""
        self.memory.write(_HEADER_BYTES, Span(input))
        self.memory.store(_W_INPUT_LEN, UInt64(len(input)))
        self.memory.store(_W_RNG, rng.s0)
        self.memory.store(_W_RNG + 1, rng.s1)
        self.memory.store(_W_RNG + 2, rng.s2)
        self.memory.store(_W_RNG + 3, rng.s3)
        self.memory.store(_W_RUN, UInt64(run))
        self.memory.store(_W_PHASE, _PHASE_TARGET)

    def append(self, kind: UInt64, a: Span[UInt8, _], b: Span[UInt8, _]):
        """Add a journal entry and publish it."""
        var used = Int(self.memory.load(_W_JOURNAL))
        var at = self.journal_at + used
        # Cap messages so that one run always fits in the slack.
        var b_len = min(len(b), 1 << 16)
        self.memory.store(at // 8, kind)
        self.memory.store(at // 8 + 1, UInt64(len(a)))
        self.memory.store(at // 8 + 2, UInt64(b_len))
        self.memory.write(at + 24, a)
        self.memory.write(at + 24 + _align(len(a)), b[:b_len])
        used += 24 + _align(len(a)) + _align(b_len)
        self.memory.store(_W_JOURNAL, UInt64(used))

    def journal_full(self) -> Bool:
        """Whether the child should stop so the parent can drain it."""
        return Int(self.memory.load(_W_JOURNAL)) >= _JOURNAL_BYTES


@always_inline
def _align(n: Int) -> Int:
    """Round up to a multiple of eight."""
    return (n + 7) & ~7


# ── The loop ──────────────────────────────────────────────────────────────────


def _run_campaign[
    shared: Bool
](
    target: Some[def(List[UInt8]) raises],
    mut state: _Campaign,
    config: FuzzConfig,
    link: Optional[Pointer[_Link, MutUntrackedOrigin]],
    clock: _Progress,
) raises -> Bool:
    """Run inputs until the campaign ends or the journal fills up.

    Parameters:
        shared: Whether this is a forked child reporting through `link`.

    Returns:
        Whether every run is done.
    """
    var input = List[UInt8](capacity=1024)
    var progress = clock.copy()
    # Counters stay in registers and are published once per input.
    var ok = state.report.ok
    var rejected = state.report.rejections
    var hits = state.report.crash_hits

    for run in range(state.next_run, state.last_run):
        var seed = state.corpus.view(state.corpus.pick_index(state.rng))
        config.mutator.apply(seed, state.corpus, state.rng, input)
        if len(input) > config.max_input_len:
            input.shrink(config.max_input_len)

        comptime if shared:
            link.value()[].publish_input(run, input, state.rng)

        var error = Optional[Error](None)
        try:
            target(input)
        except e:
            error = e^

        comptime if shared:
            link.value()[].memory.store(_W_PHASE, _PHASE_ENGINE)

        if not error:
            ok += 1
            var bucket = _length_bucket(len(input))
            if (state.length_buckets >> bucket) & 1 == 0:
                state.length_buckets |= UInt64(1) << bucket
                _ = state.corpus.insert(Span(input))
                comptime if shared:
                    link.value()[].append(
                        _EVENT_SEED, Span(input), "".as_bytes()
                    )
        else:
            var message = String(error.value())
            var key = _message_key(message.as_bytes())
            if key in state.known_errors:
                rejected += 1
            elif _is_crash(message):
                hits += 1
                comptime if shared:
                    link.value()[].append(
                        _EVENT_CRASH, Span(input), message.as_bytes()
                    )
                else:
                    state.record_crash(.RAISED, message, Span(input), config)
            else:
                rejected += 1
                state.known_errors.add(key)
                _ = state.corpus.insert(Span(input))
                comptime if shared:
                    link.value()[].append(
                        _EVENT_ERROR, Span(input), message.as_bytes()
                    )

        comptime if shared:
            link.value()[].memory.store(_W_OK, UInt64(ok))
            link.value()[].memory.store(_W_REJECTED, UInt64(rejected))
            link.value()[].memory.store(_W_HITS, UInt64(hits))
            if link.value()[].journal_full():
                link.value()[].memory.store(_W_RUN, UInt64(run + 1))
                return False
        elif True:
            if run & 0x3FF == 0 and progress.due():
                progress.show(run, hits, state.corpus.size(), rejected)

    state.report.ok = ok
    state.report.rejections = rejected
    state.report.crash_hits = hits
    state.next_run = state.last_run
    comptime if shared:
        link.value()[].memory.store(_W_RUN, UInt64(state.last_run))
    return True


@always_inline
def _length_bucket(n: Int) -> UInt64:
    """Group lengths by power of two (0, 1, 2–3, 4–7, ...).

    Args:
        n: Input length.

    Returns:
        A bucket index below 64.
    """
    return UInt64(0) if n == 0 else UInt64(64 - count_leading_zeros(UInt64(n)))


def _message_key(text: Span[UInt8, _]) -> UInt64:
    """Hash an error message with every number replaced by `#`.

    "bad byte at 12" and "bad byte at 90" describe the same behavior, and
    treating them as different would flood the corpus. Line numbers do matter:
    two failed bounds checks in one file are two bugs, so `.mojo:8:19` stays.

    Args:
        text: Message bytes.

    Returns:
        A 64-bit key.
    """
    var h: UInt64 = 0xCBF29CE484222325
    var in_number = False
    var in_location = False
    for i in range(len(text)):
        var b = text[i]
        var is_digit = b >= 0x30 and b <= 0x39
        if b == UInt8(ord(":")):
            in_location = in_location or _ends_with_mojo(text, i)
        elif in_location and is_digit:
            h ^= UInt64(b)
            h *= 0x100000001B3
            continue
        else:
            in_location = False
        if is_digit and in_number:
            continue
        if b == UInt8(ord("-")) and i + 1 < len(text):
            if text[i + 1] >= 0x30 and text[i + 1] <= 0x39:
                continue  # a sign belongs to its number
        in_number = is_digit
        h ^= UInt64(0x23 if is_digit else b)
        h *= 0x100000001B3
    return h


def _is_crash(msg: String) -> Bool:
    """Return `True` if a raised error reads like a failed assertion.

    Args:
        msg: Error message to classify.

    Returns:
        `True` if the message contains a crash marker substring.
    """
    var lower = msg.lower()
    for marker in [
        "assertion failed",
        "assertionerror",
        "index out of bounds",
        "null pointer",
        "use after free",
        "stack overflow",
        "panic",
        "aborted",
    ]:
        if marker in lower:
            return True
    return False


# ── Supervising children ──────────────────────────────────────────────────────


@fieldwise_init
struct _Progress(Copyable):
    """Prints a status line about once a second."""

    var enabled: Bool
    var total: Int
    var last: Int

    def due(mut self) -> Bool:
        """Whether it is time for another line."""
        if not self.enabled:
            return False
        var now = Int(perf_counter_ns())
        if now - self.last < 1_000_000_000:
            return False
        self.last = now
        return True

    def show(self, runs: Int, hits: Int, corpus: Int, rejects: Int):
        """Print one status line."""
        print(
            t"[mozz] crashes: {hits} | runs: {runs} | corpus: {corpus} |"
            t" rejects: {rejects} | {runs * 100 // max(1, self.total)}%"
        )


def _launch(
    target: Some[def(List[UInt8]) raises],
    mut state: _Campaign,
    config: FuzzConfig,
    mut link: _Link,
    progress: _Progress,
) raises:
    """Fork a child that continues `state`."""
    link.memory.store(_W_JOURNAL, 0)
    link.memory.store(_W_PHASE, _PHASE_ENGINE)
    link.memory.store(_W_RUN, UInt64(state.next_run))
    link.memory.store(_W_OK, UInt64(state.report.ok))
    link.memory.store(_W_REJECTED, UInt64(state.report.rejections))
    link.memory.store(_W_HITS, UInt64(state.report.crash_hits))
    link.consumed = 0
    link.watched_run = UInt64.max
    var pid = _fork()
    if pid != 0:
        link.pid = pid
        return
    _silence_output()
    var code = _EXIT_DONE
    try:
        var here = Pointer(to=link).unsafe_origin_cast[MutUntrackedOrigin]()
        if not _run_campaign[shared=True](
            target, state, config, Optional(here), progress
        ):
            code = _EXIT_JOURNAL_FULL
    except:
        code = 1
    _exit_child(code)


def _drain_journal(
    mut link: _Link, mut state: _Campaign, config: FuzzConfig
) raises:
    """Apply everything the child has published since the last call."""
    var available = Int(link.memory.load(_W_JOURNAL))
    while link.consumed < available:
        var at = link.journal_at + link.consumed
        var kind = link.memory.load(at // 8)
        var a_len = Int(link.memory.load(at // 8 + 1))
        var b_len = Int(link.memory.load(at // 8 + 2))
        var input = link.memory.read(at + 24, a_len)
        var text = link.memory.read(at + 24 + _align(a_len), b_len)
        link.consumed += 24 + _align(a_len) + _align(b_len)
        if kind == _EVENT_CRASH:
            var message = String(from_utf8_lossy=text)
            state.record_crash(.RAISED, message, Span(input), config)
            continue
        _ = state.corpus.insert(Span(input))
        if kind == _EVENT_SEED:
            state.length_buckets |= UInt64(1) << _length_bucket(len(input))
        else:
            state.known_errors.add(_message_key(Span(text)))


def _collect(
    target: Some[def(List[UInt8]) raises],
    mut link: _Link,
    mut state: _Campaign,
    config: FuzzConfig,
    signal: Int,
    code: Int,
    hung: Bool,
) raises:
    """Bring `state` up to date after a child ended, recording its crash."""
    _drain_journal(link, state, config)
    state.report.ok = Int(link.memory.load(_W_OK))
    state.report.rejections = Int(link.memory.load(_W_REJECTED))
    state.report.crash_hits = Int(link.memory.load(_W_HITS))
    state.next_run = Int(link.memory.load(_W_RUN))

    var in_target = link.memory.load(_W_PHASE) == _PHASE_TARGET
    if signal == 0 and not in_target:
        if code == _EXIT_DONE or code == _EXIT_JOURNAL_FULL:
            if code == _EXIT_JOURNAL_FULL:
                _restore_rng(link, state)
            return
        raise Error("mozz: a fuzzing process failed with exit code ", code)
    if not in_target:
        raise Error("mozz: a fuzzing process was killed by signal ", signal)

    # The target ended the process. Its input and the generator state were
    # published just before the call.
    var length = Int(link.memory.load(_W_INPUT_LEN))
    var input = link.memory.read(_HEADER_BYTES, length)
    _restore_rng(link, state)
    state.next_run += 1
    state.report.crash_hits += 1
    state.aborts += 1

    if hung:
        var message = String("no result after ", config.timeout_ms, " ms")
        state.record_crash(.TIMED_OUT, message, Span(input), config)
        return
    # Run it once more with its output captured, to learn the message.
    var outcome = _run_one(target, input, config.timeout_ms)
    if outcome.kind == OutcomeKind.ABORTED:
        state.record_crash(.ABORTED, outcome.message, Span(input), config)
        return
    var before = len(state.report.crashes)
    var message = String(
        "ended the process with ",
        String("exit code ", code) if signal
        == 0 else String("signal ", signal),
    )
    state.record_crash(.ABORTED, message, Span(input), config)
    if len(state.report.crashes) > before:
        state.report.crashes[before].reproducible = False


def _restore_rng(link: _Link, mut state: _Campaign):
    """Continue the generator from where the child left it."""
    state.rng.s0 = link.memory.load(_W_RNG)
    state.rng.s1 = link.memory.load(_W_RNG + 1)
    state.rng.s2 = link.memory.load(_W_RNG + 2)
    state.rng.s3 = link.memory.load(_W_RNG + 3)


def _run_one(
    target: Some[def(List[UInt8]) raises], input: List[UInt8], timeout_ms: Int
) raises -> Outcome:
    """Run a single input in its own child."""

    def body() raises {imm target, imm input}:
        target(input)

    return run_isolated(body, timeout_ms=timeout_ms)


def _supervise(
    target: Some[def(List[UInt8]) raises],
    mut states: List[_Campaign],
    config: FuzzConfig,
    var progress: _Progress,
) raises:
    """Drive every worker to the end of its campaign."""
    var links = List[_Link]()
    for _ in range(len(states)):
        links.append(_Link(config.max_input_len))
    try:
        _drive(target, states, links, config, progress)
    except e:
        # Leave no worker behind to run on without a reader.
        for i in range(len(links)):
            if links[i].pid > 0:
                try:
                    _ = _kill_child(links[i].pid)
                except:
                    pass
        raise e^


def _drive(
    target: Some[def(List[UInt8]) raises],
    mut states: List[_Campaign],
    mut links: List[_Link],
    config: FuzzConfig,
    mut progress: _Progress,
) raises:
    """Start the workers and restart each one until its runs are done."""
    for i in range(len(states)):
        _launch(target, states[i], config, links[i], progress)

    var active = len(states)
    var nap = 0.00005
    while active > 0:
        var changed = False
        for i in range(len(states)):
            ref link = links[i]
            ref state = states[i]
            if link.finished:
                continue
            var status = _poll_child(link.pid)
            var hung = False
            if not status.done and config.timeout_ms > 0:
                if _is_hung(link, config.timeout_ms):
                    # The input may finish right now, so look again with the
                    # child at rest before blaming it.
                    status = _pause_child(link.pid)
                    if not status.done:
                        hung = _is_hung(link, config.timeout_ms)
                        if hung:
                            status = _kill_child(link.pid)
                        else:
                            _resume_child(link.pid)
            if not status.done:
                _drain_journal(link, state, config)
                continue
            link.pid = 0
            changed = True
            _collect(
                target,
                link,
                state,
                config,
                status.signal(),
                status.code(),
                hung,
            )
            if state.next_run >= state.last_run:
                link.finished = True
            elif state.aborts >= config.max_aborts:
                state.report.stopped_early = True
                state.last_run = state.next_run
                link.finished = True
            else:
                _launch(target, state, config, link, progress)
            active -= Int(link.finished)
        if progress.due():
            var totals = Array[Int, 4](fill=0)
            for i in range(len(states)):
                totals[0] += Int(links[i].memory.load(_W_RUN))
                totals[1] += Int(links[i].memory.load(_W_HITS))
                totals[2] += states[i].corpus.size()
                totals[3] += Int(links[i].memory.load(_W_REJECTED))
            progress.show(totals[0], totals[1], totals[2], totals[3])
        # Back off while nothing happens, so short runs end promptly and long
        # ones leave the core to the children.
        nap = 0.00005 if changed else min(nap * 1.5, 0.002)
        if active > 0:
            sleep(nap)


def _is_hung(mut link: _Link, timeout_ms: Int) -> Bool:
    """Whether one input has been running for `timeout_ms`."""
    var now = Int(perf_counter_ns())
    var run = link.memory.load(_W_RUN)
    if run != link.watched_run:
        link.watched_run = run
        link.watched_since = now
        return False
    return (
        now - link.watched_since >= timeout_ms * 1_000_000
        and link.memory.load(_W_PHASE) == _PHASE_TARGET
    )


# ── Crash files and minimization ──────────────────────────────────────────────


def _warn(config: FuzzConfig, what: String, error: Error):
    """Mention a problem that is no reason to lose the results."""
    if config.verbose:
        print("[mozz] warning: could not ", what, ": ", error, sep="")


def _load_seeds(config: FuzzConfig, mut corpus: Corpus):
    """Add the saved corpus, skipping what cannot be read."""
    if not config.corpus_dir:
        return
    try:
        for path in _list_bin_files(config.corpus_dir):
            try:
                var seed = _read_file(path)
                if len(seed) > 0:
                    _ = corpus.insert(Span(seed))
            except e:
                _warn(config, "read a seed", e)
    except e:
        _warn(config, "list the corpus", e)


def _save_results(config: FuzzConfig, report: FuzzReport, corpus: Corpus):
    """Print the report, then write it and the corpus where asked."""
    if config.verbose:
        print(report)
    if config.report_file:
        try:
            with open(config.report_file, "w") as f:
                f.write(report, "\n")
        except e:
            _warn(config, "write the report", e)
    if config.corpus_dir:
        try:
            corpus.save(config.corpus_dir)
        except e:
            _warn(config, "save the corpus", e)


def _save_crash(crash: Crash, config: FuzzConfig) -> String:
    """Write a crash as found, under the next free number.

    Args:
        crash:  Crash to save.
        config: Run configuration.

    Returns:
        The path written, or an empty string if that failed.
    """
    var prefix = "hang_" if crash.kind == OutcomeKind.TIMED_OUT else "crash_"
    try:
        _mkdir(config.crash_dir)
        var number = 1
        var path: String
        while True:
            path = (
                config.crash_dir + "/" + prefix + _zero_pad(number, 4) + ".bin"
            )
            if not exists(path):
                break
            number += 1
        _write_file(path, crash.input)
        return path^
    except e:
        _warn(config, "save a crash", e)
        return ""


def _update_saved(mut crash: Crash, dir: String) raises:
    """Replace a saved input by its minimized form.

    If an earlier run already saved the same bytes, keep that file instead, so
    repeated runs do not pile up copies.
    """
    var hash = _hash_bytes(Span(crash.input))
    for path in _list_bin_files(dir):
        if path != crash.path and _hash_bytes(Span(_read_file(path))) == hash:
            remove(crash.path)
            crash.path = path
            return
    _write_file(crash.path, crash.input)


def _minimize_crash(
    target: Some[def(List[UInt8]) raises], mut crash: Crash, config: FuzzConfig
) raises:
    """Shrink `crash.input` while it keeps failing the same way, then make
    the message the one the smaller input gives."""
    if not crash.reproducible or len(crash.input) == 0:
        return
    var before = len(crash.input)
    _shrink_input(target, crash, config)
    if len(crash.input) == before or crash.kind == OutcomeKind.TIMED_OUT:
        return
    var message = _fails_alone(target, crash, config)
    if message:
        crash.message = message.take()
    else:
        # The search ran many inputs in one process, and this one needed them.
        crash.input = crash.original.copy()


def _fails_alone(
    target: Some[def(List[UInt8]) raises], crash: Crash, config: FuzzConfig
) raises -> Optional[String]:
    """Run a crash's input by itself; returns the message if it fails the same
    way."""
    var outcome = Outcome(.RETURNED, "", "")
    if config.isolate:
        outcome = _run_one(target, crash.input, config.timeout_ms)
    else:
        try:
            target(crash.input)
        except e:
            outcome = Outcome(.RAISED, String(e), "")
    if outcome.kind != crash.kind:
        return None
    if crash.kind != OutcomeKind.TIMED_OUT and _message_key(
        outcome.message.as_bytes()
    ) != _message_key(crash.message.as_bytes()):
        return None
    return outcome.message


def _shrink_input(
    target: Some[def(List[UInt8]) raises], mut crash: Crash, config: FuzzConfig
) raises:
    """Shrink `crash.input` while it keeps failing the same way."""
    var kind = crash.kind
    var key = _message_key(crash.message.as_bytes())

    def raises_same(data: List[UInt8]) raises {imm target, var key} -> Bool:
        try:
            target(data)
            return False
        except e:
            return _message_key(String(e).as_bytes()) == key

    if not config.isolate:
        crash.input = ddmin(crash.input, raises_same, max_checks=20_000)
        return

    if kind == OutcomeKind.RAISED:
        # One child does the whole search and publishes each improvement, so a
        # candidate that aborts costs only the rest of the search.
        var capacity = len(crash.input)
        var best = SharedMemory(16 + _align(capacity))
        best.write(16, Span(crash.input))
        best.store(0, UInt64(capacity))

        def search() raises {imm raises_same, imm best, imm crash}:
            def check(
                data: List[UInt8],
            ) raises {imm raises_same, imm best} -> Bool:
                if not raises_same(data):
                    return False
                best.write(16, Span(data))
                best.store(0, UInt64(len(data)))
                return True

            _ = ddmin(crash.input, check, max_checks=20_000)

        _ = run_isolated(search, timeout_ms=10_000)
        crash.input = best.read(16, Int(best.load(0)))
        return

    # An abort ends each child, so every check costs a fork.
    def ends_same(
        data: List[UInt8],
    ) raises {imm target, var key, var kind, imm config} -> Bool:
        var outcome = _run_one(target, data, config.timeout_ms)
        if outcome.kind != kind:
            return False
        return (
            kind == OutcomeKind.TIMED_OUT
            or _message_key(outcome.message.as_bytes()) == key
        )

    # A hang costs its full timeout each time it is confirmed.
    var checks = 256 if kind == OutcomeKind.ABORTED else 48
    crash.input = ddmin(crash.input, ends_same, max_checks=checks)


# ── Entry points ──────────────────────────────────────────────────────────────


def run_fuzz(
    target: Some[def(List[UInt8]) raises],
    config: FuzzConfig = FuzzConfig(),
    seeds: List[List[UInt8]] = List[List[UInt8]](),
) raises -> FuzzReport:
    """Fuzz `target` and return what happened, without raising on crashes.

    Args:
        target: Function or closure to fuzz.
        config: Run configuration.
        seeds:  Extra starting inputs.

    Returns:
        Counts and every distinct crash.

    Raises:
        Error: If the configuration is invalid or a process cannot be created.
    """
    if config.workers < 1:
        raise Error("mozz: workers must be at least 1")
    if not config.isolate and (config.workers > 1 or config.timeout_ms > 0):
        raise Error("mozz: workers and timeout_ms need isolate=True")
    if config.max_input_len < 0:
        raise Error("mozz: max_input_len must not be negative")

    var corpus = Corpus.default()
    for seed in seeds:
        _ = corpus.insert(Span(seed))
    _load_seeds(config, corpus)

    var root = resolve_seed(config.seed)
    var workers = min(config.workers, max(1, config.max_runs))
    var states = List[_Campaign]()
    for i in range(workers):
        var share = config.max_runs // workers
        share += 1 if i < config.max_runs % workers else 0
        var seed = root
        if i > 0:
            seed = resolve_seed(_mix64[1](root + UInt64(i) * _GAMMA))
        states.append(_Campaign(seed, corpus.copy(), share, root))

    var start = perf_counter_ns()
    var progress = _Progress(config.verbose, config.max_runs, Int(start))
    if config.isolate:
        _supervise(target, states, config, progress^)
    else:
        _ = _run_campaign[shared=False](
            target, states[0], config, None, progress
        )

    var merged = FuzzReport(root)
    merged.seconds = Float64(perf_counter_ns() - start) / 1e9
    var known = Dict[UInt64, Int]()
    for ref state in states:
        merged.runs += state.next_run
        merged.ok += state.report.ok
        merged.rejections += state.report.rejections
        merged.crash_hits += state.report.crash_hits
        merged.stopped_early |= state.report.stopped_early
        for i in range(state.corpus.size()):
            _ = corpus.insert(state.corpus.view(i))
        for ref crash in state.report.crashes:
            var key = _message_key(crash.message.as_bytes())
            key ^= UInt64(crash.kind._value)
            if key in known:
                merged.crashes[known[key]].hits += crash.hits
                if crash.path:
                    try:
                        remove(crash.path)
                    except e:
                        _warn(config, "remove a duplicate crash", e)
                continue
            known[key] = len(merged.crashes)
            merged.crashes.append(crash.copy())
    merged.corpus_size = corpus.size()

    for ref crash in merged.crashes:
        try:
            # An abort was already repeated when it was found.
            if crash.kind != OutcomeKind.ABORTED:
                crash.reproducible = Bool(_fails_alone(target, crash, config))
            if config.minimize:
                _minimize_crash(target, crash, config)
            if crash.path:
                _update_saved(crash, config.crash_dir)
        except e:
            _warn(config, "minimize a crash", e)

    _save_results(config, merged, corpus)
    return merged^


def fuzz(
    target: Some[def(List[UInt8]) raises],
    config: FuzzConfig = FuzzConfig(),
    seeds: List[List[UInt8]] = List[List[UInt8]](),
) raises:
    """Fuzz `target` and raise if it crashed.

    Each step picks a seed, mutates it and runs the target. An input joins the
    corpus when it produces an error message not seen before (numbers aside)
    or is accepted at a new length. Crashes are grouped by message, minimized
    and saved to `config.crash_dir`.

    Args:
        target: Function or closure to fuzz. It should raise on bad input;
            aborts, hangs and assertion errors count as crashes.
        config: Run configuration (optional; defaults are sensible).
        seeds:  Extra starting inputs. Valid examples of the format help most.

    Raises:
        Error: If any crashes are found, with the first one described.
    """
    var report = run_fuzz(target, config, seeds)
    if len(report.crashes) == 0:
        return
    var text = String(
        "mozz: ",
        counted(len(report.crashes), "distinct crash", "distinct crashes"),
        " found in ",
        counted(report.runs, "run"),
        " with seed ",
        report.seed,
    )
    if config.crash_dir:
        text += String(" -- inputs saved to ", config.crash_dir)
    raise Error(text, "\n[mozz] ", report.crashes[0])


def fuzz(
    target: FuzzTarget,
    config: FuzzConfig = FuzzConfig(),
    seeds: List[List[UInt8]] = List[List[UInt8]](),
) raises:
    """Fuzz a function held in a variable; see the other overload.

    Args:
        target: Function to fuzz.
        config: Run configuration.
        seeds:  Extra starting inputs.

    Raises:
        Error: If any crashes are found, with the first one described.
    """

    def call(data: List[UInt8]) raises {var target}:
        target(data)

    fuzz(call, config, seeds)


def replay(
    target: Some[def(List[UInt8]) raises], path: String, timeout_ms: Int = 0
) raises:
    """Run `target` on saved inputs and raise if any still crashes.

    Point it at one file to reproduce a crash, or at a directory to run it as
    a regression suite. Each input runs in its own child process.

    Args:
        target:     Function or closure the inputs were found with.
        path:       A `.bin` file, or a directory of them.
        timeout_ms: Treat an input that runs longer than this as a hang.

    Raises:
        Error: If `path` does not exist, or listing every input that still
            crashes.
    """
    var files: List[String]
    if isdir(path):
        files = _list_bin_files(path)
    elif exists(path):
        files = [path]
    else:
        raise Error("mozz: no such file or directory: ", path)
    var failures = String()
    for file in files:
        var outcome = _run_one(target, _read_file(file), timeout_ms)
        if outcome.kind == OutcomeKind.RETURNED:
            continue
        if outcome.kind == OutcomeKind.RAISED and not _is_crash(
            outcome.message
        ):
            continue
        failures += String("\n  ", file, ": ", outcome)
    if failures:
        raise Error("mozz: saved inputs still crash:", failures)
