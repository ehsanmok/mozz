---
title: 7. Stateful testing
section: Tutorial
order: 7
summary: Test a data structure by running random operations against a simple model of it.
---

# 7. Stateful testing

Some bugs need a sequence. Insert, delete, insert again, and the third call fails because of the second. A state machine describes the calls one at a time, and mozz looks for the order that breaks something.

## A ring buffer

This buffer holds a fixed number of items and overwrites the oldest when full.

```mojo
from mozz import Source, StateMachine, assume, integers, run_state_machine


struct Ring(Movable):
    var slots: List[Int]
    var start: Int
    var count: Int

    def __init__(out self, capacity: Int):
        self.slots = List[Int](length=capacity, fill=0)
        self.start = 0
        self.count = 0

    def push(mut self, item: Int):
        self.slots[(self.start + self.count) % len(self.slots)] = item
        if self.count < len(self.slots):
            self.count += 1

    def pop(mut self) -> Int:
        var item = self.slots[self.start]
        self.start = (self.start + 1) % len(self.slots)
        self.count -= 1
        return item


struct RingMachine(StateMachine):
    var ring: Ring
    var model: List[Int]

    def __init__(out self):
        self.ring = Ring(3)
        self.model = []

    def step(mut self, mut src: Source) raises:
        if src.choose(1) == 0:
            var item = src.draw(integers(0, 9))
            src.note("push(", item, ")")
            self.ring.push(item)
            self.model.append(item)
            if len(self.model) > 3:
                _ = self.model.pop(0)
        else:
            assume(len(self.model) > 0)
            var want = self.model.pop(0)
            var got = self.ring.pop()
            src.note("pop() -> ", got)
            if got != want:
                raise Error("expected ", want)

    def check(self) raises:
        if self.ring.count != len(self.model):
            raise Error("wrong count")


def main() raises:
    run_state_machine[RingMachine](seed=1)
```

<!-- output -->
```text
Error: mozz: property failed after 3 trials
  steps:    push(0)
            push(0)
            push(0)
            push(1)
            pop() -> 1
  found as: push(7)
            push(4)
            push(6)
            push(9)
            ... and 1 more
  error:    expected 0
  shrunk:   6 steps, 236 runs
  seed:     1
  replay:   replay="1.0.0.1.0.0.1.0.0.1.0.1.1.1"
```

Five steps, with the numbers that matter. When the buffer is full, `push` overwrites the oldest item but leaves `start` pointing at it, so `pop` returns the newest item instead.

## The pieces

- `__init__` sets up the system and a **model**: the same thing done in the simplest way that is obviously right. A list is a fine model of a ring buffer.
- `step` picks an operation, runs it on both, and compares. Put the simplest operation first, since shrinking prefers low numbers.
- `note` names the operation for the report. It costs nothing in trials that pass.
- `assume` skips a step that does not apply. Call it before changing anything.
- `check` is optional and runs after every step. It is the place for invariants.

Each trial starts from a new machine and runs up to `max_steps` steps, 50 by default.

![One trial: a new machine takes steps, comparing system and model after each, and a failure is shrunk](../diagrams/state-machine.excalidraw.svg)

One trial is a loop. `step` picks an operation and runs it on the system and on the model, then `check` runs. A trial that reaches its length passes. The first mismatch ends it, and mozz shrinks the list of steps.

## Without a model

A model is not required. Many structures have an invariant that says enough:

```mojo
from mozz import Source, StateMachine, integers, run_state_machine


struct SortedList(StateMachine):
    var items: List[Int]

    def __init__(out self):
        self.items = []

    def step(mut self, mut src: Source) raises:
        var item = src.draw(integers(0, 99))
        src.note("insert(", item, ")")
        var at = 0
        while at < len(self.items) and self.items[at] < item:
            at += 1
        self.items.insert(at, item)

    def check(self) raises:
        for i in range(1, len(self.items)):
            if self.items[i - 1] > self.items[i]:
                raise Error("out of order at ", i)


def main() raises:
    run_state_machine[SortedList](trials=2_000)
    print("stays sorted")
```

<!-- output -->
```text
stays sorted
```

`run_state_machine` takes the same `seed`, `replay`, `regressions` and `isolate` as `forall`.

That is the whole library. From here, [choosing an API](../guides/choosing-an-api.md) is a one-page summary, and [CI and regressions](../guides/ci-and-regressions.md) covers running all this on every commit.
