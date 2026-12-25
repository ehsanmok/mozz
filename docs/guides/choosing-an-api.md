---
title: Choosing an API
section: Guides
order: 1
summary: Which function fits which test, on one page.
---

# Choosing an API

![A decision tree from the kind of input to the function to call](../diagrams/choosing-an-api.excalidraw.svg)

| Your code takes | Use | It fails when the property |
|---|---|---|
| A value of some type | `forall[T](prop)` | returns `False` or raises |
| Values with rules, or from a range | `forall(strategy, prop)` | returns `False` or raises |
| A sequence of calls on an object | `run_state_machine[M]()` | `step` or `check` raises |
| Untrusted bytes | `fuzz(target)` | aborts, hangs, or raises an assertion |
| Bytes, with a rule about the result | `forall_bytes(prop)` | returns `False` or raises |
| Arguments of a GPU kernel | `mozz.gpu.forall[prop]()` | returns `False` |
| Bytes, parsed on a GPU | `mozz.gpu.fuzz[target]()` | returns a negative number |

## `forall` or `fuzz`?

They differ in what an error means. In `forall`, raising is a failure. In `fuzz`, raising is how a parser says no, and only a crash is a failure.

They also differ in where inputs come from. `forall` builds each value from scratch, so it always has the right shape. `fuzz` changes earlier inputs step by step, so it reaches odd inputs that no generator would think of, close to valid ones.

A codec deserves both: `forall` for "decode undoes encode", and `fuzz` for "decode never crashes".

## Smaller tools

| To... | Use |
|---|---|
| See what a strategy produces | `sample` |
| Check that interesting cases come up | `distribution` |
| Find the simplest value that meets a condition | `find` |
| Skip a trial | `assume` |
| Test saved crash files again | `replay` |
| Shrink bytes against a condition | `minimize_bytes` |
| Check that a call aborts, or finishes in time | `run_isolated` |
