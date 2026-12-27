# Scheduling a JuliaBUGS graph for Mooncake

`JuliaBUGS.UseGraphPlan()` keeps the graph's parameter order and specializes
the evaluation loop on the types of its node functions. In a ten-round
comparison on 30 continuous models, its warm reverse-mode density and
gradient were **1.67× as fast** as source generation by geometric
mean, with **86.5% fewer allocated bytes** by the same measure.
The plan had a lower median on 30 of 30 models.
The median speedup across models was 1.45×. A separate comparison with [unmodified JuliaBUGS](#comparing-with-unmodified-juliabugs)
gave 1.61× over the same models, with a lower plan median on 29 of 30.
These are warm measurements on a single machine. [First use](#preparation-and-scaling)
can take longer, and [density alone](#density-alone-and-forward-mode)
was slower for ten models in the main run.

For the worked recurrence and design decisions, see the
[developer guide](../GRAPH_PLAN.md). For [usage](../docs/src/inference/evaluation_modes.md#usegraphplan),
select the plan on a compiled graph, then prepare one gradient wrapper
per concurrent caller. The
[earlier experiments](graph_plan.md) include the ordinary graph baseline,
C ABI measurements and the first implementation.

| Starting point | What to try |
|---|---|
| A compiled graph and repeated gradient calls | [Use the graph plan](../docs/src/inference/evaluation_modes.md#usegraphplan). |
| Source generation rejects a legal order | [Check for shifted or reversed dependences](#cases-where-the-original-source-transform-falls-back). |
| Model setup dominates | [Measure the graph](#graph-construction) first. |

## What the dependence test buys

With data in hand, every occurrence has a destination, possible inputs
and a parameter span. Checking an edge only needs the two endpoints.
The [source transform](../src/source_gen.jl) already compares concrete
iteration vectors. The [graph planner](../src/model/graph_plan.jl)
can use the same edges without committing to the original loop direction.
The planner still needs the full graph. Reordering assumes pure operations
and can change floating-point rounding.

* **Repeated kernels.** A recurrence can make two families of statements
  depend on each other even when the graph of occurrences is acyclic.
  Within that component, each occurrence gets a level one higher than
  its latest local parent. Ties are independent. The planner tries to
  group equal-level occurrences by kernel and checks all blocks before
  emitting a repeated loop. The planner also checks row-by-row order
  against the edges. This can interleave two independent branches without
  a table of level boundaries in the hot loop.
* **Shifted loops.** Suppose kernel `a` produces row `i` and kernel `b`
  consumes it on row `j`. With one step per kernel in a period of `K`
  steps, the times `K*i + p[a]` and `K*j + p[b]` are legal when
  `p[b] ≥ p[a] + K*(i-j) + 1`. The strongest bound per ordered pair
  suffices. For `B` distinct pairs the search needs at most `K` passes
  over `B` bounds. Solving these bounds backwards maximizes the number of
  complete rounds for fixed row orders. Unmatched iterations keep
  their graph order. If the checks fail, a selector table retains
  the entire component's graph order.
* **Private scalars.** A temporary with only one consumer can pass
  directly into that consumer. The same check can combine two separate
  loops even if other work lies between them. Julia checks each read
  and keeps normal stores for values requiring a type conversion.
  A row of [read-only observations](#computing-several-probabilities-before-scoring-them)
  can evaluate a small group of private producers before consuming
  them in the original order.
* **Shared functions.** In a ring of coupled time series, each transition
  reads a different neighbor. A shared Julia function accepts the literal
  subscripts as an extra tuple. The planner still evaluates the distribution
  at each occurrence. This reduces the number of kernels Mooncake must
  differentiate.
* **Shared reductions.** A sequence of assignments can read individual
  entries of an array and also sum or average the same slice. If the
  slice is invariant and no assignment writes into the array, the plan
  can evaluate the reduction once. This can change the asymptotic cost
  of a gradient while keeping the graph itself unchanged.
* **Rectangular loops.** The plan stores an origin, two counts and a stride
  when these describe a complete rectangle. The constructor reconstructs
  and compares every record, including its parameter offset. Inner and
  outer counters can run in either direction, and other parameters can
  intervene between rows. A mismatch keeps the table.

### What could transfer back to source generation

For a concrete example, let `M[i]` compute the mean used in a recurrence.
Draw `D[j]` reads `M[j]` and `M[j+1]` and feeds `M[j+2]` when that
row exists. A loop that runs `M[j]` and then `D[j]` would read a
future mean. With two kernels, the edge from `M[j+1]` to `D[j]`
requires `p[D] - p[M] ≥ 3`. The edge from `D[j]` to `M[j+2]`
requires `p[D] - p[M] ≤ 3`. Choosing 3 gives the exact schedule

```text
M[1]
for j = 1 to N-1
    M[j+1]
    D[j]
end
```

In the [lagged benchmark](graph_plan.jl), the graph supplies these
edges even though the means use a data-dependent predecessor table.
The same schedule could be emitted as source when a compiler can
reconstruct the indexed bodies and boundary statements. The order
still has to account for the parameter layout and every concrete edge.

## Warm measurements

Each entry is the median of ten Chairmarks medians. Each density or
gradient measurement had a 0.35 s budget. The benchmark rotates the
timing order and alternates which mode is prepared first across models.
It compares two proposals, maps generated parameter coordinates back
to graph order and checks directional derivatives by a five-point stencil.
Both timed modes must be active. No fallback was counted as generated code.

These runs used Julia 1.13.5, JuliaBUGS 0.18.3 with this patch,
Mooncake 0.5.74, AbstractPPL 0.15.7, ADTypes 1.25.0 and Chairmarks 1.3.1.
They ran on an AMD EPYC 9V74 virtual machine. Each process had one Julia
thread and one BLAS thread.
Concurrent timing processes used different L2 caches as reported by Linux.
The four discrete models in volumes 1 and 2 are included in density
validation. They are excluded from the continuous gradient comparison.

| Measurement | Models | Geometric mean of source / plan | Median ratio | Lower plan median |
|---|---:|---:|---:|---:|
| Reverse gradient | 30 | 1.673× | 1.447× | 30/30 |
| Reverse density alone | 30 | 1.176× | 1.018× | 20/30 |
| Without four shared-normal models, reverse gradient | 26 | 1.476× | 1.393× | 26/26 |
| Without four shared-normal models, reverse density alone | 26 | 1.058× | 1.010× | 16/26 |
| Forward gradient | 30 | 1.316× | 1.071× | 26/30 |
| Without four shared-normal models, forward gradient | 26 | 1.116× | 1.060× | 22/26 |

The four shared multivariate normal cases are Schools, Jaws, Birats and
Orange Trees Multivariate. Removing them leaves 26 models. In this subset
the geometric mean reduction in reverse gradient allocation was
86.9%.
For forward mode over all 30 models the plan used 57.3% of
the allocated bytes of source generation by geometric mean.

For the reverse-mode comparison below, times include the density and
gradient together. Wins count paired rounds where the plan was faster.
A small difference between medians can be timing noise. Schedule bytes
measure `Base.summarysize(plan)` and exclude the graph, compiled code and
AD buffers.

| Model | Source µs | Plan µs | Source / plan | Wins | Source bytes/call | Plan bytes/call | Schedule bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| rats | 12.329 | 8.294 | 1.486× | 10/10 | 6,784 | 656 | 328 |
| pumps | 2.457 | 1.684 | 1.459× | 9/10 | 1,552 | 240 | 192 |
| bones | 325.167 | 279.005 | 1.165× | 10/10 | 304,800 | 270,432 | 102,288 |
| oxford | 63.100 | 57.502 | 1.097× | 10/10 | 18,848 | 2,240 | 416 |
| epil | 46.029 | 37.712 | 1.221× | 10/10 | 26,984 | 10,312 | 392 |
| lsat | 342.964 | 256.491 | 1.337× | 10/10 | 153,544 | 8,312 | 264 |
| schools | 1032.927 | 345.255 | 2.992× | 10/10 | 434,016 | 31,136 | 2,184 |
| beetles | 6.522 | 2.756 | 2.367× | 10/10 | 5,520 | 704 | 136 |
| air | 2.534 | 0.991 | 2.556× | 10/10 | 1,408 | 176 | 200 |
| dogs | 49.329 | 19.409 | 2.542× | 10/10 | 19,032 | 160 | 184 |
| seeds | 6.887 | 5.010 | 1.375× | 9/10 | 2,192 | 352 | 240 |
| surgical_realistic | 3.532 | 2.789 | 1.266× | 10/10 | 1,584 | 256 | 192 |
| magnesium | 40.256 | 36.134 | 1.114× | 9/10 | 11,632 | 2,400 | 816 |
| salm | 3.272 | 2.850 | 1.148× | 10/10 | 2,048 | 320 | 272 |
| equiv | 3.044 | 1.729 | 1.761× | 10/10 | 2,256 | 256 | 288 |
| dyes | 1.858 | 1.384 | 1.342× | 9/10 | 864 | 208 | 168 |
| stacks | 2.628 | 1.778 | 1.478× | 10/10 | 2,592 | 272 | 176 |
| blockers | 11.833 | 10.396 | 1.138× | 7/10 | 3,888 | 608 | 344 |
| mice | 19.404 | 15.979 | 1.214× | 9/10 | 3,456 | 1,840 | 3,136 |
| kidney | 26.129 | 18.202 | 1.436× | 9/10 | 6,896 | 2,384 | 4,280 |
| leuk | 72.184 | 42.003 | 1.719× | 10/10 | 32,248 | 384 | 224 |
| leukfr | 79.019 | 46.140 | 1.713× | 10/10 | 33,176 | 576 | 296 |
| dugongs | 3.026 | 2.145 | 1.410× | 10/10 | 1,776 | 176 | 168 |
| orange_trees | 6.229 | 4.850 | 1.284× | 10/10 | 3,792 | 416 | 456 |
| orange_trees_multivariate | 73.944 | 39.264 | 1.883× | 10/10 | 55,280 | 25,088 | 640 |
| jaws | 219.411 | 33.716 | 6.508× | 10/10 | 193,856 | 31,872 | 816 |
| birats | 242.190 | 43.841 | 5.524× | 10/10 | 184,800 | 22,800 | 1,720 |
| alligators | 8.201 | 5.403 | 1.518× | 10/10 | 4,256 | 1,456 | 4,232 |
| endo | 144.495 | 65.419 | 2.209× | 10/10 | 132,928 | 29,424 | 6,056 |
| surgical_simple | 3.971 | 3.044 | 1.304× | 10/10 | 1,088 | 240 | 104 |

Across the 300 paired reverse-mode rounds, 291 favored the plan.
For each round, taking the geometric mean across all 30 models gave
ratios from 1.594× to 1.808×. The smallest per-model median
ratio was 1.097× on `oxford` and the largest was 6.508×
on `jaws`. These are descriptive comparisons on one host.

### Density alone and forward mode

The first comparison uses the density-only measurements from the
reverse-mode run. The second includes both the density and the gradient,
computed with `AutoMooncakeForward`. Times are in microseconds.
The final column counts forward-mode gradient wins for the plan.

| Model | Source density | Plan density | Source / plan | Source forward | Plan forward | Source / plan | Wins |
|---|---:|---:|---:|---:|---:|---:|---:|
| rats | 1.648 | 1.597 | 1.032× | 327.32 | 297.60 | 1.100× | 10/10 |
| pumps | 0.546 | 0.523 | 1.044× | 34.51 | 32.56 | 1.060× | 9/10 |
| bones | 38.273 | 37.516 | 1.020× | 1325.65 | 1345.29 | 0.985× | 2/10 |
| oxford | 17.892 | 18.398 | 0.972× | 12111.42 | 12275.32 | 0.987× | 4/10 |
| epil | 11.357 | 11.417 | 0.995× | 8362.89 | 8079.56 | 1.035× | 7/10 |
| lsat | 86.055 | 97.772 | 0.880× | 175060.33 | 165263.10 | 1.059× | 8/10 |
| schools | 87.920 | 53.049 | 1.657× | 52392.48 | 13606.94 | 3.850× | 10/10 |
| beetles | 1.035 | 0.697 | 1.485× | 8.45 | 7.19 | 1.176× | 10/10 |
| air | 0.346 | 0.314 | 1.100× | 12.76 | 11.11 | 1.149× | 7/10 |
| dogs | 10.854 | 9.369 | 1.158× | 33.77 | 27.94 | 1.208× | 8/10 |
| seeds | 1.785 | 1.785 | 1.000× | 144.85 | 135.11 | 1.072× | 10/10 |
| surgical_realistic | 0.971 | 0.967 | 1.005× | 53.05 | 50.34 | 1.054× | 10/10 |
| magnesium | 9.331 | 9.803 | 0.952× | 3194.21 | 2938.83 | 1.087× | 10/10 |
| salm | 1.067 | 0.948 | 1.126× | 72.38 | 70.72 | 1.024× | 9/10 |
| equiv | 0.405 | 0.399 | 1.016× | 38.94 | 37.08 | 1.050× | 8/10 |
| dyes | 0.291 | 0.314 | 0.927× | 20.01 | 20.27 | 0.987× | 3/10 |
| stacks | 0.256 | 0.265 | 0.966× | 20.07 | 19.95 | 1.006× | 6/10 |
| blockers | 3.282 | 3.431 | 0.957× | 497.90 | 477.00 | 1.044× | 6/10 |
| mice | 5.926 | 5.835 | 1.016× | 270.69 | 272.60 | 0.993× | 4/10 |
| kidney | 6.149 | 4.054 | 1.517× | 840.02 | 765.64 | 1.097× | 8/10 |
| leuk | 12.339 | 11.780 | 1.047× | 785.90 | 602.45 | 1.305× | 10/10 |
| leukfr | 15.068 | 14.239 | 1.058× | 1932.14 | 1526.70 | 1.266× | 10/10 |
| dugongs | 0.704 | 0.702 | 1.003× | 12.66 | 11.83 | 1.070× | 10/10 |
| orange_trees | 0.955 | 1.074 | 0.890× | 89.61 | 79.23 | 1.131× | 9/10 |
| orange_trees_multivariate | 9.136 | 5.656 | 1.615× | 1046.00 | 587.05 | 1.782× | 9/10 |
| jaws | 26.931 | 7.608 | 3.540× | 1355.53 | 228.34 | 5.936× | 10/10 |
| birats | 28.168 | 8.986 | 3.135× | 7976.81 | 1486.72 | 5.365× | 10/10 |
| alligators | 1.369 | 1.577 | 0.868× | 147.78 | 141.41 | 1.045× | 9/10 |
| endo | 24.642 | 12.324 | 2.000× | 77.96 | 29.18 | 2.671× | 8/10 |
| surgical_simple | 1.467 | 1.473 | 0.996× | 49.41 | 48.35 | 1.022× | 7/10 |

The forward-mode measurements favored the plan in 241 of 300
paired rounds. Per-round geometric means ranged from 1.192× to
1.400×. The smallest per-model ratio was 0.985× on
`bones` and the largest was 5.936× on `jaws`.

Bones, Oxford, Dyes and Mice had higher forward-mode medians for
the plan, each by less than 1.5%. For density alone, ten models
were slower with the plan. Alligators had the lowest density ratio
at 0.868×. A sampling workload may mix density-only and gradient
calls. These tables report them separately.

### Including the ordinary graph

A separate reverse-mode run timed all three modes in the same process
for each model. It rotated the measurement order over six rounds with
the same 0.35 s budget. The ratios divide each baseline median by the
plan median in this run. The source comparison is repeated here as a
check on the effect of including ordinary graph evaluation.

| Baseline | Measurement | Geometric mean | Median ratio | Lower plan median |
|---|---|---:|---:|---:|
| Graph | Density and gradient | 335.275× | 451.012× | 30/30 |
| Graph | Density alone | 15.417× | 15.326× | 30/30 |
| Graph | Gradient bytes | 1122.067× | 1458.127× | 30/30 |
| Source | Density and gradient | 1.562× | 1.399× | 29/30 |
| Source | Density alone | 1.252× | 1.037× | 20/30 |
| Source | Gradient bytes | 7.436× | 6.433× | 30/30 |

For the density and gradient together, the graph-to-plan time ratio
ranged from 28.6× on `jaws` to 1416.3× on `salm`.
The plan was faster than ordinary graph evaluation in 180 of 180
paired rounds. The allocation comparison measures bytes allocated
per gradient call after preparation. It excludes the retained model,
compiled code and Mooncake caches.

### How sensitive is the reverse-mode result?

Each row compares the source and plan medians for the same 30 models.
The second run reverses the ten names in each process. That changes
which evaluator is prepared first for **every** model. It also rotates
the CPU assignments across the three processes. The final row uses
Julia 1.12.7 with the same versions of Mooncake, JuliaBUGS, AbstractPPL,
ADTypes and Chairmarks. The Julia release and the bundled numerical
libraries both change.

The first two ratios summarize the ratios of medians used throughout
this report. The paired ratio column first divides the times within
each round, takes each model's median of these ratios and reports their
geometric mean. It can reveal sensitivity to changes in machine load.
The last column returns to the ratio of medians and excludes the four
shared multivariate normal cases.

| Run | Rounds | Geometric mean | Median ratio | Lower plan median | Paired wins | Paired ratio | Geometric mean on 26 |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1.13.5 main | 10 | 1.673× | 1.447× | 30/30 | 291/300 | 1.652× | 1.476× |
| 1.13.5 reversed preparation order | 10 | 1.693× | 1.417× | 30/30 | 293/300 | 1.694× | 1.494× |
| 1.13.5 including ordinary graph | 6 | 1.562× | 1.399× | 29/30 | 175/180 | 1.628× | 1.370× |
| 1.12.7 main order | 10 | 1.600× | 1.419× | 30/30 | 294/300 | 1.587× | 1.405× |

The plan had the lower gradient median on 29 models in all four
comparisons. Endo is the exception. In the six-round comparison with
ordinary graph evaluation, three plan rounds took 65–67 µs and three
took 444–807 µs. The median was 255.34 µs versus 143.32 µs for source,
a ratio of 0.561×. The plan won four of six paired rounds, and the
median of the paired ratios was 2.090×.

There was also variation in favor of the plan. In the reversed run
Leuk took between 71 and 1,063 µs for source generation, with a median
of 227.8 µs. Its main-run median was 72.2 µs. All runs are included
above. As a sensitivity check, omitting both Endo and Leuk leaves
geometric means of 1.655×, 1.609×, 1.614× and 1.589× in table order.

One more process ran just Endo and Leuk with all three evaluators
for 24 rounds of 0.75 s per measurement. For Endo, the source median
was 140.96 µs and the plan median was 65.13 µs. For Leuk, they were
71.50 and 41.69 µs. The plan won all 24 pairs on each. This follow-up
does not replace the original measurements.

### Comparing with unmodified JuliaBUGS

All preceding comparisons use one JuliaBUGS build within a process.
Its source transform uses the original dependence analysis and emits
calls to the [same scoring helper](../src/model/utils.jl) as both
graph evaluators. All three modes also share a [correction for the
inverse of a lower triangular factor](../src/BUGSPrimitives/BUGSPrimitives.jl).
See [the independent derivative check](#a-derivative-can-be-wrong-in-two-evaluators)
for the reason to control for this change.

A [separate experiment](graph_plan_upstream.jl) ran generated code from
unmodified commit `f205dbef4825bc98a0ac1fa96f0e5c99dc600b17` and
the plan from this checkout. The 100 files comprising `src`, `ext` and
`Project.toml` in the reference copy matched the Git object hashes
for that commit. The two Julia 1.13.5 projects had matching
dependency records apart from JuliaBUGS. For each model the first process
wrote labels, a starting vector and numerical results for two proposals
to a text file. The second process matched every parameter name and
within-block coordinate. Each process also compared directional
derivatives to finite differences on its own ordinary graph.

Across 2,342 coordinates per proposal over 30 models, the
largest scaled discrepancy in a density or gradient entry between
processes was 1.43e-12. The divisor is the larger of one and the magnitude of the
upstream entry. Both processes used ten rounds per model on the same CPU.
The measurements are separate batches. Ratios are generated time
divided by plan time. Allocation savings use the geometric mean ratio
for density and gradient together.

| Cases | Models | Gradient geometric mean | Median ratio | Lower plan median | Density geometric mean | Allocation saving |
|---|---:|---:|---:|---:|---:|---:|
| All | 30 | 1.607× | 1.432× | 29/30 | 1.152× | 86.4% |
| Excluding shared normal cases | 26 | 1.435× | 1.385× | 25/26 | 1.035× | 86.9% |

The largest discrepancy was on Jaws. All 60 density and gradient
comparisons passed. The exception in the timings was Dugongs, with
medians of 3.028 µs for original source generation and 3.044 µs for
the plan. In the main comparison its medians were 3.026 and 2.145 µs.
The timing variation across processes exceeds the difference in the
separate comparison.

Across all 30 models, the geometric mean of source times in the main
run was 4.9% higher than in the unmodified checkout. The corresponding
difference between the two plan runs was 0.8%. Median allocated bytes
for source generation agreed across revisions on all 26 models outside
the four shared normal cases. These measurements include all rounds.

### Calling a C function pointer

The [callback experiment](graph_plan_abi.jl) tests whether a lower-level
entry point helps after specialization. It uses the same graph plan and
Mooncake reverse cache. Julia calls a synchronous `@cfunction` with buffers
and a length. The callback copies into a rooted Julia vector, evaluates
the gradient and writes into the caller's output. Each of the five cases
first checks twelve proposals, including forced garbage collections.
Timings are the medians of eight rounds of 0.12 s per entry, rotating the
order. Only the public entry returns an independent Julia gradient vector.

| Model | Public µs | Cache µs | Julia into buffer µs | C callback µs | Julia / C time | Public bytes | Other bytes per call |
|---|---:|---:|---:|---:|---:|---:|---:|
| pumps | 1.801 | 1.596 | 1.601 | 2.023 | 0.791× | 240 | 80 |
| rats | 8.430 | 8.066 | 8.008 | 8.120 | 0.986× | 656 | 80 |
| plate | 517.574 | 507.609 | 509.587 | 522.765 | 0.975× | 80 | 0 |
| lsat | 250.012 | 245.329 | 265.610 | 246.425 | 1.078× | 8,312 | 176 |
| recurrence | 15.768 | 14.469 | 14.427 | 14.542 | 0.992× | 4,184 | 80 |

The C callback ran at 0.791× to 1.078× the speed of the Julia call
that copied into a preallocated output. Both allocated the same number
of Julia bytes on each model. I kept the Julia call in the package.
The public interface copies the returned gradient so it remains valid
after the next call. The cache variant borrows that storage until reuse.

This measures the entry point and copies in one process. It does not
provide a standalone C runtime or an ABI stability guarantee.

## Isolating the optimizations

These measurements use twelve rounds per case. Two controls isolate
how the traversal works.

* **Table** disables repeated loops, pairing, scalar forwarding and reduction reuse,
  and expands rectangular batches into explicit records. It retains
  the plan's one-dimensional compression, workspace and AD rules.
* **Stores** keeps the plan's loop order and restores writes and reads
  of the private scalars. When no temporary was forwarded, this control
  repeats the same implementation and gives a sense of timing noise.

The row marked “distinct kernels” uses `--separate` to construct a
function per original statement for every mode. The production planner
only needs the graph.

| Model | Source µs | Table µs | Stores µs | Plan µs | Source / plan | Table bytes | Plan bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| coupled | 12.121 | 5.623 | 5.507 | 5.585 | 2.17× | 6,632 | 6,632 |
| recurrence | 23.770 | 24.346 | 21.177 | 15.668 | 1.52× | 16,136 | 136 |
| panel | 117.615 | 119.690 | 110.145 | 74.722 | 1.57× | 222,416 | 224 |
| narrow_panel | 256.388 | 246.892 | 234.946 | 156.476 | 1.64× | 458,064 | 224 |
| wide_panel | 580.163 | 594.961 | 513.335 | 326.434 | 1.78× | 803,024 | 224 |
| coupled, distinct kernels | 12.149 | 13.445 | — | 11.665 | 1.04× | 5,680 | 3,360 |
| lsat | 350.906 | 344.759 | 341.849 | 254.170 | 1.38× | 320,232 | 264 |
| rats | 12.569 | 10.563 | 10.400 | 8.276 | 1.52× | 9,896 | 328 |
| epil | 48.112 | 40.872 | 41.812 | 37.342 | 1.29× | 26,768 | 392 |
| tree | 368.514 | 389.792 | 345.225 | 253.494 | 1.45× | 655,376 | 262,376 |
| fanout | 388.154 | 383.562 | 342.974 | 268.136 | 1.45× | 655,456 | 262,408 |
| ragged | 388.420 | 432.266 | 386.737 | 266.226 | 1.46× | 655,456 | 393,880 |

The times above include both density and gradient. The last two columns
are the sizes of the retained schedules. The coupled model has 34 series
and five time points. With shared functions its transition is one kernel,
so disabling repeated loops has no effect there. With distinct functions
there are 34 transition kernels in one component. The recurrence has 500
steps. Panel sizes are 64 × 32, 8 × 512 and 1,024 × 8.

The last three rows use a complete binary tree, a truncated tree of
branching factor eight and a seeded random tree. Each draw uses half
the value of its parent as the normal mean.

In the 64 × 32 panel, the table took 119.69 µs. With the same writes
and the planned loop it took 110.15 µs. Passing each mean directly to
the draw cut this to 74.72 µs. On the wide panel the schedule shrank
from 803,024 bytes to 224 bytes. For the three trees, the plan still
needs records for individual nodes. Forwarding reduced gradient time by
22–31% relative to keeping the stores.

The coupled case responds to a different optimization. With distinct
functions, switching from the table to the repeated loop cut gradient
time from 13.45 to 11.67 µs. Letting the transitions share one kernel
cut it to 5.59 µs, even though that version kept more schedule bytes.
The CPU executes all the same transitions. Julia and Mooncake have
fewer distinct calls to compile.

### Sensitivity to the loop implementation

Dogs, Oxford and Dyes had higher plan medians in an exploratory
forward-mode run before grouping private producers. The following
measurements use the current code with the controls above. Each
process started with Dogs. Times include both density and gradient
in microseconds.

| Model | AD | Source | Table | Stores | Plan | Source / plan |
|---|---|---:|---:|---:|---:|---:|
| dogs | Forward | 33.726 | 33.681 | 49.845 | 27.141 | 1.243× |
| oxford | Forward | 12,974.951 | 13,405.146 | 12,490.890 | 16,505.760 | 0.786× |
| dyes | Forward | 17.932 | 16.966 | 17.166 | 17.471 | 1.026× |
| dogs | Reverse | 49.094 | 37.502 | 38.883 | 19.579 | 2.507× |
| oxford | Reverse | 63.501 | 60.285 | 57.687 | 56.776 | 1.118× |
| dyes | Reverse | 1.882 | 1.360 | 1.349 | 1.373 | 1.371× |

In the Dogs forward run, the table performed about as well as source.
Pairing with ordinary stores took longer. The full plan includes scalar
forwarding and grouping. Its gradient allocation was 17,376 bytes
versus 41,488 for source. For Dyes the two plan columns with the same
schedule had identical gradient allocations and similar medians.

The Oxford forward timings were variable. The table above compares
medians. Taking a median of the twelve paired source-to-plan ratios
gave 0.978× for that row. Three additional runs of Oxford alone, one
per CPU with 16 rounds and a 0.75 s budget, gave ratios of medians of
0.973×, 1.004× and 1.025×. The plan was faster in 24 of those 48
rounds. These results suggest no reliable forward-mode improvement on
Oxford. Its reverse gradient allocated 2,240 bytes with the plan and
18,848 bytes with source generation.

### Computing several probabilities before scoring them

In Dogs, each row has 24 predicted probabilities and their Bernoulli
observations. Each probability has a single consumer. Since the
observations never write, four producers can run first, followed by
their observations in the original order. If an early producer needs
a store, later producers in the group cannot read that array.

The choice of group size is a performance heuristic. The implementation
looks for rectangular rows of at least 16 positions, with an `exp` or
`ilogit` call in the producer. It uses four values when the width is a
multiple of four, otherwise two with a possible initial singleton.
For Leuk and LeukFr the width is 42. All other models in the 30-model
comparison keep their original loop structure.

The `--scalar` control keeps the same pairs, order, storage, and AD
backend, and removes grouping. Times below include density and gradient
in microseconds. Wins compare grouped and scalar times in the same round.

| Julia | Model | AD | Source µs | Scalar µs | Grouped µs | Scalar / grouped | Wins |
|---|---|---|---:|---:|---:|---:|---:|
| 1.13.5 | dogs | Reverse | 49.17 | 23.00 | 19.45 | 1.182× | 12/12 |
| 1.13.5 | leuk | Reverse | 72.09 | 42.84 | 41.57 | 1.030× | 12/12 |
| 1.13.5 | leukfr | Reverse | 79.81 | 48.74 | 46.23 | 1.054× | 8/12 |
| 1.13.5 | dogs | Forward | 33.64 | 43.17 | 26.91 | 1.605× | 10/12 |
| 1.13.5 | leuk | Forward | 799.74 | 769.36 | 608.56 | 1.264× | 12/12 |
| 1.13.5 | leukfr | Forward | 2,160.07 | 1,862.81 | 1,593.11 | 1.169× | 11/12 |
| 1.12.7 | dogs | Reverse | 47.37 | 24.00 | 20.67 | 1.161× | 10/12 |
| 1.12.7 | leuk | Reverse | 69.63 | 46.75 | 43.05 | 1.086× | 12/12 |
| 1.12.7 | leukfr | Reverse | 81.69 | 51.84 | 49.55 | 1.046× | 9/12 |
| 1.12.7 | dogs | Forward | 34.16 | 43.30 | 26.68 | 1.623× | 12/12 |
| 1.12.7 | leuk | Forward | 857.84 | 787.22 | 643.45 | 1.223× | 9/12 |
| 1.12.7 | leukfr | Forward | 1,990.53 | 1,878.31 | 1,451.80 | 1.294× | 12/12 |

Grouping reduced the median in all twelve comparisons with the scalar
loop, and won 129 of the 144 paired rounds. Median allocated bytes
were unchanged for each comparison. The largest gain was on Dogs in
forward mode. Grouping brought that loop from 43.17 µs to 26.91 µs on
Julia 1.13.5 and from 43.30 µs to 26.68 µs on 1.12.7. The density-only
comparison on Dogs also varied by Julia version. The scalar loop took
about 18 µs on 1.13.5 and 11 µs on 1.12.7. The grouped loop took under
10 µs on each version.

An [independent check](check_graph_plan_groups.jl) uses the original
data and explicit likelihood and prior formulas for these three models.
For Dogs it accumulates prior successes and failures. For the two
survival models, records outside the risk set contribute zero. For
the other records, the derivative with respect to log intensity is
the observed count minus the intensity. The formulas include each
parameter transform and the corresponding log Jacobian. Score differences
cancel constants independent of the proposal.

Both AD directions passed 84 checks each, with a repeat of the first
proposal, in constrained and unconstrained coordinates. The largest
absolute error in a score difference was 3.18e-12. The largest scaled
gradient error was 5.97e-15. The reference used 192-bit arithmetic.
Its analytic gradients agreed with symmetric differences of its
own scores at a noninitial proposal to a maximum scaled error of
8.24e-37 with step 2⁻⁶⁰. Each scaled error divides by the larger of one
and the absolute reference entry.

### Repeated sums and means

In Endo two observations in a matched set share a denominator. Beetles
centers a covariate by its sample mean. In both cases the Julia function
for a single node asks for a whole slice. The planner inspects how the
function uses that argument. All uses must be either the same reduction
or scalar lookups. A user-defined function called `sum` does not qualify.
The cached value is local to the batch or row in a single evaluation.

The four synthetic cases each have 64 rows of `K` choices, with one
observation per row. They use these equations.

```julia
e[i, j] = exp(beta * x[i, j])
p[i, j] = e[i, j] / sum(e[i, :])
y[i, 1:K] ~ dmulti(p[i, 1:K], 1)
```

The [benchmark](graph_plan.jl) checks the synthetic gradients against the
sum of the selected covariate minus its probability-weighted row mean,
plus the gradient of the normal prior. It independently computes the
binomial score and residuals for Beetles. For Endo it collapses 183
matched pairs to the 50 with unequal exposures and a constant log
probability of `-133 * log(2)`. **Recompute** disables just the shared
reduction. The last two columns show gradient allocations.

| Model | Source µs | Recompute µs | Plan µs | Source / plan | Recompute / plan | Recompute bytes | Plan bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| endo | 139.790 | 95.779 | 66.540 | 2.10× | 1.44× | 87,984 | 29,424 |
| beetles | 4.092 | 3.595 | 2.043 | 2.00× | 1.76× | 4,512 | 704 |
| K = 2 | 48.353 | 33.670 | 23.335 | 2.07× | 1.44× | 30,864 | 10,384 |
| K = 8 | 195.119 | 155.777 | 64.382 | 3.03× | 2.42× | 147,600 | 32,912 |
| K = 32 | 1603.949 | 1458.768 | 222.903 | 7.20× | 6.54× | 1,351,824 | 82,064 |
| K = 64 | 7335.806 | 7847.510 | 464.815 | 15.78× | 16.88× | 4,792,464 | 147,600 |

For K = 64, computing the total once per row reduced allocations from
4,792,464 to 147,600 bytes and cut gradient time from 7.85 ms to
0.465 ms relative to recomputing it inside the plan. Against source
the measured ratio was 15.78×. This gain depends on the repeated
work in these equations. Endo involves just two choices. Even there
the full plan was 1.44× as fast as recomputing the denominator.

In the original equations `K` denominators read `K` entries per row.
Reusing the total takes the reduction work down from quadratic to
linear in `K` per evaluation. The graph still records all original
dependencies. In particular the synthetic models still need
`64 * K^2` edges from the weights to the probabilities.

### Cases where the original source transform falls back

The original programs below select `UseGraph` when asked for generated
code. I checked that fallback explicitly. To compare against working
generated code, [the benchmark](graph_plan.jl) also provides a separate
hand-rewritten program for each case. It peels the boundaries by hand,
aligns the loop indices or reverses the iteration variable. The checker
maps its parameters back to the original model and compares densities
and gradients. The plan works on the original graph in all five cases.

| Model | Graph µs | Rewritten µs | Table µs | Stores µs | Plan µs | Rewritten / plan | Table bytes | Plan bytes |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| lagged | 34,954.7 | 49.78 | 49.17 | 42.59 | 42.86 | 1.16× | 32,920 | 152 |
| staggered | 35,452.0 | 46.30 | 51.06 | 40.78 | 30.58 | 1.51× | 32,928 | 160 |
| cascade | 48,328.2 | 75.95 | 79.83 | 65.33 | 64.91 | 1.17× | 49,392 | 456 |
| delayed | 58,037.7 | 96.39 | 105.44 | 91.21 | 91.81 | 1.05× | 65,744 | 208 |
| backward | 16,901.9 | 23.97 | 17.67 | 17.79 | 17.72 | 1.35× | 128 | 128 |

The lagged model uses two consecutive means per draw. The staggered
model has one extra mean for a final observation. The cascade uses
three unequal loops. In the delayed model the first filter runs twice
as long as the other two loops. Their earliest feasible start times
give no complete rounds. The backward solve keeps the first 1,024
filter steps separate, then runs 1,024 complete rounds. The last row
uses a reverse-time dependence with no cycle between kernels.

The original graph plan beat the corresponding hand rewrite in all
60 paired rounds. Assigning shifts has the largest effect on stored
records. For example, the delayed traversal needs a 208-byte schedule
in place of a 65,744-byte table. Its time was close to the version
that kept all stores. Each lagged mean feeds two draws in the
interior, which rules out private forwarding. In the staggered case,
passing a single-use mean directly to its draw cut the median from
40.78 to 30.58 µs.

### Large hierarchical model

The [Methadone benchmark](graph_plan_methadone.jl) independently
accumulates normal residuals and differentiates the five bounded scale
transforms. The graph has 870,667 active nodes, 20,438 parameters
and 425,112 forwarded values. Times below are in **milliseconds** and
allocation counts in **MiB per call**. The comparison uses ten rounds.

| Model | Source ms | Plan ms | Source / plan | Source MiB | Plan MiB | Schedule bytes |
|---|---:|---:|---:|---:|---:|---:|
| methadone | 56.14 | 28.21 | 1.99× | 13.60 | 0.16 | 552 |

Both modes agreed with the independent formula at two proposals.
The largest scaled gradient discrepancy was 8.13e-13.

## Preparation and scaling

The first gradient includes mode selection, Mooncake preparation and
one call after compiling and evaluating the common graph. Package loading,
permutation checks and validation are excluded. Each case ran in three
fresh processes with precompiled packages. Each column reports its
own median. The last column gives the range of total times. These times
are sensitive to machine load and compiler versions. The table control
also pays to restore explicit records.

| Case and mode | Select s | Prepare s | First call s | Total s | Total range s |
|---|---:|---:|---:|---:|---:|
| beetles plan | 3.36 | 18.79 | 0.20 | 22.34 | 22.32–22.46 |
| beetles source | 5.63 | 15.26 | 0.20 | 21.09 | 20.13–23.40 |
| coupled plan | 2.68 | 12.91 | 0.20 | 15.79 | 14.98–17.95 |
| coupled plan, distinct kernels | 8.76 | 125.86 | 0.81 | 135.71 | 133.03–141.68 |
| coupled source | 3.96 | 21.28 | 0.19 | 25.42 | 24.87–31.00 |
| coupled table, distinct kernels | 10.12 | 74.24 | 0.75 | 85.41 | 83.19–96.95 |
| endo plan | 3.14 | 25.11 | 0.24 | 28.47 | 27.62–28.58 |
| endo source | 6.16 | 17.46 | 0.21 | 24.49 | 22.73–25.27 |
| panel plan | 3.46 | 18.75 | 0.27 | 22.77 | 19.95–23.82 |
| panel source | 4.86 | 11.69 | 0.20 | 16.75 | 16.09–17.45 |
| panel table | 3.21 | 15.52 | 0.18 | 18.90 | 17.66–21.01 |
| rats plan | 3.30 | 22.10 | 0.27 | 25.95 | 25.72–28.95 |
| rats source | 6.96 | 16.03 | 0.20 | 23.26 | 22.04–24.23 |
| recurrence plan | 3.21 | 14.38 | 0.18 | 17.50 | 16.42–18.08 |
| recurrence source | 4.30 | 9.96 | 0.27 | 14.57 | 12.96–16.01 |
| recurrence table | 2.89 | 14.47 | 0.20 | 17.86 | 17.44–17.92 |
| schools plan | 3.84 | 84.00 | 0.36 | 88.20 | 88.04–89.53 |
| schools source | 8.94 | 71.03 | 0.31 | 80.38 | 78.45–83.69 |

On six of the seven examples the first plan gradient took longer than
the first generated gradient. Selecting the plan was faster on all seven.
The difference came mostly from the cost of preparing Mooncake. The
coupled model was the exception. Sharing the transition function cut
the plan's median total from 135.71 s to 15.79 s, below the 25.42 s
needed by source generation. Without sharing, preparing 34 distinct
transition kernels was expensive even for the table control.

### How long does preparation matter?

For a rough cost comparison, let `D` be the extra seconds to the first
plan gradient and `S` the microseconds saved per subsequent gradient.
After `n` evaluations the estimated extra time in seconds is
`D - (n - 1) * S / 10^6`. Negative totals favor the plan. The first
two columns use differences of measured medians. The last two are
projections with constant costs. They exclude any sampler overhead.

| Model | Extra first call D (s) | Saved per warm call S (µs) | Extra at 10,000 (s) | Extra at 1,000,000 (s) |
|---|---:|---:|---:|---:|
| rats | +2.69 | +4.034 | +2.65 | -1.35 |
| beetles | +1.25 | +3.766 | +1.21 | -2.51 |
| schools | +7.82 | +687.673 | +0.94 | -679.85 |
| endo | +3.98 | +79.076 | +3.19 | -75.09 |
| coupled | -9.63 | +6.535 | -9.69 | -16.16 |
| panel | +6.02 | +42.893 | +5.60 | -36.87 |
| recurrence | +2.92 | +8.102 | +2.84 | -5.18 |

For Schools, the two estimates meet near 11,400 gradients. For Endo
they meet near 50,400. Rats would need about 666,000 gradients to
recover the estimated 2.69 s difference. The coupled model favored
the plan from its first call in these trials.

These estimates are sensitive to initial compilation. For example,
using the fastest plan setup and slowest source setup for Schools,
then the slowest plan and fastest source, moves the estimate from
about 6,300 to 16,100 gradients. For Beetles the first-call ranges
overlap. A short run or a Julia session with relevant methods already
compiled can give a different ranking.

### Graph construction

The next experiment measures construction alone, before gradient
preparation. Each row is the median of three builds with new node
functions after a small warmup. `compile` includes the front end and
graph. Planning starts from that graph. A regular plate has two scalar
parents and N observations. The backward chain has N latent and N
observed nodes.

| Case | N | Nodes | Edges | Compile s | Plan s | Graph MiB | Schedule bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| Plate | 128 | 130 | 256 | 0.496 | 0.205 | 0.047 | 80 |
| Plate | 1,024 | 1,026 | 2,048 | 0.662 | 0.242 | 0.400 | 80 |
| Plate | 8,192 | 8,194 | 16,384 | 0.731 | 0.284 | 3.008 | 80 |
| Plate | 65,536 | 65,538 | 131,072 | 2.504 | 0.429 | 26.157 | 80 |
| Backward | 128 | 256 | 255 | 0.552 | 0.333 | 0.105 | 128 |
| Backward | 1,024 | 2,048 | 2,047 | 0.628 | 0.326 | 0.632 | 128 |
| Backward | 8,192 | 16,384 | 16,383 | 1.083 | 0.372 | 6.422 | 128 |
| Backward | 65,536 | 131,072 | 131,071 | 5.727 | 0.571 | 39.918 | 128 |

Graph size counts the stored graph object, edges and metadata via
`Base.summarysize`, excluding functions and module and compiler objects.
It excludes input data, the rest of the model and process memory.
A constant-size schedule still costs time and space to build. For the
largest backward chain the 128-byte plan took 0.571 s to build and allocated 71.17 MiB during
construction. The graph took 5.73 s to compile. Irregular schedules can retain
a row per occurrence.

### Shared indices

For 256 observations with subscripts `a[z[k],z[k]]`, the compiler can
use the diagonal. The equivalent control `a[z[k],z[k+0]]` defeats the
simple syntactic test, so it considers the Cartesian product. Both
graphs include a separate observation of the sum of the entire matrix.
The benchmark checks the edge count and an independent density. Entries
are medians of three compilations for each square matrix size.

| N | Candidates | Edges | Compile s | Plan s | Graph MiB | Schedule bytes |
|---:|---|---:|---:|---:|---:|---:|
| 8 | Rectangle | 16,704 | 0.855 | 0.526 | 1.616 | 176 |
| 8 | Paired | 2,368 | 0.850 | 0.549 | 0.339 | 176 |
| 16 | Rectangle | 66,048 | 0.842 | 0.515 | 6.127 | 176 |
| 16 | Paired | 4,608 | 0.887 | 0.553 | 0.663 | 176 |
| 32 | Rectangle | 263,424 | 0.987 | 0.506 | 17.796 | 176 |
| 32 | Paired | 9,472 | 0.756 | 0.619 | 1.195 | 176 |
| 64 | Rectangle | 1,052,928 | 2.590 | 0.537 | 72.902 | 176 |
| 64 | Paired | 20,736 | 0.810 | 0.520 | 3.011 | 176 |

At N = 64, the two versions retained the same 176-byte schedule.
Recognizing the shared index reduced the number of edges by a factor
of 50.8 and reduced the size of the graph by a factor of 24.2.
Compilation fell from 2.590 s to 0.810 s. In each graph the plan
still has to score all 256 observations. For smaller matrices the
reduction in edges does not reliably predict a shorter total setup.

## Checking the results

The [numerical sweep](validate_graph_plan.jl) covers both parameter
spaces on all 34 bundled examples. The reverse-mode sweep passed 798 checks. It compared all coordinates
of 60 gradients at two proposals per continuous model. It used
ForwardDiff for 27, numerical differences for Leuk and Leukfr, and
an analytic derivative plus numerical differences for Bones. The
largest error divided by the larger of one and the absolute reference
component was 5.98e-10.

The [model-space checks](check_graph_plan_transforms.jl) followed valid
paths through constrained values, including simplexes and symmetric
matrices. At each of two proposals, they compared directional derivatives
along two paths and independently checked the inverse Jacobian sign.
Both backends passed 336 checks each. Over 120 directions per backend,
the largest scaled discrepancy was
2.46e-07 for reverse mode and 2.46e-07 for forward mode.

Both maxima were on Salm. Its largest dose is 1,000. Reducing the
five-point stencil step from 0.0002 to 0.0001 and 0.00005 lowered
the worst error to 1.53e-08 and 9.57e-10 respectively. An independent
analytic gradient in model coordinates agreed with both AD backends
to a maximum scaled error of 2.08e-15.

The [threaded check](check_graph_plan_threads.jl) used a shared plan and
a separate gradient cache per worker on Rats, BiRats, the eight-category
choice model and the lagged recurrence. The four workers alternated
vectors and contiguous views for density calls, exercising both entries
of the compiled-call cache. All 2,048 reverse-mode calls on dense inputs
matched serial results exactly. The test also checked that the proposal
vectors and original model environment were unchanged. This provides
evidence for separate caches and no guarantee for a shared mutable cache.

### A derivative can be wrong in two evaluators

On Julia 1.12.7, a cross-mode check stopped at BiRats before the timing
loop. With ordinary vector scoring, generated code and ordinary graph
evaluation both returned zero for a derivative whose exact value is
−18,000. The batched plan gave the correct result. A five-point
difference on the ordinary graph was −18,000.00000033.

The issue can be reproduced without BUGS. For a lower triangular
matrix with diagonal entries 1 and subdiagonal `t`, solving for
`[2,3]` gives `[2,3-2t]`. The derivative of the negative half squared
norm is `6-4t`. The two-argument `ldiv!` in Julia 1.11.9 and 1.12.7 can
use the upper triangle if the factor is diagonal at the current point.
Differentiating that execution loses the dependence on the subdiagonal.
The three-argument form uses the specified triangle.

```julia
using LinearAlgebra, Mooncake

factor(x) = LowerTriangular([1.0 0.0; x[1] 1.0])
ordinary(x) = -sum(abs2, factor(x) \ [2.0, 3.0]) / 2

function overwriting(x)
    y = [2.0, 3.0]
    ldiv!(factor(x), y)
    return -sum(abs2, y) / 2
end

function specified(x)
    y = [2.0, 3.0]
    ldiv!(y, factor(x), y)
    return -sum(abs2, y) / 2
end

for f in (ordinary, overwriting, specified)
    cache = Mooncake.prepare_gradient_cache(f, [0.0])
    for t in (0.0, 0.25, 0.0)
        value, (_, g) = Mooncake.value_and_gradient!!(cache, f, [t])
        @show f t value only(g) 6 - 4t
    end
end
```

Each entry lists the derivative at zero, 0.25 and zero again.
The correct sequence is `[6,5,6]`. On Julia 1.11.9 the ordinary
solve took a different path from the two-argument call.

| Julia | Mooncake | Ordinary | Two arguments | Three arguments |
|---|---|---|---|---|
| 1.10.14 | 0.5.27 | [6,5,6] | [6,5,6] | [6,5,6] |
| 1.11.9 | 0.5.74 | [6,5,6] | [0,5,0] | [6,5,6] |
| 1.12.7 | 0.5.74 | [0,5,0] | [0,5,0] | [6,5,6] |
| 1.13.5 | 0.5.74 | [6,5,6] | [6,5,6] | [6,5,6] |

The [scoring helper](../src/model/utils.jl) uses the three-argument
solve for dense normal draws on Julia 1.11 and 1.12. Elsewhere it
allows the matrix likelihood rule, including a single column for
one draw. Julia 1.12.7 with Mooncake 0.5.74 got the right answer via
that matrix rule too. With Mooncake 0.5.27, tracing the matrix
likelihood still lost the derivative. The explicit solve handles
both. This change applies to these JuliaBUGS scores. Arbitrary
Julia helpers can still have their own AD issues.

At the bundled starting point, changing only the off-diagonal
coordinate of the Cholesky factor by `t` changes the score by
`-18000t - 540.1t²`. The [benchmark](graph_plan.jl) checks this
and the derivative under each model's own parameter permutation.
It tests zero, 0.125, −0.125 and zero with the same gradient wrapper.
I ran those checks on Julia 1.10.14 with Mooncake 0.5.27,
Julia 1.11.9 with 0.5.74, Julia 1.12.7 with both versions and
Julia 1.13.5 with 0.5.74. In each case the checks passed in all
three modes with reverse AD and in the source and plan modes
with forward AD. A separate [regression](../test/model/full_normal.jl)
checks a single draw both as integer observations and as continuous
parameters.

### Sampling

The [HMC comparison](graph_plan_hmc.jl) used eight independent series of 32
states, giving 256 latent coordinates. Each draw used seven leapfrog
steps of size 0.17. After a short warmup, each timed call discarded 64
initial draws and returned 1,024 draws as a chain. Runs used paired seeds
and alternated order, with ten repetitions per mode.

Median call time was 0.603 s for source generation and
0.511 s for the plan, a ratio of 1.180×. The plan was
faster in 7 of ten pairs. Median allocations were 444.9
and 340.0 MiB respectively. The largest absolute
innovation mean was 0.0100 and innovation standard deviations ranged
from 0.9967 to 1.0035. These aggregate checks help catch a parameter
order error. They do not measure effective sample size.

## Reproduction

From the JuliaBUGS package directory, instantiate the benchmark project
on Julia 1.13. Each invocation below starts a new process. Running the
commands sequentially is fine.

```sh
julia --project=benchmark -e 'using Pkg; Pkg.instantiate()'
export OPENBLAS_NUM_THREADS=1
graph_plan_benchmark() {
    julia --startup-file=no --threads=1 --project=benchmark benchmark/graph_plan.jl --seconds=0.35 "$@"
}
compare_graph_plan_modes() {
    tag="$1"
    shift
    graph_plan_benchmark --rounds=10 --skip-graph "$@" rats pumps bones oxford epil lsat schools beetles air dogs > "${tag}1.csv"
    graph_plan_benchmark --rounds=10 --skip-graph "$@" seeds surgical_realistic magnesium salm equiv dyes stacks blockers mice kidney > "${tag}2.csv"
    graph_plan_benchmark --rounds=10 --skip-graph "$@" leuk leukfr dugongs orange_trees orange_trees_multivariate jaws birats alligators endo surgical_simple > "${tag}3.csv"
    julia --project=benchmark benchmark/summarize_graph_plan.jl "${tag}1.csv" "${tag}2.csv" "${tag}3.csv"
}
compare_graph_plan_modes reverse
compare_graph_plan_modes forward --forward
graph_plan_benchmark --rounds=10 --skip-graph dogs air beetles schools lsat epil oxford bones pumps rats > repeat1.csv
graph_plan_benchmark --rounds=10 --skip-graph kidney mice blockers stacks dyes equiv salm magnesium surgical_realistic seeds > repeat2.csv
graph_plan_benchmark --rounds=10 --skip-graph surgical_simple endo alligators birats jaws orange_trees_multivariate orange_trees dugongs leukfr leuk > repeat3.csv
julia --project=benchmark benchmark/summarize_graph_plan.jl repeat1.csv repeat2.csv repeat3.csv
graph_plan_benchmark --rounds=6 rats pumps bones oxford epil lsat schools beetles air dogs > "three1.csv"
graph_plan_benchmark --rounds=6 seeds surgical_realistic magnesium salm equiv dyes stacks blockers mice kidney > "three2.csv"
graph_plan_benchmark --rounds=6 leuk leukfr dugongs orange_trees orange_trees_multivariate jaws birats alligators endo surgical_simple > "three3.csv"
julia --project=benchmark benchmark/summarize_graph_plan.jl three1.csv three2.csv three3.csv
julia --startup-file=no --threads=1 --project=benchmark benchmark/graph_plan.jl --rounds=24 --seconds=0.75 endo leuk > endo-again.csv
graph_plan_benchmark --rounds=12 --skip-graph --with-table --with-stores coupled recurrence panel narrow_panel wide_panel
graph_plan_benchmark --rounds=12 --skip-graph --with-table --separate coupled
graph_plan_benchmark --rounds=12 --skip-graph --with-table --with-stores lsat rats epil
graph_plan_benchmark --rounds=12 --skip-graph --with-table --with-stores tree fanout ragged
graph_plan_benchmark --rounds=12 --skip-graph --with-table --with-stores dogs oxford dyes
graph_plan_benchmark --rounds=12 --skip-graph --with-table --with-stores --forward dogs oxford dyes
for run in 1 2 3
do
    julia --startup-file=no --threads=1 --project=benchmark benchmark/graph_plan.jl --rounds=16 --seconds=0.75 --skip-graph --with-table --with-stores --forward oxford > "oxford-$run.csv"
done
graph_plan_benchmark --rounds=12 --skip-graph --scalar dogs leuk leukfr
graph_plan_benchmark --rounds=12 --skip-graph --scalar --forward dogs leuk leukfr
graph_plan_benchmark --rounds=12 --skip-graph --recompute endo beetles choices2 choices8 choices32 choices64
graph_plan_benchmark --rounds=12 --rewritten --with-table --with-stores lagged staggered cascade delayed backward
graph_plan_benchmark --rounds=10 --skip-graph methadone
julia --threads=1 --startup-file=no --project=benchmark benchmark/check_graph_plan_groups.jl
julia --threads=1 --startup-file=no --project=benchmark benchmark/check_graph_plan_groups.jl --forward
julia --threads=4 --startup-file=no --project=benchmark benchmark/check_graph_plan_threads.jl
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_abi.jl
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_setup.jl --selectors
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_setup.jl --scale
```

To repeat the earlier-version comparison, instantiate on Julia 1.12.7
and run `compare_graph_plan_modes julia12` with that interpreter on
`PATH`. The measured 1.12 run used a separate local project with the
same benchmark imports. It omitted unused dependencies such as BridgeStan.
On this machine the main order used logical CPUs 1, 3 and 4, in group
order. The reversed order used 3, 4 and 1.

For the comparison across revisions, let `BASE` point to the JuliaBUGS
package directory inside the unmodified checkout. Match the Julia
and package versions above. The recorded runs used two local projects
without unused benchmark dependencies. Use matched environments for
both commands and run the same script from the modified checkout.
Only read the reference files from the local run.

```sh
julia --project="$BASE/benchmark" -e 'using Pkg; Pkg.instantiate()'
reference_dir=$(mktemp -d)
compare_graph_revisions() {
    index="$1"
    shift
    julia --startup-file=no --threads=1 --project="$BASE/benchmark" benchmark/graph_plan_upstream.jl source "$reference_dir" "$@" > "base$index.csv"
    julia --startup-file=no --threads=1 --project=benchmark benchmark/graph_plan_upstream.jl plan "$reference_dir" "$@" > "new$index.csv"
}
compare_graph_revisions 1 rats pumps bones oxford epil lsat schools beetles air dogs
compare_graph_revisions 2 seeds surgical_realistic magnesium salm equiv dyes stacks blockers mice kidney
compare_graph_revisions 3 leuk leukfr dugongs orange_trees orange_trees_multivariate jaws birats alligators endo surgical_simple
julia --project=benchmark benchmark/summarize_graph_plan.jl --unpaired base1.csv base2.csv base3.csv new1.csv new2.csv new3.csv
```

The [benchmark](graph_plan.jl) writes CSV to stdout and environment,
schedule sizes and diagnostics to stderr. For the [first-gradient
experiment](graph_plan_setup.jl), run one case and mode per process.
Repeat the following block three times.

```sh
for name in coupled recurrence panel rats beetles schools endo
do
    for mode in plan source
    do
        julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_setup.jl "$name" "$mode"
    done
done
for name in recurrence panel
do
    julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_setup.jl "$name" table
done
for mode in plan table
do
    julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_setup.jl coupled "$mode" --separate
done
```

The sampling experiment uses the test project's dependencies.

```sh
julia --project=test -e 'using Pkg; Pkg.instantiate()'
julia --threads=1 --startup-file=no --project=test benchmark/graph_plan_hmc.jl
```
