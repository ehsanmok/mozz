---
title: Why mozz
section: Start Here
order: 2
summary: What mozz does that example-based tests and other tools do not, and what it leaves out.
---

# Why mozz

Example-based tests check the cases you thought of. mozz looks for the ones you did not, and hands each one back as the smallest input that still fails.

## What it gives you

**Shrinking you never write.** mozz records the choices a generator makes. To simplify a failure it edits that recording and runs the generator again. This works the same for a struct, a filtered list, or a function of your own, and the result is always a value the generator could have produced. Chapter 4 of the tutorial shows [how](tutorial/04-shrinking.md).

**Generators from your types.** `forall[Color](prop)` reads the fields of `Color` at compile time. Nested structs, lists, optionals and dictionaries work too. A type with an invariant says how to build itself, in one method.

**Aborts and hangs that become test results.** In Mojo a failed bounds check ends the process, and no `try` can catch it. `fuzz` runs the target in a child process by default, so an abort, a segfault or an endless loop is reported, minimized and saved like any other crash.

**Failures you can repeat.** Each report ends with a line to paste into the test. It rebuilds the exact value without searching again, and keeps working when you change the seed or the number of trials.

**Sequences as well as values.** For code with state, mozz generates sequences of operations and cuts a failing one down to the calls that matter. See [stateful testing](tutorial/07-stateful-testing.md).

**The same on a GPU.** `mozz.gpu` compiles a property for the device and tries over a billion values a second on a laptop. It is [opt-in](guides/gpu.md) and adds nothing to projects that do not use it.

## How it compares

Mojo's standard library has a property tester in `std.testing.prop`. mozz is a separate engine:

| | mozz | `std.testing.prop` |
|---|---|---|
| Shrinks failures | yes, for every generator | no |
| Prints a line that repeats the failure | yes | no |
| Tries limits such as 0 and the largest value more often | yes | no |
| Derives generators from structs | yes | no |
| Seed | per call, printed on failure | one for the process |
| Fuzzing, stateful tests, GPU | yes | no |

Fuzzers such as libFuzzer and AFL++ instrument the compiled program and follow its branches. mozz has no access to coverage. It keeps an input when the target accepts it at a new length or rejects it with a new message, which needs no compiler flags and works on any function. A coverage-guided fuzzer will get further into a deep parser. Good error messages, a few valid seeds and a dictionary narrow the gap.

## What it leaves out

- **Coverage guidance**, for the reason above.
- **Windows.** Child processes use `fork`.
- **Concurrency testing.** Operations run one at a time, so races are out of scope.
- **Proof.** A property that passes held for the values that were tried.
