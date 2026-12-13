# A slow mode on binary-trees with the same instructions

**Avenue:** Performance · **Type/Lifecycle:** `measurement · needs-investigation` · **Size:** S · **Status:** not
started · **Source:** [276](276-copy-on-write-collections.md).6's measurements.

## What

Some builds of binary-trees (depth 20, 4 carriers) run in one of two modes from run to run: about 1.21 s, or about
1.49 s. A slow run retires the same instructions as a fast one (29.4–30.2 G either way) and takes about 1.1 G more
cycles; its user time grows by the same 0.28 s as its wall time, and its memory and page faults are unchanged. So the
same work takes longer.

- It depends on the build. An intermediate 276.6 build ran slow in 9 of 30 runs and the build before it in none;
  each half of that build's change alone ran slow in none of 14; the final 276.6 build ran slow in none of 25.
- One carrier shows it in builds that show none at 4 (1.38 s or 1.68 s).
- Disabling ASLR (`posix_spawn` with `_POSIX_SPAWN_DISABLE_ASLR`) does not remove it.
- A recording build (`-c gc_record`) and a run under `sample` never showed it, in 30 and 8 runs.

It is distinct from depth 21's promotion bimodality ([262](262-collector-gaps.md) 262.6.4), which changes the work.

## Why it matters

A comparison of two builds can show a 24% difference that neither build's code causes. Until it is understood,
comparisons should report instructions retired with wall time, or count slow runs, as 276.6's did.

## To try

- Thread placement on efficiency cores (Apple silicon): read the cores each thread ran on, or pin the threads'
  quality of service, in a slow run.
- Code alignment of the minor's hot loop: compare the two builds' layouts of `rtMinorClaim` and `rtMinorForward`.

## Refs

[276](276-copy-on-write-collections.md) 276.6; [262](262-collector-gaps.md) 262.6.4; [273](273-iteration-speed.md).
