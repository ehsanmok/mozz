"""Property-based testing: `forall` and its relatives.

A property is a function that takes a value and returns `True`, or raises
nothing, for every valid value. `forall` looks for a value that breaks it and
reduces that value to the simplest one that still does.

```mojo
from mozz import forall, integers, lists

def reversing_twice_changes_nothing(xs: List[Int]) -> Bool:
    var ys = xs.copy()
    ys.reverse()
    ys.reverse()
    return ys == xs

def main() raises:
    forall(lists(integers()), reversing_twice_changes_nothing)
```
"""

from std.builtin.rebind import downcast
from std.os.path import dirname, exists

from .arbitrary import Fuzzable
from .corpus import _mkdir
from .derive import arbitrary
from .isolate import OutcomeKind, SharedMemory, run_isolated
from .minimize import ddmin
from .rng import Xoshiro256, resolve_seed
from .show import counted, show_value
from .simplify import NeutralShrink, ShrinkStrategy
from .shrink import RETURNED_FALSE, Attempt, Shrinker, attempt
from .source import REJECTED, Mirror, Source, format_tape, parse_tape
from .strategy import Generable, Strategy


# ── Strategies ────────────────────────────────────────────────────────────────


def forall[
    S: Strategy
](
    strategy: S,
    prop: Some[def(S.Value) raises -> Bool],
    *,
    trials: Int = 1_000,
    seed: UInt64 = 0,
    examples: List[S.Value] = List[S.Value](),
    max_shrinks: Int = 5_000,
    replay: String = "",
    regressions: String = "",
    isolate: Bool = False,
) raises:
    """Test a property on values from a strategy.

    Parameters:
        S: Type of the strategy.

    Args:
        strategy:    What values to generate, such as `integers(0, 100)`.
        prop:        The property. Returning `False` or raising is a failure;
            `assume` skips a value.
        trials:      How many values to test.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        examples:    Values to test first, every time.
        max_shrinks: Most candidates to run while simplifying a failure, which
            also stops after 20 seconds.
        replay:      Run only this one value, given by the `replay` line of a
            failure report.
        regressions: File that remembers failures. Its values are tested first
            and new failures are added. Check it in with the tests.
        isolate:     Test in a forked child, so that an abort is a failure like
            any other instead of ending the test program.

    Raises:
        Error: If the property fails, with the simplest failing value.
    """
    for i in range(len(examples)):
        _check_example(prop, examples[i], i, isolate)

    def trial(mut src: Source) raises {imm strategy, imm prop} -> Bool:
        return prop(strategy.draw(src))

    def show(mut src: Source) raises {imm strategy} -> Bool:
        var value = strategy.draw(src)
        src.note(show_value(value))
        return True

    run_trials(
        trial,
        show,
        trials=trials,
        seed=seed,
        max_shrinks=max_shrinks,
        replay=replay,
        regressions=regressions,
        isolate=isolate,
    )


def forall[
    T: Generable
](
    prop: Some[def(T) raises -> Bool],
    *,
    trials: Int = 1_000,
    seed: UInt64 = 0,
    examples: List[T] = List[T](),
    max_shrinks: Int = 5_000,
    replay: String = "",
    regressions: String = "",
    isolate: Bool = False,
) raises:
    """Test a property on values of a type, generated from its fields.

    ```mojo
    from mozz import forall

    @fieldwise_init
    struct Color(Copyable, Writable):
        var r: UInt8
        var g: UInt8
        var b: UInt8

    def main() raises:
        forall[Color](lambda (c: Color) -> Bool: 255 - (255 - c.r) == c.r)
    ```

    Parameters:
        T: The type. See `mozz.derive` for what is supported.

    Args:
        prop:        The property. Returning `False` or raising is a failure;
            `assume` skips a value.
        trials:      How many values to test.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        examples:    Values to test first, every time.
        max_shrinks: Most candidates to run while simplifying a failure.
        replay:      Run only this one value.
        regressions: File that remembers failures.
        isolate:     Test in a forked child, so that an abort is a failure.

    Raises:
        Error: If the property fails, with the simplest failing value.
    """
    comptime if conforms_to(T, Fuzzable):
        # Its own generator gives the shrinker nothing to work with, but it
        # comes with a minimizer.
        comptime F = downcast[T, Fuzzable & Deinitable]

        def inner(value: F) raises {imm prop} -> Bool:
            return prop(rebind[T](value))

        for i in range(len(examples)):
            _check_example(prop, examples[i], i, isolate)
        _forall_shrinking(
            arbitrary[F](),
            inner,
            NeutralShrink[F](),
            trials=trials,
            seed=seed,
            max_shrinks=max_shrinks,
            replay=replay,
            regressions=regressions,
            isolate=isolate,
        )
    else:
        forall(
            arbitrary[T](),
            prop,
            trials=trials,
            seed=seed,
            examples=examples,
            max_shrinks=max_shrinks,
            replay=replay,
            regressions=regressions,
            isolate=isolate,
        )


def forall[
    S: Strategy, R: ShrinkStrategy
](
    strategy: S,
    prop: Some[def(S.Value) raises -> Bool],
    *,
    shrink: R,
    trials: Int = 1_000,
    seed: UInt64 = 0,
    max_shrinks: Int = 5_000,
    replay: String = "",
    regressions: String = "",
    isolate: Bool = False,
) raises:
    """Test a property and simplify failures with your own strategy.

    Parameters:
        S: Type of the strategy.
        R: Type of the shrink strategy.

    Args:
        strategy:    What values to generate.
        prop:        The property.
        shrink:      How to simplify a failing value, instead of the built-in
            way.
        trials:      How many values to test.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        max_shrinks: Most candidates to run while simplifying.
        replay:      Run only this one value.
        regressions: File that remembers failures.
        isolate:     Test in a forked child, so that an abort is a failure.

    Raises:
        Error: If the property fails, with the simplest failing value.
    """
    _forall_shrinking(
        strategy,
        prop,
        shrink,
        trials=trials,
        seed=seed,
        max_shrinks=max_shrinks,
        replay=replay,
        regressions=regressions,
        isolate=isolate,
    )


def forall[
    T: Generable, R: ShrinkStrategy
](
    prop: Some[def(T) raises -> Bool],
    *,
    shrink: R,
    trials: Int = 1_000,
    seed: UInt64 = 0,
    max_shrinks: Int = 5_000,
    replay: String = "",
    regressions: String = "",
    isolate: Bool = False,
) raises:
    """Test a property on a derived type with your own shrink strategy.

    Parameters:
        T: The type.
        R: Type of the shrink strategy.

    Args:
        prop:        The property.
        shrink:      How to simplify a failing value.
        trials:      How many values to test.
        seed:        PRNG seed; 0 picks one, which a failure report shows.
        max_shrinks: Most candidates to run while simplifying.
        replay:      Run only this one value.
        regressions: File that remembers failures.
        isolate:     Test in a forked child, so that an abort is a failure.

    Raises:
        Error: If the property fails, with the simplest failing value.
    """
    _forall_shrinking(
        arbitrary[T](),
        prop,
        shrink,
        trials=trials,
        seed=seed,
        max_shrinks=max_shrinks,
        replay=replay,
        regressions=regressions,
        isolate=isolate,
    )


def _forall_shrinking[
    S: Strategy, R: ShrinkStrategy
](
    strategy: S,
    prop: Some[def(S.Value) raises -> Bool],
    shrink: R,
    *,
    trials: Int,
    seed: UInt64,
    max_shrinks: Int,
    replay: String,
    regressions: String,
    isolate: Bool,
) raises:
    """Find a failure, then simplify the value itself."""
    comptime assert (
        R.Value == S.Value
    ), "forall: shrink= is for a different type than the strategy"

    def trial(mut src: Source) raises {imm strategy, imm prop} -> Bool:
        return prop(strategy.draw(src))

    def show(mut src: Source) raises {imm strategy} -> Bool:
        var value = strategy.draw(src)
        src.note(show_value(value))
        return True

    var search = _search(
        trial,
        trials=trials,
        seed=seed,
        max_shrinks=0,
        replay=replay,
        regressions=regressions,
        isolate=isolate,
    )
    if not search:
        return
    ref found = search.value()
    ref tape = found.original
    var memory = Optional[SharedMemory](None)
    if isolate:
        memory = Optional(SharedMemory(Mirror.SIZE))
    if (
        found.flaky
        or found.best.src.truncated
        or attempt(show, Source(replay=tape.copy()), memory).failed
    ):
        # There is no value to simplify: it did not fail again, or generating
        # it is what failed.
        raise Error(_report(found, show, isolate, "value"))
    var src = Source(replay=tape.copy())
    var value = strategy.draw(src)
    var original = show_value(value)
    var failure = Attempt(Source(Xoshiro256(1)))
    failure.fail(found.best.kind, found.best.message.copy())
    var key = failure.key()

    var steps = 0
    var runs = 0
    var improved = True
    while improved and runs < max_shrinks:
        improved = False
        for var candidate in shrink.shrink(rebind[R.Value](value)):
            runs += 1
            var simpler = rebind_var[S.Value](candidate^)
            var next = _judge(prop, simpler, isolate)
            if next.failed and next.key() == key:
                swap(value, simpler)
                swap(failure, next)
                steps += 1
                improved = True
                break
            if runs >= max_shrinks:
                break

    var out = String(
        "mozz: property failed after ",
        counted(found.trials, "trial"),
        "\n  value:    ",
        _indented(show_value(value)),
    )
    if steps > 0:
        out += String("\n  found as: ", _shortened(original))
    out += String("\n  error:    ", _indented(failure.message))
    if steps > 0:
        out += String(
            "\n  shrunk:   ", counted(steps, "step"), ", ", counted(runs, "run")
        )
    out += String("\n  seed:     ", found.seed)
    # The value itself has no tape, so the replay starts from the original.
    raise Error(out, '\n  replay:   replay="', format_tape(tape), '"')


def _judge[
    T: Movable & Deinitable
](prop: Some[def(T) raises -> Bool], value: T, isolate: Bool) raises -> Attempt:
    """Test one value, without a tape."""
    var result = Attempt(Source(Xoshiro256(1)))
    if not isolate:
        var error = _failure(prop, value)
        if error:
            result.fail(.RAISED, error.take())
        return result^

    def body() raises {imm prop, imm value}:
        if not prop(value):
            raise Error(RETURNED_FALSE)

    var outcome = run_isolated(body)
    if outcome.kind != OutcomeKind.RETURNED:
        result.fail(outcome.kind, outcome.message)
    return result^


def _check_example[
    T: Movable & Deinitable
](
    prop: Some[def(T) raises -> Bool], value: T, index: Int, isolate: Bool
) raises:
    """Test one value given by the caller."""
    var result = _judge(prop, value, isolate)
    if result.failed:
        raise Error(
            "mozz: property failed on examples[",
            index,
            "]\n  value:    ",
            show_value(value),
            "\n  error:    ",
            result.message,
        )


# ── The engine ────────────────────────────────────────────────────────────────


struct _Search(Movable):
    """The result of looking for a failure and simplifying it."""

    var seed: UInt64
    var trials: Int
    """Trials run, including the failing one."""
    var original: List[UInt64]
    """Tape of the failure as found."""
    var incomplete: Bool
    """Whether `original` is only the start of a tape too long to keep."""
    var best: Attempt
    """The simplest failure."""
    var steps: Int
    var runs: Int
    var flaky: String
    """The error of a failure that did not happen again, if that is so."""

    def __init__(out self, seed: UInt64):
        self.seed = seed
        self.trials = 0
        self.original = List[UInt64]()
        self.incomplete = False
        self.best = Attempt(Source(Xoshiro256(1)))
        self.steps = 0
        self.runs = 0
        self.flaky = ""


def run_trials(
    trial: Some[def(mut Source) raises -> Bool],
    show: Some[def(mut Source) raises -> Bool],
    *,
    trials: Int = 1_000,
    seed: UInt64 = 0,
    max_shrinks: Int = 5_000,
    replay: String = "",
    regressions: String = "",
    isolate: Bool = False,
    label: String = "value",
) raises:
    """Run a test that draws its own choices; `forall` is built on this.

    Args:
        trial:       Draws what it needs and returns whether the test passed.
        show:        Draws the same and describes it with `src.note`. Its
            result and errors are ignored.
        trials:      How many times to run.
        seed:        PRNG seed; 0 picks one.
        max_shrinks: Most candidates to run while simplifying.
        replay:      Run only this recorded trial.
        regressions: File that remembers failures.
        isolate:     Run in a forked child.
        label:       What the report calls the described value.

    Raises:
        Error: If the trial fails, with the simplest form found.
    """
    var found = _search(
        trial,
        trials=trials,
        seed=seed,
        max_shrinks=max_shrinks,
        replay=replay,
        regressions=regressions,
        isolate=isolate,
    )
    if not found:
        return
    raise Error(_report(found.value(), show, isolate, label))


def _search(
    trial: Some[def(mut Source) raises -> Bool],
    *,
    trials: Int,
    seed: UInt64,
    max_shrinks: Int,
    replay: String,
    regressions: String,
    isolate: Bool,
) raises -> Optional[_Search]:
    """Look for a failure and simplify it."""
    var result = _Search(resolve_seed(seed))

    def memory() raises {imm isolate} -> Optional[SharedMemory]:
        if isolate:
            return Optional(SharedMemory(Mirror.SIZE))
        return None

    var first: Attempt
    if replay:
        first = attempt(trial, Source(replay=parse_tape(replay)), memory())
        result.trials = 1
        if first.rejected:
            raise Error("mozz: the replayed trial was skipped by assume()")
        if not first.failed:
            return None
        # The string usually comes from a report, so it is simple already.
        result.original = first.src.tape.copy()
        result.best = first^
        return Optional(result^)

    var known = _read_regressions(regressions)
    for i in range(len(known)):
        first = attempt(trial, Source(replay=known[i].copy()), memory())
        if first.failed:
            result.original = first.src.tape.copy()
            var shrinker = Shrinker(first^, max_shrinks, memory())
            shrinker.run(trial)
            result.trials = i + 1
            result.steps = shrinker.steps
            result.runs = shrinker.runs
            swap(result.best, shrinker.best)
            return Optional(result^)

    var state = _Progress(Xoshiro256(result.seed))
    var error: Optional[Error]
    if isolate:
        error = _run_live_isolated(trial, trials, state)
    else:
        error = _run_live(trial, trials, state)
    if not error:
        if state.passed < trials:
            raise Error(
                "mozz: gave up after ",
                state.passed,
                " of ",
                trials,
                " trials, because assume() or filter() skipped ",
                state.rejected,
                " others. Build valid values directly, for example with map().",
            )
        return None

    result.trials = state.passed + 1
    first = attempt(trial, Source(state.rng, record=True), memory())
    result.original = first.src.tape.copy()
    result.incomplete = first.src.truncated
    if not first.failed:
        result.flaky = String(error.value())
        result.best = first^
        return Optional(result^)
    var shrinker = Shrinker(first^, max_shrinks, memory())
    shrinker.run(trial)
    result.steps = shrinker.steps
    result.runs = shrinker.runs
    swap(result.best, shrinker.best)
    if not result.best.src.truncated:
        _add_regression(regressions, result.best.src.tape, known)
    return Optional(result^)


struct _Progress(Movable):
    """Where a run of live trials is."""

    var rng: Xoshiro256
    """Generator state at the start of the current trial."""
    var passed: Int
    var rejected: Int

    def __init__(out self, rng: Xoshiro256):
        self.rng = rng
        self.passed = 0
        self.rejected = 0

    def exhausted(self, trials: Int) -> Bool:
        """Whether too many trials were skipped to go on."""
        return self.rejected > 10 * trials + 1_000


def _run_live(
    trial: Some[def(mut Source) raises -> Bool],
    trials: Int,
    mut state: _Progress,
) raises -> Optional[Error]:
    """Run trials until one fails, leaving its generator state in `state`."""
    var src = Source(state.rng)
    while state.passed < trials and not state.exhausted(trials):
        state.rng = src.rng
        try:
            if not trial(src):
                return Optional(Error(RETURNED_FALSE))
            state.passed += 1
        except e:
            if String(e) != REJECTED:
                return Optional(e^)
            state.rejected += 1
    return None


def _run_live_isolated(
    trial: Some[def(mut Source) raises -> Bool],
    trials: Int,
    mut state: _Progress,
) raises -> Optional[Error]:
    """Like `_run_live`, in one child that notes each trial's start."""
    var memory = SharedMemory(64)
    var start = state.rng

    def body() raises {imm trial, imm memory, var trials, var start}:
        var src = Source(start)
        var local = _Progress(start)
        while local.passed < trials and not local.exhausted(trials):
            memory.store(0, src.rng.s0)
            memory.store(1, src.rng.s1)
            memory.store(2, src.rng.s2)
            memory.store(3, src.rng.s3)
            memory.store(4, UInt64(local.passed))
            memory.store(5, UInt64(local.rejected))
            try:
                if not trial(src):
                    raise Error(RETURNED_FALSE)
                local.passed += 1
            except e:
                if String(e) != REJECTED:
                    raise e^
                local.rejected += 1
        memory.store(4, UInt64(local.passed))
        memory.store(5, UInt64(local.rejected))

    var outcome = run_isolated(body)
    state.rng.s0 = memory.load(0)
    state.rng.s1 = memory.load(1)
    state.rng.s2 = memory.load(2)
    state.rng.s3 = memory.load(3)
    state.passed = Int(memory.load(4))
    state.rejected = Int(memory.load(5))
    if outcome.kind == .RETURNED:
        return None
    return Optional(Error(outcome.message))


# ── Reports ───────────────────────────────────────────────────────────────────


def _report(
    found: _Search,
    show: Some[def(mut Source) raises -> Bool],
    isolate: Bool,
    label: String,
) raises -> String:
    """Describe a failure and how to run it again."""

    def describe(tape: List[UInt64]) raises {imm show, imm isolate} -> String:
        var memory = Optional[SharedMemory](None)
        if isolate:
            memory = Optional(SharedMemory(Mirror.SIZE))
        var shown = attempt(show, Source(replay=tape.copy()), memory)
        return _indented(StaticString("\n").join(shown.src.notes))

    comptime TOO_LONG = "too large to show or replay by itself"
    var heading = String(label, ":").ascii_ljust(10)
    var out = String(
        "mozz: property failed after ", counted(found.trials, "trial")
    )
    if found.flaky:
        return String(
            out,
            ", then passed on the same value\n  ",
            heading,
            TOO_LONG if found.incomplete else describe(found.original),
            "\n  error:    ",
            _indented(found.flaky),
            "\n  seed:     ",
            found.seed,
            "\n  The property depends on something besides its input.",
        )
    if found.best.src.truncated:
        return String(
            out,
            "\n  ",
            heading,
            TOO_LONG,
            "\n  error:    ",
            _indented(found.best.message),
            "\n  seed:     ",
            found.seed,
        )
    var value = describe(found.best.src.tape)
    out += String("\n  ", heading, value)
    if found.steps > 0 and not found.incomplete:
        var original = describe(found.original)
        if original != value:
            out += String("\n  found as: ", _shortened(original))
    out += String("\n  error:    ", _indented(found.best.message))
    if found.steps > 0:
        out += String(
            "\n  shrunk:   ",
            counted(found.steps, "step"),
            ", ",
            counted(found.runs, "run"),
        )
    out += String("\n  seed:     ", found.seed)
    out += String(
        '\n  replay:   replay="', format_tape(found.best.src.tape), '"'
    )
    return out^


def _indented(text: String) -> String:
    """Align the lines after the first with the report's second column."""
    return text.strip().replace("\n", "\n            ")


def _shortened(text: String) -> String:
    """Cut a long value; the simplified one is what matters."""
    comptime MAX_CHARACTERS = 200
    comptime MAX_LINES = 4
    var out = String()
    var characters = 0
    var lines = 1
    for c in text.codepoint_slices():
        characters += 1
        lines += Int(c == "\n")
        if lines > MAX_LINES:
            var left = text.count("\n") + 1 - MAX_LINES
            return String(out, "\n            ... and ", left, " more")
        if characters > MAX_CHARACTERS:
            return out + "..."
        out += c
    return out^


# ── Remembered failures ───────────────────────────────────────────────────────


def _read_regressions(path: String) raises -> List[List[UInt64]]:
    """Read one tape per line, skipping blank lines and comments."""
    var out = List[List[UInt64]]()
    if not path or not exists(path):
        return out^
    with open(path, "r") as f:
        for line in f.read().splitlines():
            var text = String(line.strip())
            if text and not text.startswith("#"):
                out.append(parse_tape(text))
    return out^


def _add_regression(
    path: String, tape: List[UInt64], known: List[List[UInt64]]
) raises:
    """Append a tape unless it is there already."""
    if not path or tape in known:
        return
    var text: String
    if exists(path):
        with open(path, "r") as f:
            text = f.read()
    else:
        text = "# Failures found by mozz, tested first on every run.\n"
        var dir = dirname(path)
        if dir:
            _mkdir(String(dir))
    with open(path, "w") as f:
        f.write(text, format_tape(tape), "\n")


# ── Looking at strategies ─────────────────────────────────────────────────────


def find[
    S: Strategy
](
    strategy: S,
    condition: Some[def(S.Value) raises -> Bool],
    *,
    trials: Int = 10_000,
    seed: UInt64 = 0,
    max_shrinks: Int = 5_000,
) raises -> S.Value:
    """Return the simplest value that satisfies a condition.

    A value for which `condition` raises does not satisfy it.

    Parameters:
        S: Type of the strategy.

    Args:
        strategy:    Where to look.
        condition:   What to look for.
        trials:      How many values to try.
        seed:        PRNG seed; 0 picks one.
        max_shrinks: Most candidates to run while simplifying.

    Returns:
        The value.

    Raises:
        Error: If no value satisfies it, or whatever the strategy raises.
    """
    var raised = String()

    def trial(
        mut src: Source,
    ) raises {imm strategy, imm condition, mut raised} -> Bool:
        var value = strategy.draw(src)
        try:
            return not condition(value)
        except e:
            var message = String(e)
            if message == REJECTED:
                raise e^
            raised = message^
            return True

    var found = _search(
        trial,
        trials=trials,
        seed=seed,
        max_shrinks=max_shrinks,
        replay="",
        regressions="",
        isolate=False,
    )
    if not found:
        var text = String("mozz: no such value in ", trials, " trials")
        if raised:
            text += String("; the condition raised: ", raised)
        raise Error(text)
    if found.value().best.message != RETURNED_FALSE:
        raise Error(found.value().best.message)
    var src = Source(replay=found.value().best.src.tape.copy())
    return strategy.draw(src)


def sample[
    S: Strategy
](strategy: S, count: Int = 10, *, seed: UInt64 = 0) raises -> List[S.Value]:
    """Generate a few values, to see what a strategy produces.

    Parameters:
        S: Type of the strategy.

    Args:
        strategy: What to generate.
        count:    How many values.
        seed:     PRNG seed; 0 picks one.

    Returns:
        The values.

    Raises:
        Error: If the strategy turns down too many values.
    """
    var out = List[S.Value]()
    var src = Source(Xoshiro256(resolve_seed(seed)))
    var rejected = 0
    while len(out) < count:
        try:
            out.append(strategy.draw(src))
        except e:
            rejected += 1
            if String(e) != REJECTED or rejected > 10 * count + 1_000:
                raise e^
    return out^


def distribution[
    S: Strategy
](
    strategy: S,
    classify: Some[def(S.Value) raises -> String],
    *,
    trials: Int = 1_000,
    seed: UInt64 = 0,
) raises -> String:
    """Count how often each kind of value comes up.

    A property that passes says little if the interesting values are rare.

    ```mojo
    from mozz import distribution, integers, lists

    def main() raises:
        print(distribution(
            lists(integers()),
            lambda (xs: List[Int]) -> String: "empty" if not xs else "not empty",
        ))
    ```

    Parameters:
        S: Type of the strategy.

    Args:
        strategy: What to generate.
        classify: Names the kind of a value.
        trials:   How many values to count.
        seed:     PRNG seed; 0 picks one.

    Returns:
        One line per kind, most common first.

    Raises:
        Error: Whatever the strategy or `classify` raises.
    """
    var counts = Dict[String, Int]()
    for value in sample(strategy, trials, seed=seed):
        var kind = classify(value)
        counts[kind] = counts.get(kind, 0) + 1
    var kinds = List[Tuple[Int, String]]()
    for item in counts.items():
        kinds.append((-item.value, item.key))
    sort(kinds)
    var out = String()
    for kind in kinds:
        var tenths = -kind[0] * 1_000 // max(1, trials)
        var share = String(tenths // 10, ".", tenths % 10, "%")
        out += String(share.ascii_rjust(6), "  ", kind[1], "\n")
    return out^


# ── Generator and minimizer functions ─────────────────────────────────────────


def forall[
    T: ImplicitlyCopyable & Deinitable
](
    prop: Some[def(T) raises -> Bool],
    gen: def(mut Xoshiro256) thin -> T,
    minimize_fn: def(T) thin -> List[T],
    trials: Int = 1_000,
    seed: UInt64 = 0,
) raises:
    """Test a property with your own generator and minimizer.

    This is the 0.2 form. `forall[T](prop)` and strategies need neither
    function.

    Parameters:
        T: Type of the generated value.

    Args:
        prop:        The property. Returning `False` or raising is a failure.
        gen:         Generates a value.
        minimize_fn: Lists simpler forms of a value, best first. It is called
            again on the first one that still fails.
        trials:      How many values to test.
        seed:        PRNG seed; 0 picks one, which a failure report shows.

    Raises:
        Error: If the property fails, with the simplest failing value.
    """
    var used = resolve_seed(seed)
    var rng = Xoshiro256(used)
    for i in range(trials):
        var value = gen(rng)
        var error = _failure(prop, value)
        if not error or error.value() == REJECTED:
            continue
        var original = value
        var steps = 0
        var improved = True
        while improved and steps < 10_000:
            improved = False
            for candidate in minimize_fn(value):
                var next = _failure(prop, candidate)
                if next and next.value() != REJECTED:
                    value = candidate
                    error = next^
                    steps += 1
                    improved = True
                    break
        var out = String(
            "mozz: property failed after ", counted(i + 1, "trial")
        )
        out += String("\n  value:    ", show_value(value))
        if steps > 0:
            out += String("\n  found as: ", _shortened(show_value(original)))
        out += String("\n  error:    ", _indented(error.value()))
        if steps > 0:
            out += String("\n  shrunk:   ", counted(steps, "step"))
        raise Error(out, "\n  seed:     ", used)


@always_inline
def _failure[
    T: Movable & Deinitable
](prop: Some[def(T) raises -> Bool], value: T) -> Optional[String]:
    """Return the error if `prop` fails on `value`."""
    try:
        if prop(value):
            return None
        return String(RETURNED_FALSE)
    except e:
        return String(e)


# ── Raw bytes ─────────────────────────────────────────────────────────────────


def forall_bytes(
    prop: Some[def(List[UInt8]) raises -> Bool],
    max_len: Int = 1_024,
    trials: Int = 1_000,
    seed: UInt64 = 0,
) raises:
    """Test a property on uniformly random bytes, as fast as possible.

    For inputs that have structure, `fuzz` with a few valid seeds gets much
    further than random bytes.

    Args:
        prop:    The property. Returning `False` or raising is a failure.
        max_len: Longest input, in bytes.
        trials:  How many inputs to test.
        seed:    PRNG seed; 0 picks one, which a failure report shows.

    Raises:
        Error: If the property fails, with the shortest failing input in hex.
    """
    var used = resolve_seed(seed)
    var rng = Xoshiro256(used)
    var data = List[UInt8](capacity=max_len)
    for i in range(trials):
        var length = Int(rng.next_below(UInt64(max_len + 1)))
        data.resize(unsafe_uninit_length=length)
        rng.fill(data)
        var error = _failure(prop, data)
        if not error or error.value() == REJECTED:
            continue

        def fails(candidate: List[UInt8]) raises {imm prop} -> Bool:
            var next = _failure(prop, candidate)
            return Bool(next) and next.value() != REJECTED

        var minimal = ddmin(data, fails, max_checks=100_000)
        var last = _failure(prop, minimal)
        raise Error(
            "mozz: forall_bytes failed after ",
            counted(i + 1, "trial"),
            "\n  value:    ",
            _hex(minimal),
            " (",
            len(minimal),
            " bytes, found as ",
            length,
            ")\n  error:    ",
            _indented(last.value() if last else error.value()),
            "\n  seed:     ",
            used,
        )


def _hex(data: List[UInt8]) -> String:
    """Encode `data` as a lowercase hex string.

    Args:
        data: Bytes to encode.

    Returns:
        Hex string, e.g. `"0a1bff"`.
    """
    comptime HEX = "0123456789abcdef"
    var out = String(capacity_bytes=len(data) * 2)
    for b in data:
        out += HEX[byte=Int(b >> 4)]
        out += HEX[byte=Int(b & 0xF)]
    return out^


def forall_bytes(
    prop: def(List[UInt8]) raises thin -> Bool,
    max_len: Int = 1_024,
    trials: Int = 1_000,
    seed: UInt64 = 0,
) raises:
    """Test a function held in a variable; see the other overload.

    Args:
        prop:    The property.
        max_len: Longest input, in bytes.
        trials:  How many inputs to test.
        seed:    PRNG seed; 0 picks one.

    Raises:
        Error: If the property fails, with the shortest failing input in hex.
    """

    def call(data: List[UInt8]) raises {var prop} -> Bool:
        return prop(data)

    forall_bytes(call, max_len, trials, seed)
