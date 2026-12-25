"""Tests for model-based testing of code with state."""

from std.os import abort
from std.testing import TestSuite, assert_equal, assert_raises, assert_true

from mozz import Source, StateMachine, assume, integers, run_state_machine


struct RingBuffer(Movable):
    """A queue of capacity 4. ``buggy`` forgets to wrap when reading."""

    var slots: List[Int]
    var head: Int
    var count: Int
    var buggy: Bool

    def __init__(out self, buggy: Bool):
        self.slots = [0, 0, 0, 0]
        self.head = 0
        self.count = 0
        self.buggy = buggy

    def push(mut self, item: Int):
        self.slots[(self.head + self.count) % 4] = item
        self.count += 1

    def pop(mut self) -> Int:
        var item = self.slots[self.head]
        self.head += 1
        if self.buggy:
            self.head %= 5
            if self.head == 4:
                self.head = 3
        else:
            self.head %= 4
        self.count -= 1
        return item


struct QueueMachine[buggy: Bool, aborts: Bool = False](StateMachine):
    var real: RingBuffer
    var model: List[Int]

    def __init__(out self):
        self.real = RingBuffer(Self.buggy)
        self.model = []

    def step(mut self, mut src: Source) raises:
        if src.choose(1) == 0:
            assume(len(self.model) < 4)
            var item = src.draw(integers(0, 9))
            src.note("push(", item, ")")
            self.real.push(item)
            self.model.append(item)
        else:
            assume(len(self.model) > 0)
            src.note("pop()")
            var got = self.real.pop()
            var want = self.model.pop(0)
            if got != want:
                comptime if Self.aborts:
                    abort("queue out of order")
                raise Error("pop returned ", got, ", expected ", want)

    def check(self) raises:
        if self.real.count != len(self.model):
            raise Error("wrong count")


def test_correct_queue_passes() raises:
    run_state_machine[QueueMachine[False]](trials=500, seed=1)


def _failure(
    isolate: Bool, seed: UInt64, max_shrinks: Int = 5_000
) raises -> String:
    try:
        run_state_machine[QueueMachine[True]](
            seed=seed, isolate=isolate, max_shrinks=max_shrinks
        )
    except e:
        return String(e)
    raise Error("expected a failure")


def test_shortest_failing_sequence() raises:
    """The bug needs the head to pass the end: five pushes and five pops."""
    for seed in range(1, 5):
        var report = _failure(False, UInt64(seed))
        assert_true("steps:    push(0)\n" in report, report)
        var steps = report.split("found as")[0]
        assert_true(steps.count("push(") == 5, report)
        assert_true(steps.count("pop()") == 5, report)
        assert_true("push(1)" in steps, report)
        assert_true("error:    pop returned " in report, report)


def test_isolation_gives_the_same_steps() raises:
    # Few runs, because each one forks.
    assert_equal(_failure(True, 1, 100), _failure(False, 1, 100))


def test_abort_in_a_step() raises:
    with assert_raises(contains="queue out of order"):
        run_state_machine[QueueMachine[True, aborts=True]](
            seed=1, isolate=True, max_shrinks=200
        )


def test_replay() raises:
    var tape = _failure(False, 1).split('replay="')[1].split('"')[0]
    with assert_raises(contains="pop returned"):
        run_state_machine[QueueMachine[True]](replay=String(tape))
    run_state_machine[QueueMachine[False]](replay=String(tape))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
