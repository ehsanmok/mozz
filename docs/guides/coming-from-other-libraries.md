---
title: Coming from other libraries
section: Guides
order: 3
summary: The mozz names for what you know from Hypothesis, proptest, fast-check and libFuzzer.
---

# Coming from other libraries

## Property testing

| | Hypothesis | proptest | fast-check | mozz |
|---|---|---|---|---|
| Test a property | `@given(s)` | `proptest! { }` | `fc.assert(fc.property(s, f))` | `forall(s, f)` |
| Any value of a type | `st.from_type(T)` | `any::<T>()` | | `forall[T](f)`, `arbitrary[T]()` |
| Integers in a range | `st.integers(0, 9)` | `0..=9` | `fc.integer({min, max})` | `integers(0, 9)` |
| Strings | `st.text()` | `".*"` | `fc.string()` | `text()` |
| Lists | `st.lists(s)` | `vec(s, 0..32)` | `fc.array(s)` | `lists(s)` |
| One of some values | `st.sampled_from` | `select` | `fc.constantFrom` | `sampled_from` |
| One of some strategies | `st.one_of` | `prop_oneof!` | `fc.oneof` | `one_of` |
| Transform | `.map` | `.prop_map` | `.map` | `.map` |
| Reject | `.filter` | `.prop_filter` | `.filter` | `.filter` |
| Depend on a value | `.flatmap` | `.prop_flat_map` | `.chain` | `.flat_map` |
| A generator function | `@st.composite` | `prop_compose!` | `fc.gen()` | `from_function` |
| Skip a trial | `assume` | `prop_assume!` | `fc.pre` | `assume` |
| Always test a value | `@example` | | `examples` | `examples=` |
| Repeat one failure | `@reproduce_failure` | seed file | `seed`, `path` | `replay=` |
| Remember failures | example database | regressions file | | `regressions=` |
| Look at values | `.example()` | | `fc.sample` | `sample` |
| Count kinds of values | `event` | | `fc.statistics` | `distribution` |
| Simplest value such that | `find` | | | `find` |
| Sequences of calls | `RuleBasedStateMachine` | `proptest-state-machine` | `fc.commands` | `run_state_machine` |

Shrinking works like Hypothesis: it edits recorded choices, so `map`, `filter` and your own functions need no help. In proptest and QuickCheck terms, there is no `shrink` method to write.

Three differences to know about:

- mozz stores nothing on its own. Pass `regressions=` for that.
- There is one trial count, `trials`, and no deadline per trial.
- A strategy is moved into the one built from it. Call `integers(0, 9)` twice when you need it twice.

## Fuzzing

| | libFuzzer | mozz |
|---|---|---|
| Entry point | `LLVMFuzzerTestOneInput` | any `def(List[UInt8]) raises` |
| Build | `-fsanitize=fuzzer` | nothing special |
| Feedback | branch coverage | error messages and accepted lengths |
| Corpus directory | first argument | `corpus_dir=` |
| Dictionary | `-dict=file` | `dictionary=[...]` |
| Time limit per input | `-timeout=1` | `timeout_ms=1_000` |
| Parallel | `-jobs`, `-workers` | `workers=` |
| Minimize a crash | `-minimize_crash=1` | done for you |
| Replay | pass the file | `replay(target, path)` |
| After a crash | stops | goes on, and groups crashes |
