"""Where generated values get their randomness, and how it is replayed.

A generator asks a `Source` for bounded integers and builds a value from
them. While a property passes, the numbers come straight from the PRNG. Once
it fails, the same trial is repeated with every number written down. That
recording is the *tape*: the generator turns the same tape into the same value.

Shrinking edits the tape and runs the generator again. A smaller tape makes a
simpler value, whatever `map`, `filter` or custom code sits in between, and
the result can only be something the generator could have produced.
"""

from std.bit import count_leading_zeros

from .isolate import SharedMemory
from .rng import Xoshiro256
from .strategy import Strategy


comptime REJECTED = "mozz: trial rejected"
"""Message of the error that `assume` and exhausted filters raise."""


def assume(condition: Bool) raises:
    """Skip this trial unless `condition` holds.

    A skipped trial counts neither as a pass nor as a failure. If nearly every
    trial is skipped, `forall` says so instead of passing quietly; build the
    values you need with a strategy in that case.

    Args:
        condition: What the trial takes for granted.

    Raises:
        Error: A marker that `forall` recognizes.
    """
    if not condition:
        raise Error(REJECTED)


struct TapeSpan(ImplicitlyCopyable):
    """The part of a tape that one list element, character or field used."""

    var start: Int
    """Index of its first number."""
    var end: Int
    """Index past its last number."""
    var depth: Int
    """How many spans enclose it."""

    def __init__(out self, start: Int, end: Int, depth: Int):
        """Create a span.

        Args:
            start: Index of its first number.
            end:   Index past its last number.
            depth: How many spans enclose it.
        """
        self.start = start
        self.end = end
        self.depth = depth


struct _Mode(Equatable, ImplicitlyCopyable):
    var _value: Int

    comptime LIVE = Self(0)
    comptime RECORD = Self(1)
    comptime REPLAY = Self(2)

    def __init__(out self, value: Int):
        self._value = value


struct Mirror(ImplicitlyCopyable):
    """A copy of the tape and notes in shared memory.

    Lets the parent read what a child had drawn when the child aborted.
    Layout, in words: tape length, span count, note bytes, whether numbers
    were left out; then the three areas.
    """

    comptime MAX_DRAWS = 1 << 20
    """Numbers kept. Memory that is not written to costs nothing."""
    comptime MAX_SPANS = 1 << 20
    """Spans kept."""
    comptime MAX_NOTES = 1 << 18
    """Bytes of notes kept."""
    comptime SIZE = 64 + 8 * (
        Self.MAX_DRAWS + 3 * Self.MAX_SPANS
    ) + Self.MAX_NOTES
    """Shared memory needed, in bytes."""
    comptime _DRAWS = 8
    comptime _SPANS = Self._DRAWS + Self.MAX_DRAWS
    comptime _NOTES = 8 * (Self._SPANS + 3 * Self.MAX_SPANS)

    var memory: Pointer[SharedMemory, ImmUntrackedOrigin]
    """The memory; the caller keeps it alive."""

    def __init__(out self, memory: SharedMemory):
        """Attach to `memory` and clear it.

        Args:
            memory: At least `SIZE` bytes.
        """
        self.memory = Pointer(to=memory).unsafe_origin_cast[
            ImmUntrackedOrigin
        ]()
        for word in range(4):
            memory.store(word, 0)

    def put_draw(self, index: Int, value: UInt64):
        """Record one number.

        Args:
            index: Position on the tape.
            value: The number.
        """
        if index < Self.MAX_DRAWS:
            self.memory[].store(Self._DRAWS + index, value)
            self.memory[].store(0, UInt64(index + 1))
        else:
            self.memory[].store(3, 1)

    def put_span(self, index: Int, span: TapeSpan):
        """Record one span.

        Args:
            index: Position in the span list.
            span:  The span.
        """
        if index < Self.MAX_SPANS:
            var at = Self._SPANS + 3 * index
            self.memory[].store(at, UInt64(span.start))
            self.memory[].store(at + 1, UInt64(span.end))
            self.memory[].store(at + 2, UInt64(span.depth))
            self.memory[].store(
                1, max(self.memory[].load(1), UInt64(index + 1))
            )

    def truncate(self, draws: Int, spans: Int):
        """Forget numbers and spans past the given counts.

        Args:
            draws: Numbers to keep.
            spans: Spans to keep.
        """
        if draws <= Self.MAX_DRAWS:
            self.memory[].store(3, 0)
        self.memory[].store(0, UInt64(min(draws, Self.MAX_DRAWS)))
        self.memory[].store(1, UInt64(min(spans, Self.MAX_SPANS)))

    def put_note(self, text: String):
        """Append one line of notes.

        Args:
            text: The line.
        """
        var used = Int(self.memory[].load(2))
        var bytes = String(text, "\n").as_bytes()
        if used + len(bytes) <= Self.MAX_NOTES:
            self.memory[].write(Self._NOTES + used, bytes)
            self.memory[].store(2, UInt64(used + len(bytes)))

    def read_into(self, mut src: Source):
        """Fill `src` with everything recorded.

        Args:
            src: Receives the tape, spans and notes.
        """
        ref memory = self.memory[]
        src.truncated = memory.load(3) != 0
        src.tape.clear()
        for i in range(Int(memory.load(0))):
            src.tape.append(memory.load(Self._DRAWS + i))
        src.spans.clear()
        for i in range(Int(memory.load(1))):
            var at = Self._SPANS + 3 * i
            src.spans.append(
                TapeSpan(
                    min(Int(memory.load(at)), len(src.tape)),
                    min(Int(memory.load(at + 1)), len(src.tape)),
                    Int(memory.load(at + 2)),
                )
            )
        src.notes.clear()
        var text = String(
            from_utf8_lossy=memory.read(Self._NOTES, Int(memory.load(2)))
        )
        for line in text.splitlines():
            src.notes.append(String(line))


struct Source(Movable):
    """The stream of numbers a generator builds a value from.

    Custom generators usually draw through a strategy:

    ```mojo
    from mozz import Source, from_function, integers

    def ordered_pair(mut src: Source) raises -> Tuple[Int, Int]:
        var low = src.draw(integers(0, 100))
        return (low, src.draw(integers(low, 100)))
    ```
    """

    var rng: Xoshiro256
    """Generator behind live and recorded draws."""
    var tape: List[UInt64]
    """Every number drawn, when recording or replaying."""
    var spans: List[TapeSpan]
    """Which part of the tape each piece of the value used."""
    var notes: List[String]
    """Lines added by `note`."""
    var truncated: Bool
    """Whether `tape` is incomplete, because the trial ran in a child and drew
    more than `Mirror` holds. Replaying it gives another value."""
    var _mode: _Mode
    var _input: List[UInt64]
    var _at: Int
    var _depth: Int
    var _noting: Bool
    var _mirror: Optional[Mirror]
    var _random_tail: Bool

    def __init__(out self, rng: Xoshiro256, *, record: Bool = False):
        """Draw from a PRNG.

        Args:
            rng:    Generator to draw from.
            record: Whether to keep a tape.
        """
        self.rng = rng
        self.tape = List[UInt64]()
        self.spans = List[TapeSpan]()
        self.notes = List[String]()
        self.truncated = False
        self._mode = _Mode.RECORD if record else _Mode.LIVE
        self._input = List[UInt64]()
        self._at = 0
        self._depth = 0
        self._noting = record
        self._mirror = None
        self._random_tail = False

    def __init__(out self, *, var replay: List[UInt64]):
        """Replay a tape.

        Numbers past the end read as 0 and numbers out of range are clamped,
        so any tape produces a value. `self.tape` holds what was actually
        used.

        Args:
            replay: The tape to read from.
        """
        self = Self(Xoshiro256(1), record=True)
        self._mode = _Mode.REPLAY
        self._input = replay^

    @doc_hidden
    def __init__(out self, *, var replay: List[UInt64], then: Xoshiro256):
        """Replay a tape and continue with random numbers after its end."""
        self = Self(replay=replay^)
        self.rng = then
        self._random_tail = True

    # ── Drawing ───────────────────────────────────────────────────────────────

    @always_inline
    def choose(mut self, limit: UInt64) -> UInt64:
        """Draw a number from 0 to `limit`, both included.

        Shrinking lowers it, so give the simplest outcome the lowest number.

        Args:
            limit: Largest result.

        Returns:
            A uniformly random number while testing.
        """
        if self._mode == _Mode.LIVE:
            return self._random(limit)
        return self._kept(limit, None)

    @always_inline
    def choose_near(mut self, limit: UInt64) -> UInt64:
        """Draw like `choose`, but favor small numbers and both ends.

        Args:
            limit: Largest result.

        Returns:
            A number from 0 to `limit`.
        """
        if self._mode == _Mode.LIVE:
            return self._biased(limit)
        if self._mode == _Mode.RECORD:
            return self._kept(limit, self._biased(limit))
        return self._kept(limit, None)

    @always_inline
    def _random(mut self, limit: UInt64) -> UInt64:
        if limit == UInt64.max:
            return self.rng.next_u64()
        return self.rng.next_below(limit + 1)

    @always_inline
    def _biased(mut self, limit: UInt64) -> UInt64:
        if limit < 16:
            return self._random(limit)
        var bits = self.rng.next_u64()
        var kind = bits & 15
        if kind == 0:
            return limit - min(limit, (bits >> 4) & 1)
        if kind <= 7:
            # A random bit width makes every order of magnitude likely.
            var width = 64 - UInt64(count_leading_zeros(limit))
            var keep = (bits >> 8) % (width + 1)
            if keep == 0:
                return 0
            return min(limit, self.rng.next_u64() >> (64 - keep))
        return self._random(limit)

    @no_inline
    def _kept(mut self, limit: UInt64, live: Optional[UInt64]) -> UInt64:
        """Take the next number in a recording or replaying mode."""
        var value: UInt64
        if self._mode == _Mode.REPLAY:
            value = 0
            if self._at < len(self._input):
                value = min(self._input[self._at], limit)
            elif self._random_tail:
                value = self._biased(limit)
            self._at += 1
        elif live:
            value = live.value()
        else:
            value = self._random(limit)
        self.tape.append(value)
        if self._mirror:
            self._mirror.value().put_draw(len(self.tape) - 1, value)
        return value

    def draw[S: Strategy](mut self, strategy: S) raises -> S.Value:
        """Draw a value from a strategy.

        Parameters:
            S: Type of the strategy.

        Args:
            strategy: What to draw.

        Returns:
            A value.

        Raises:
            Error: If the strategy rejects the trial.
        """
        self.begin()
        try:
            var value = strategy.draw(self)
            self.end()
            return value^
        except e:
            self.end()
            raise e^

    # ── Collections ───────────────────────────────────────────────────────────

    def choose_length(mut self, low: Int, high: Int) -> Int:
        """Pick how many elements to generate, before generating them.

        The choice itself is not taped. Pass it to `more`, which tapes a
        yes-or-no answer per element so that shrinking can drop any of them.

        Args:
            low:  Fewest elements.
            high: Most elements.

        Returns:
            A length, or -1 when replaying.
        """
        if self._mode == _Mode.REPLAY:
            return -1
        if low >= high:
            return low
        var kind = self.rng.next_u64() & 15
        if kind == 0:
            return low
        if kind == 1:
            return high
        # Mostly short: long values are slower and find little more.
        var typical = high if kind < 4 else min(high, low + 8)
        return low + Int(self.rng.next_below(UInt64(typical - low + 1)))

    @always_inline
    def more(mut self, length: Int, have: Int, low: Int, high: Int) -> Bool:
        """Whether to generate another element.

        Args:
            length: Result of `choose_length`.
            have:   Elements generated so far.
            low:    Fewest elements.
            high:   Most elements.

        Returns:
            `True` to generate one more.
        """
        if have < low:
            return True
        if have >= high:
            return False
        if self._mode == _Mode.LIVE:
            return have < length
        return self._kept(1, UInt64(Int(have < length))) == 1

    # ── Structure ─────────────────────────────────────────────────────────────

    @always_inline
    def begin(mut self):
        """Start a part of the value that shrinking may drop or simplify as a
        whole. Pair with `end`."""
        if self._mode != _Mode.LIVE:
            self._begin()

    @always_inline
    def end(mut self):
        """Finish the part started by the last open `begin`."""
        if self._mode != _Mode.LIVE:
            self._end()

    @no_inline
    def _begin(mut self):
        self.spans.append(TapeSpan(len(self.tape), -1, self._depth))
        if self._mirror:
            var i = len(self.spans) - 1
            self._mirror.value().put_span(i, self.spans[i])
        self._depth += 1

    @no_inline
    def _end(mut self):
        self._depth -= 1
        var i = len(self.spans) - 1
        while i >= 0 and self.spans[i].end >= 0:
            i -= 1
        if i < 0:
            return
        self.spans[i].end = len(self.tape)
        if self._mirror:
            self._mirror.value().put_span(i, self.spans[i])

    def _close_spans(mut self):
        """End the spans that an error or abort left open."""
        for i in range(len(self.spans)):
            if self.spans[i].end < 0:
                self.spans[i].end = len(self.tape)

    def checkpoint(self) -> Tuple[Int, Int]:
        """Remember the current position, for `forget_since`.

        Returns:
            An opaque position.
        """
        return (len(self.tape), len(self.spans))

    def forget_since(mut self, checkpoint: Tuple[Int, Int]):
        """Drop what was recorded since `checkpoint`, such as a value that a
        filter turned down.

        Args:
            checkpoint: Result of `checkpoint`.
        """
        if self._mode != _Mode.LIVE:
            self.tape.shrink(checkpoint[0])
            self.spans.shrink(checkpoint[1])
            if self._mirror:
                self._mirror.value().truncate(checkpoint[0], checkpoint[1])

    # ── Notes ─────────────────────────────────────────────────────────────────

    def note[*Ts: Writable](mut self, *parts: *Ts):
        """Add a line to the failure report.

        Ordinary trials skip it without formatting anything, so it is cheap to
        call often.

        Parameters:
            Ts: Types of the parts.

        Args:
            parts: Values written one after the other.
        """
        if not self._noting:
            return
        var line = String()
        comptime for i in range(Ts.length):
            line.write(parts[i])
        self.notes.append(line)
        if self._mirror:
            self._mirror.value().put_note(line)

    def mirror_to(mut self, mirror: Mirror):
        """Also write everything to shared memory from now on.

        Args:
            mirror: Where to.
        """
        self._mirror = mirror


def format_tape(tape: List[UInt64]) -> String:
    """Write a tape as text for a report or a file.

    Args:
        tape: Numbers to write.

    Returns:
        Hexadecimal numbers joined by dots; `-` for an empty tape.
    """
    if len(tape) == 0:
        return "-"
    var out = String()
    for i in range(len(tape)):
        if i > 0:
            out += "."
        out += hex(tape[i], prefix="")
    return out^


def parse_tape(text: String) raises -> List[UInt64]:
    """Read a tape written by `format_tape`.

    Args:
        text: The text.

    Returns:
        The tape.

    Raises:
        Error: If the text is not a tape.
    """
    var out = List[UInt64]()
    var trimmed = String(text.strip())
    if trimmed == "-":
        return out^
    var value: UInt64 = 0
    var digits = 0
    for b in String(trimmed, ".").as_bytes():
        var digit: Int
        if b == 0x2E:
            if digits == 0:
                raise Error("mozz: not a replay string: ", text)
            out.append(value)
            value = 0
            digits = 0
            continue
        elif b >= 0x30 and b <= 0x39:
            digit = Int(b) - 0x30
        elif b >= 0x61 and b <= 0x66:
            digit = Int(b) - 0x61 + 10
        else:
            raise Error("mozz: not a replay string: ", text)
        value = (value << 4) | UInt64(digit)
        digits += 1
        if digits > 16:
            raise Error("mozz: not a replay string: ", text)
    return out^
