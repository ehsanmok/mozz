---
title: Configuration
section: Reference
order: 2
summary: Every option of fuzz, forall and run_state_machine, with its default.
---

# Configuration

## `FuzzConfig`

| Field | Default | Meaning |
|---|---|---|
| `max_runs` | `100_000` | Number of inputs to try |
| `max_input_len` | `65_540` | Longest input to generate, in bytes |
| `seed` | `0` | 0 picks a fresh seed, which the report prints |
| `corpus_dir` | `""` | Load seeds from here and save new ones; empty keeps them in memory |
| `crash_dir` | `".mozz_crashes"` | Where crashing inputs go; empty saves nothing |
| `verbose` | `True` | Print progress and the final report |
| `report_file` | `""` | Also write the report to this file |
| `timeout_ms` | `0` | An input that takes longer is a hang; 0 waits forever |
| `isolate` | `True` | Run the target in a child process |
| `workers` | `1` | Processes to use |
| `minimize` | `True` | Shrink each distinct crash |
| `max_aborts` | `100` | Stop a worker after this many process-ending crashes |
| `dictionary` | `[]` | Tokens to insert, such as keywords of the format |
| `mutator` | `default_mutator()` | How inputs are changed |

Fields up to `timeout_ms` can be passed by position; the rest by name only. `timeout_ms` and `workers` need `isolate`.

**Repeating a run.** The same seed, seeds, corpus and number of workers give the same crashes. Each worker has its own seed and corpus, so changing `workers` changes the search. A time limit can also make a difference, if an input runs close to it.

### Mutators

| `MutatorId` | Weight | What it does |
|---|---|---|
| `BIT_FLIP` | 30 | Flips 1 to 4 bits |
| `BYTE_SUBSTITUTION` | 25 | Replaces 1 to 4 bytes, often with a boundary value |
| `BYTE_INSERTION` | 15 | Inserts 1 to 8 bytes |
| `BYTE_DELETION` | 10 | Removes 1 to 8 bytes |
| `BLOCK_DUPLICATION` | 10 | Repeats a block of 1 to 32 bytes |
| `SPLICE` | 5 | Copies part of another corpus entry |
| `BOUNDARY_INT` | 5 | Writes 0x00, 0x7F, 0x80 or 0xFF |
| `DICTIONARY` | 20 | Inserts a token; only with a `dictionary` |

A chain of your own takes IDs and weights:

```mojo
from mozz import FuzzConfig, MutatorChain, MutatorId

var keep_length = MutatorChain(
    [MutatorId.BIT_FLIP, MutatorId.BYTE_SUBSTITUTION], [1, 1]
)
var config = FuzzConfig(max_runs=1_000_000, mutator=keep_length^)
print(config.max_runs)
```

## `forall`

| Argument | Default | Meaning |
|---|---|---|
| `trials` | `1_000` | Values to test |
| `seed` | `0` | 0 picks a fresh seed |
| `examples` | `[]` | Values to test first, every time |
| `max_shrinks` | `5_000` | Most candidates to run while simplifying, which also stops after 20 seconds |
| `replay` | `""` | Test only this value, from the replay line of a report |
| `regressions` | `""` | File of remembered failures |
| `isolate` | `False` | Run in a child process, so that an abort is a failure |
| `shrink` | | A `ShrinkStrategy`; excludes `examples`, `regressions` and `isolate` |

`run_state_machine` takes `max_steps`, 50 by default, and all of the above except `examples` and `shrink`.

`forall` raises if `assume` and `filter` turned down more than ten values for each one wanted, plus a thousand.

## `mozz.gpu`

| Function | `trials` or `max_runs` | Also takes |
|---|---|---|
| `forall[prop]` | 2^24 | `ctx`, `seed`, `max_shrinks`, `replay` |
| `agree[f]` | 2^20 | `ctx`, `seed`, `max_shrinks`, `replay` |
| `fuzz[target, size=64]` | 2^26 | `config`, `seeds`, `ctx` |

GPU fuzzing uses `max_runs`, `seed`, `corpus_dir`, `crash_dir`, `verbose`, `report_file` and `minimize` from the config. The rest concern processes. Counts are rounded up to a multiple of 256.
