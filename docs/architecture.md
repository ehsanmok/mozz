---
title: Architecture
section: Reference
order: 1
summary: How recording, shrinking, isolation and the GPU engine work, and where each lives.
---

# Architecture

![What you call, the engine behind it, and what you get back](diagrams/architecture.excalidraw.svg)

## One stream of choices

A generator never touches a random number generator. It asks a `Source` for numbers in a range: `src.choose(9)`. Everything else is built on that call: `integers`, `lists`, derived structs, state machines, your own functions.

While trials pass, `Source` only draws. When one fails, the trial runs again with recording on, and the list of choices is the *tape*. Because the generator sees nothing else, the same tape always gives the same value. The replay line in a report is a tape in hexadecimal.

Lists ask "one more?" before each element. An element is then a slice of the tape that can be cut out and leaves a valid tape behind.

## Shrinking

The shrinker changes the tape, not the value. It deletes slices, zeroes them, lowers single numbers by halving and by small steps, moves amounts between neighbors, and tries other alternatives of `one_of`. A candidate counts only if the property fails in the same way, so one bug does not turn into another along the way.

Shorter tapes are simpler, and among equally long ones the lower numbers win. Strategies are written with this in mind: 0 always stands for the simplest choice.

A `ShrinkStrategy` works on values instead. It exists for the cases where you know better.

## Deriving generators

`forall[T]` walks the fields of `T` with compile-time reflection and generates each into uninitialized memory. Types that implement `Arbitrary` build themselves, at any depth. The result is ordinary code with no tables or lookups at run time.

## Isolation

![The fuzzing loop: the parent watches a child process that mutates, runs the target and keeps what is new](diagrams/fuzz-loop.excalidraw.svg)

`fuzz` forks once and runs the whole campaign in the child. Before each run, the child writes the run number and the generator's state to memory it shares with the parent. If it dies, the parent knows which input was running, records the crash, and forks again from the next one. A run without crashes therefore pays for a single `fork`, not one per input.

A hang is noticed by the parent, which kills the child. Minimizing a crash that ends the process takes one child per candidate.

An input joins the corpus if its error message is new, ignoring numbers, or if it is accepted at a length in a new power-of-two range.

## GPU

Each trial has its own random stream, computed from the seed and the trial number. A thread needs nothing from memory to build its value, and the host can rebuild the value of any trial. The device writes back one number per dispatch, the lowest failing trial.

## Source files

| File | Contents |
|---|---|
| `source.mojo` | `Source`, tapes, `assume` |
| `strategy.mojo` | The `Strategy` trait and the built-in strategies |
| `derive.mojo` | Strategies from struct fields, `Arbitrary` |
| `shrink.mojo` | The tape shrinker |
| `simplify.mojo` | `ShrinkStrategy` and value-based shrinking |
| `property.mojo` | `forall`, reports, `find`, `sample`, `distribution` |
| `stateful.mojo` | `StateMachine` |
| `runner.mojo` | `fuzz`, workers, crash grouping, `replay` |
| `isolate.mojo` | Child processes and shared memory |
| `mutator.mojo`, `corpus.mojo` | How inputs change, and which are kept |
| `minimize.mojo` | Delta debugging for bytes |
| `rng.mojo` | Xoshiro256++, seeded with SplitMix64 |
| `show.mojo` | Values as text |
| `arbitrary.mojo` | The 0.2 generators, `Fuzzable*` and `Gen` |
| `gpu/` | The GPU engine; nothing outside imports it |
