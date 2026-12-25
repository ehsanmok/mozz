---
title: Performance
section: Reference
order: 3
summary: Engine speed against 0.2.3 and on a GPU, with the numbers that missed their goal.
---

# Performance

The goal for 0.3 was ten times the speed of 0.2.3. Three of six measurements got there.

| Work | 0.2.3 | 0.3.0 | Faster |
|---|---|---|---|
| `fuzz`, 1,000 seeds of 256 bytes | 2,488 ns | 78 ns | 32x |
| `fuzz`, 1,000 seeds of 4 KB | 8,014 ns | 611 ns | 13x |
| `forall_bytes`, up to 1 KB | 495 ns | 41 ns | 12x |
| Adding to a corpus of 5,000 | 847 ns | 91 ns | 9.3x |
| `fuzz`, the small default corpus | 156 ns | 77 ns | 2.0x |
| `forall[Int]`, the 0.2 form | 3.5 ns | 3.0 ns | 1.2x |

Time per input on one core of an Apple M3 Pro, compiled with `mojo build`, median of three runs. The target does nothing, so this is the cost of mozz alone. The same benchmark source was built against both versions, and isolation is on for 0.3 as it is by default.

The last two rows had little to gain. `forall[Int]` was already limited by generating one number and calling the property. The default corpus is a handful of tiny seeds, so copying them never cost much; that row also varies most from run to run, from 53 to 84 ns.

## Where the time went

- Splicing copied the entire corpus on every call. It now borrows one entry.
- Random bytes took one 64-bit number each. One number now gives eight bytes.
- Every step allocated a new list. Buffers are reused.
- Picking a random index took two divisions. It takes a multiplication.
- Finding duplicates scanned a list. It looks in a hash set.

## Strategies

These have no counterpart in 0.2. They do more work than a hand-written generator, since each choice goes through `Source`. For almost any property the generator is a small part of the total.

## Workers

`workers=8` runs eight processes that share nothing, so throughput grows with the number of performance cores. The table above uses one.

## GPU

| Work | M3 Pro GPU | One CPU core, same code | Faster |
|---|---|---|---|
| `mozz.gpu.forall`, `UInt32` | 1.45 billion/s | 0.111 billion/s | 13x |
| `mozz.gpu.forall`, struct of six numbers | 269 million/s | 22 million/s | 12x |
| `mozz.gpu.fuzz`, 64-byte inputs | 53 million/s | | |

The laptop has twelve cores, so on a property this small the whole CPU would come close. The GPU gains with heavier properties.

## Cost of a crash

A raised error costs next to nothing. An abort ends the child, and starting another takes about half a millisecond in a compiled program. Under `mojo run` it is several milliseconds, so compile long campaigns.

## Measure it yourself

```bash
pixi run bench-engine
pixi run -e gpu bench-gpu
```
