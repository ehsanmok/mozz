"""Finds the simplest tape that still makes a property fail.

Shrinking never looks at the value. It edits the tape (see `mozz.source`),
runs the generator and the property again, and keeps the edit if the same
failure comes back from a simpler tape. A tape is simpler if it is shorter, or
equally long with a lower first difference.
"""

from std.collections import Set
from std.time import perf_counter_ns

from .isolate import OutcomeKind, SharedMemory, _ends_with_mojo, run_isolated
from .rng import Xoshiro256, _mix64
from .source import REJECTED, Mirror, Source, TapeSpan


comptime RETURNED_FALSE = "the property returned False"
"""Failure message of a property that returned `False`."""

comptime _TIME_LIMIT_NS = 20_000_000_000


struct Attempt(Movable):
    """One run of a trial and what it recorded."""

    var failed: Bool
    """Whether the property failed."""
    var rejected: Bool
    """Whether the trial was skipped by `assume` or a filter."""
    var kind: OutcomeKind
    """How it failed."""
    var message: String
    """The error text."""
    var src: Source
    """The source after the run, with its tape and notes."""

    @doc_hidden
    def __init__(out self, var src: Source):
        self.failed = False
        self.rejected = False
        self.kind = .RETURNED
        self.message = ""
        self.src = src^

    @doc_hidden
    def fail(mut self, kind: OutcomeKind, var message: String):
        self.rejected = kind == OutcomeKind.RAISED and message == REJECTED
        self.failed = not self.rejected
        self.kind = kind
        self.message = message^

    def key(self) -> UInt64:
        """Identify the failure, so shrinking does not wander to another one.

        Returns:
            A hash of the kind and the part of the message that does not
            depend on the value. A source location counts, because two failed
            bounds checks in one file are two failures.
        """
        var start = 0
        for prefix in ["ABORT: ", "At: "]:
            if self.message.startswith(prefix):
                start = prefix.byte_length()
        var h: UInt64 = 0xCBF29CE484222325 ^ UInt64(self.kind._value)
        var in_number = False
        var in_location = False
        var bytes = self.message.as_bytes()
        for i in range(start, len(bytes)):
            var b = bytes[i]
            # Quoted text and what follows ": " usually show the value.
            if b == 0x27 or b == 0x22 or b == 0x60 or b == 0x0A:
                break
            var digit = b >= 0x30 and b <= 0x39
            if b == 0x3A:
                if i + 1 < len(bytes) and bytes[i + 1] == 0x20:
                    if not in_location:
                        break
                    in_location = False
                in_location = in_location or _ends_with_mojo(bytes, i)
            elif in_location and digit:
                h = (h ^ UInt64(b)) * 0x100000001B3
                continue
            else:
                in_location = False
            digit = digit or (b == 0x2D and not in_number)
            if digit and in_number:
                continue
            in_number = digit
            h = (h ^ UInt64(0x23 if digit else b)) * 0x100000001B3
        return h


def attempt(
    trial: Some[def(mut Source) raises -> Bool],
    var src: Source,
    memory: Optional[SharedMemory],
) raises -> Attempt:
    """Run a trial once.

    Args:
        trial:  Draws a value and tests it.
        src:    Where the trial takes its choices from.
        memory: Shared memory of `Mirror.SIZE` bytes to run the trial in a
            forked child, or `None` to run it here.

    Returns:
        What happened.

    Raises:
        Error: If a child process cannot be created.
    """
    var result = Attempt(src^)
    if not memory:
        try:
            if not trial(result.src):
                result.fail(.RAISED, RETURNED_FALSE)
        except e:
            result.fail(.RAISED, String(e))
        result.src._close_spans()
        return result^

    var mirror = Mirror(memory.value())
    result.src.mirror_to(mirror)
    ref child_src = result.src

    def body() raises {imm trial, mut child_src}:
        if not trial(child_src):
            raise Error(RETURNED_FALSE)

    var outcome = run_isolated(body)
    mirror.read_into(result.src)
    result.src._close_spans()
    if outcome.kind != OutcomeKind.RETURNED:
        result.fail(outcome.kind, outcome.message)
    return result^


struct Shrinker(Movable):
    """Holds the best failure so far and tries to improve on it."""

    var best: Attempt
    """The simplest failing attempt found."""
    var steps: Int
    """How many improvements were made."""
    var runs: Int
    """How many candidates were run."""
    var _key: UInt64
    var _seen: Set[UInt64]
    var _max_runs: Int
    var _deadline: Int
    var _memory: Optional[SharedMemory]

    @doc_hidden
    def __init__(
        out self,
        var first: Attempt,
        max_runs: Int,
        var memory: Optional[SharedMemory],
    ):
        self._key = first.key()
        self.best = first^
        self.steps = 0
        self.runs = 0
        self._seen = Set[UInt64]()
        self._max_runs = max_runs
        self._deadline = Int(perf_counter_ns()) + _TIME_LIMIT_NS
        self._memory = memory^

    def run(mut self, trial: Some[def(mut Source) raises -> Bool]) raises:
        """Improve `best` until nothing helps or the budget is spent.

        Args:
            trial: The failing trial.

        Raises:
            Error: If a child process cannot be created.
        """
        if self.best.src.truncated:
            # The recorded part may do without the rest.
            _ = self._judge(trial, Source(replay=self.best.src.tape.copy()))
        while not self._spent():
            var before = self.steps
            self._drop_regions(trial)
            self._drop_numbers(trial)
            self._zero_regions(trial)
            self._lower_numbers(trial)
            self._lower_together(trial)
            self._move_between(trial)
            self._lower_and_drop(trial)
            self._sort_regions(trial)
            if self.steps == before:
                self._redraw(trial)
            if self.steps == before:
                return

    def _spent(self) -> Bool:
        return (
            self.runs >= self._max_runs
            or Int(perf_counter_ns()) > self._deadline
        )

    def _try(
        mut self,
        trial: Some[def(mut Source) raises -> Bool],
        var tape: List[UInt64],
    ) raises -> Bool:
        """Run a candidate and adopt it if it is a simpler form of the same
        failure."""
        if not _simpler(tape, self.best.src.tape) or self._spent():
            return False
        var hash = UInt64(len(tape))
        for number in tape:
            hash = _mix64[1](hash ^ number)
        if hash in self._seen:
            return False
        self._seen.add(hash)
        return self._judge(trial, Source(replay=tape^))

    def _judge(
        mut self,
        trial: Some[def(mut Source) raises -> Bool],
        var src: Source,
    ) raises -> Bool:
        """Run a candidate and adopt it if it is an improvement."""
        self.runs += 1
        var candidate = attempt(trial, src^, self._memory)
        if (
            not candidate.failed
            or candidate.key() != self._key
            or candidate.src.truncated
            or not (
                self.best.src.truncated
                or _simpler(candidate.src.tape, self.best.src.tape)
            )
        ):
            return False
        self.best = candidate^
        self.steps += 1
        return True

    # ── Making the tape shorter ───────────────────────────────────────────────

    def _drop_regions(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Remove runs of neighboring regions, long runs first."""
        var count = 32
        while count > 0:
            var i = 0
            while i < len(self.best.src.spans) and not self._spent():
                var end = self._run_end(i, count)
                if end > self.best.src.spans[i].start and self._try(
                    trial, self._without(self.best.src.spans[i].start, end)
                ):
                    continue
                i += 1
            count //= 2

    def _run_end(self, first: Int, count: Int) -> Int:
        """Find where `count` regions side by side end; -1 if there are
        fewer."""
        ref spans = self.best.src.spans
        var end = spans[first].end
        var left = count - 1
        var i = first + 1
        while left > 0:
            while i < len(spans) and spans[i].depth > spans[first].depth:
                i += 1
            if (
                i == len(spans)
                or spans[i].depth < spans[first].depth
                or spans[i].start != end
            ):
                return -1
            end = spans[i].end
            left -= 1
            i += 1
        return end

    def _drop_numbers(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Remove short runs of numbers, for generators that mark no regions."""
        for count in [8, 4, 2, 1]:
            var i = len(self.best.src.tape) - count
            while i >= 0 and not self._spent():
                _ = self._try(trial, self._without(i, i + count))
                i = min(i, len(self.best.src.tape) - count + 1) - 1

    def _without(self, start: Int, end: Int) -> List[UInt64]:
        ref tape = self.best.src.tape
        var out = List[UInt64](capacity=len(tape))
        out.extend(tape[:start])
        out.extend(tape[min(end, len(tape)) :])
        return out^

    # ── Making numbers smaller ────────────────────────────────────────────────

    def _zero_regions(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Replace whole regions by the simplest value they can hold."""
        var i = 0
        while i < len(self.best.src.spans) and not self._spent():
            var span = self.best.src.spans[i]
            var candidate = self.best.src.tape.copy()
            for at in range(span.start, min(span.end, len(candidate))):
                candidate[at] = 0
            _ = self._try(trial, candidate^)
            i += 1

    def _lower_numbers(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Find the lowest value of each number on its own."""
        var i = 0
        while i < len(self.best.src.tape) and not self._spent():
            self._lower(trial, [i])
            i += 1

    def _lower_together(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Lower equal numbers in step, for failures that need them equal."""
        var i = 0
        while i < len(self.best.src.tape) and not self._spent():
            ref tape = self.best.src.tape
            var same = List[Int]()
            if tape[i] > 0:
                for j in range(i, len(tape)):
                    if tape[j] == tape[i]:
                        same.append(j)
            if len(same) > 1:
                self._lower(trial, same)
            # Not all of them may matter, so also try pairs.
            if len(same) > 2:
                for j in same[1 : min(len(same), 12)]:
                    self._lower(trial, [i, j])
            i += 1

    def _lower(
        mut self,
        trial: Some[def(mut Source) raises -> Bool],
        places: List[Int],
    ) raises:
        """Search for the lowest value that fits all of `places`."""

        def attempt_value(
            mut self_: Shrinker, value: UInt64
        ) raises {imm trial, imm places} -> Bool:
            var candidate = self_.best.src.tape.copy()
            for at in places:
                if at < len(candidate):
                    candidate[at] = value
            return self_._try(trial, candidate^)

        def current(self_: Shrinker) {imm places} -> UInt64:
            ref tape = self_.best.src.tape
            return tape[places[0]] if places[0] < len(tape) else 0

        if current(self) == 0 or attempt_value(self, 0):
            return
        # The failure usually starts at some value and holds above it.
        var low: UInt64 = 0
        while True:
            var high = current(self)
            if high <= low + 1:
                break
            var middle = low + (high - low) // 2
            if not attempt_value(self, middle):
                low = middle
        # Or it may depend on a few bits, so clear the others from the top.
        for bit in range(63, -1, -1):
            var mask = UInt64(1) << UInt64(bit)
            if current(self) & mask != 0:
                _ = attempt_value(self, current(self) & ~mask)
        # It may also need a certain parity or multiple, which bisection
        # misses. Walk down in small steps, speeding up while that works.
        for step in range(UInt64(1), UInt64(9)):
            var size = step
            while size <= current(self) and attempt_value(
                self, current(self) - size
            ):
                size *= 2

    def _move_between(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Take from one number and give to a later one, for failures that
        depend on a sum."""
        var i = 0
        while i < len(self.best.src.tape) and not self._spent():
            for j in range(i + 1, i + 6):
                if self._spent():
                    return
                if j >= len(self.best.src.tape) or self.best.src.tape[i] == 0:
                    break
                var amount = self.best.src.tape[i]
                while amount > 0:
                    var candidate = self.best.src.tape.copy()
                    if (
                        j >= len(candidate)
                        or candidate[i] < amount
                        or candidate[j] > UInt64.max - amount
                    ):
                        break
                    candidate[i] -= amount
                    candidate[j] += amount
                    if not self._try(trial, candidate^):
                        amount //= 2
            self._borrow(trial, i)
            i += 1

    def _borrow(
        mut self, trial: Some[def(mut Source) raises -> Bool], i: Int
    ) raises:
        """Lower number `i` and make up for it with the largest possible next
        one, for values built from several numbers, such as high and low
        words."""
        for halve in [True, False]:
            ref tape = self.best.src.tape
            if i + 1 >= len(tape) or tape[i] == 0:
                return
            var candidate = tape.copy()
            candidate[i] = tape[i] // 2 if halve else tape[i] - 1
            candidate[i + 1] = UInt64.max
            _ = self._try(trial, candidate^)

    def _lower_and_drop(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Lower a number by one and remove a later region, for generators
        that draw a count first."""
        var i = 0
        while i < len(self.best.src.tape) and not self._spent():
            var tried = 0
            var s = 0
            while s < len(self.best.src.spans) and tried < 8:
                var span = self.best.src.spans[s]
                s += 1
                if i >= len(self.best.src.tape) or self.best.src.tape[i] == 0:
                    break
                if span.start <= i or span.end == span.start:
                    continue
                tried += 1
                var candidate = self._without(span.start, span.end)
                candidate[i] -= 1
                _ = self._try(trial, candidate^)
            i += 1

    def _sort_regions(
        mut self, trial: Some[def(mut Source) raises -> Bool]
    ) raises:
        """Swap neighboring regions so that the simpler one comes first."""
        var i = 0
        while i < len(self.best.src.spans) and not self._spent():
            var first = self.best.src.spans[i]
            var end = self._run_end(i, 2)
            i += 1
            if end <= first.end or first.end == first.start:
                continue
            ref tape = self.best.src.tape
            var candidate = List[UInt64](tape[: first.start])
            candidate.extend(tape[first.end : end])
            candidate.extend(tape[first.start : first.end])
            candidate.extend(tape[end:])
            if self._try(trial, candidate^):
                i = max(0, i - 2)

    # ── Making other choices ──────────────────────────────────────────────────

    def _redraw(mut self, trial: Some[def(mut Source) raises -> Bool]) raises:
        """Lower a small number and draw everything after it again.

        Small numbers often pick one of several alternatives. What follows
        then means something else, so the old numbers are no use.
        """
        comptime TAILS = 8
        var rng = Xoshiro256(self._key | 1)
        var limit = self.runs + 1_000
        var i = 0
        while i < len(self.best.src.tape) and not self._spent():
            if self.best.src.tape[i] <= 16:
                for lower in range(self.best.src.tape[i]):
                    var prefix = List[UInt64](self.best.src.tape[:i])
                    prefix.append(lower)
                    for _ in range(TAILS):
                        if self._spent() or self.runs >= limit:
                            return
                        var src = Source(replay=prefix.copy(), then=rng)
                        _ = rng.next_u64()
                        if self._judge(trial, src^):
                            return
            i += 1


def _simpler(a: List[UInt64], b: List[UInt64]) -> Bool:
    """Compare tapes by length, then by the first number that differs."""
    if len(a) != len(b):
        return len(a) < len(b)
    for i in range(len(a)):
        if a[i] != b[i]:
            return a[i] < b[i]
    return False
