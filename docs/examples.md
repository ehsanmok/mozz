---
title: Examples
section: Reference
order: 5
summary: Complete programs in the repository, one for each area.
---

# Examples

Clone the repository and run any of these from its root. They are part of the test suite.

```bash
git clone https://github.com/ehsanmok/mozz.git && cd mozz
pixi run run examples/01_first_property.mojo
```

| Program | Shows |
|---|---|
| [`01_first_property.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/01_first_property.mojo) | A property, a bug, and the report |
| [`02_strategies.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/02_strategies.mojo) | `map`, `one_of`, `from_function`, `find`, `distribution` |
| [`03_custom_types.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/03_custom_types.mojo) | Structs, `Arbitrary`, `compose_shrink` |
| [`04_fuzz_a_parser.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/04_fuzz_a_parser.mojo) | Fuzzing a parser that aborts, then `replay` |
| [`05_fuzz_options.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/05_fuzz_options.mojo) | Hangs, a dictionary, a mutator chain, workers |
| [`06_stateful.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/06_stateful.mojo) | A cache that forgets the wrong key |
| [`gpu/07_gpu.mojo`](https://github.com/ehsanmok/mozz/blob/main/examples/gpu/07_gpu.mojo) | All of `mozz.gpu`; run with `pixi run -e gpu run` |

Run them all with `pixi run examples`.
