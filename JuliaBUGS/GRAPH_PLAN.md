# How JuliaBUGS runs a graph plan with Mooncake

This is the developer's guide to `JuliaBUGS.UseGraphPlan()`. It follows one
recurrence from BUGS syntax to a specialized Julia loop, explains the decisions
that led to the implementation and gives checks for changing it.

The key decision was **to preserve graph semantics while specializing how
the graph runs**. The graph fixes the meaning of each node and the order of
the parameter vector. The planner can move the work as long as producers
still run before consumers. That separation lets us improve the traversal
without having to reconstruct the original BUGS loop nest.

| To answer this question | Start here |
|---|---|
| What do I call? | [API and model lifetime](docs/src/inference/evaluation_modes.md#usegraphplan) |
| How does a legal schedule become a Julia loop? | [Worked recurrence](#a-recurrence-that-needs-a-shift) and [planner](#how-the-planner-works) |
| Why use generated functions and where does Mooncake enter? | [Execution and AD](#what-julia-and-mooncake-compile) |
| Which experiments changed the design? | [Development record](#how-the-design-evolved) |
| What should I run after an edit? | [Change checklist](#how-to-change-the-planner) |

## Try the example

From the `JuliaBUGS` package directory, with Julia 1.13 and its package
manager available, run

```sh
julia --project=benchmark -e 'using Pkg; Pkg.instantiate()'
julia --startup-file=no --project=benchmark benchmark/graph_plan_example.jl
```

The [example](benchmark/graph_plan_example.jl) checks an analytic gradient
in both Mooncake modes at a starting point, a perturbation and the original
point again. The third call can catch a stale workspace. It also checks that
the planner actually selected a repeated loop. For a compiled `graph`, the
public path is short.

```julia
using JuliaBUGS, ADTypes, LogDensityProblems, Mooncake

planned = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
target = JuliaBUGS.BUGSModelWithGradient(planned, AutoMooncake(; config=nothing))
θ = JuliaBUGS.getparams(planned)
value, gradient = LogDensityProblems.logdensity_and_gradient(target, θ)
```

Reuse `target` for subsequent proposals. Give each concurrent caller a
separate wrapper. After conditioning, fixing, changing the observations or
switching the parameter space, obtain the current model and prepare a new
wrapper. Recompile when an input changes the graph. Use `AutoMooncakeForward`
for forward AD. Other AD backends cause the wrapper to switch to ordinary
graph evaluation with a warning.

### Choosing the mode

On Julia 1.13.5 with Mooncake 0.5.74, the plan ran warm reverse-mode
density and gradient calls **1.67× as fast** as generated code by geometric
mean over 30 continuous models. The ratio against an unmodified checkout
of JuliaBUGS was 1.61×. Warm results assume the model and wrapper already
exist. In fresh processes, six of seven example models took longer to
reach the first gradient with the plan. Short runs can therefore favor
generated code. On ten of the 30 models, density alone was also slower.

For example, the first gradient on Schools cost an extra 7.82 s and
each later gradient saved about 688 µs. Dividing those quantities gives
roughly 11,400 calls to break even. For Rats the estimate was 666,000.
These estimates depend on hardware and compilation history. See the
[measurement protocol and full results](benchmark/graph_plan_schedules.md),
including the separate upstream comparison and repeats with reversed
preparation order.

## A recurrence that needs a shift

Take `prev = [1, 1, 2, 3, …, N-1]` as input data. The example program is

```julia
@bugs begin
    x[1] ~ dnorm(0, 1)
    for i in 1:N
        mu[i] = x[prev[i]] / 4
    end
    for j in 1:(N - 1)
        x[j + 1] ~ dnorm(mu[j] + mu[j + 1], 1)
    end
end
```

Write `M[i]` for computing a mean and `D[j]` for reading the proposed
`x[j+1]`, scoring it and making it available to later means. During a
density call a latent node uses a supplied proposal. No random draw is
needed. The initial `x[1]` is separate.

The graph of **occurrences** is acyclic. The graph of **kernels** has a
cycle. Each `D[j]` needs `M[j]` and `M[j+1]`. It also supplies `M[j+2]`
when that row exists. Completing either entire loop before starting the
other would read a missing value. Pairing operations at the same index
would read `M[j+1]` too soon.

For `N = 4` a legal order after `x[1]` is

```text
                first round    second round   third round
time   2        4     5        6     7        8     9
step   M[1]     M[2]  D[1]     M[3]  D[2]     M[4]  D[3]
writes mu[1]    mu[2] x[2]     mu[3] x[3]     mu[4] x[4]
```

Only the first mean has to be peeled off. The remaining loop has this
shape, with the original parameter spans attached to the draws.

```text
evaluate x[1]
evaluate M[1]
for j = 1, …, N-1
    evaluate M[j+1]
    evaluate D[j]
end
```

An interior mean is consumed twice, so replacing every mean by a private
scalar for the next draw would be wrong. This example separates two
decisions the optimizer makes independently, loop fusion and store removal.

### Deriving the shift from actual edges

Within a component with `K` kernels, number each kernel's occurrences in
their graph order starting at 1. These row numbers can differ from the
program's subscripts. Give row `i` of kernel `a` a time `K*i + p[a]`.
For an edge from `(a,i)` to `(b,j)`, strict precedence is equivalent to

```text
K*i + p[a] < K*j + p[b]
p[b] ≥ p[a] + K*(i-j) + 1
```

For a fixed ordered pair of kernels, keep the maximum `i-j`. Every weaker
bound then follows. In this example `K=2`. The edge `M[j+1] → D[j]` gives
`p[D] - p[M] ≥ 3`. The return edge `D[j] → M[j+2]` gives the matching
upper bound of 3. Taking phases 0 and 3 gives the times 2, 4, 5, 6, 7,
8 and 9 in the diagram.

Any feasible phases would give an order, but choosing the earliest start
for each stream can leave little common work. Normalize the first complete
round to 1. Substitution of `q[a] = K-1-p[a]` reverses the constraints.
The least nonnegative feasible `q` minimizes the number of skipped rows
`floor(q[a]/K)` in every stream. The shortest remaining stream determines
the number of complete rounds. This maximizes complete rounds **for these
fixed stream orders and this family of clocks**. It does not minimize
machine time over all permutations.

[phases.jl](src/model/graph_plan/phases.jl) computes the bounds, runs at
most `K` Bellman–Ford passes over the distinct pairs, then sorts by phase
within a round. With `B` distinct pairs, relaxation costs `O(KB)` after
scanning edges and uses `O(B+K)` space for the bounds and solver. The
graph, position maps and candidate rows take additional space. An overflow,
a positive cycle or fewer than two complete rounds discards this candidate.
The planner checks the resulting order against the original edges,
including the prefix and suffix retained in graph order.

## How the planner works

The construction path is [`_graph_plan` and `_plan_batches`](src/model/graph_plan/schedule.jl).
Planning can inspect the complete graph once. Evaluation should not need
to ask the graph which function to invoke at each step.

```text
graph + parameter space
    │
    ├─ active occurrences in graph order ──► fixed parameter spans
    │
    └─ group by node type ──► graph of kernels ──► ordered components
                                                        │
                    independent loop, repeated loop, or selector table
                                                        │
                     verified rows, strides and parameter offsets
                                                        │
                         tuple of typed batches + writable fields
                                      ┌─────────────────┴─────────────┐
                              density specialization          Mooncake preparation
                                      │                               │
                            scalar log density             value and gradient
```

### 1. Assign coordinates before moving any work

Walk `graph_evaluation_data.sorted_nodes`. Skip generated quantities and
fixed parameters. Keep observations for their likelihood terms. Each
active model parameter owns a contiguous span in the current parameter
space. A vector-valued node's width can change when transformed, such as a
three-component simplex represented by two coordinates. Keep the entire
span together, including any zero-width records.

At evaluation, a parameter step reads that span, reconstructs the value
and applies the inverse link and its log Jacobian once if required. A
deterministic step writes its result. An observation contributes to the
likelihood. The separate prior and likelihood totals are added at the end.
Changing execution order never renumbers the graph's proposal vector.

### 2. Group by executable operations

A [`_PlanNode`](src/model/graph_plan/records.jl) has a role, function,
variable name, loop bindings and optional span. Its concrete Julia type
identifies a kernel. Variable names, optic types and function types affect
specialization. Loop lengths and offsets ordinarily stay in the values.

The [compiler pass](src/compiler_pass.jl) also recognizes families of
expressions that differ only in integer literals in array subscripts.
It factors those literals into a tuple stored in `_BoundIndices` and
compiles one shared function. It keeps the original expression for
dependency analysis. Expression keys distinguish leaves such as `1` and
`1.0` because they can dispatch to different Julia methods.

### 3. Order the components

Collapse edges between occurrences to edges between distinct kernels.
Compute strongly connected components, then topologically sort the
condensed graph. All external predecessors of a component have run by
the time it starts. Edges between occurrences within a single kernel
still matter, so a standalone kernel keeps its graph subsequence.

For a component with several kernels the planner tries the following.

1. **Levels.** In graph order, label each occurrence one above the
   maximum level of its internal parents. Nodes at the same level are
   independent. For equal stream counts, look for matching blocks and
   verify that levels never decrease across the blocks. If possible,
   check a row-wise order by inspecting both endpoints of every edge.
2. **Phases.** Try the constant offsets derived above, including streams
   of different lengths. Keep the graph subsequence on either side of
   the common interval.
3. **Selectors.** Keep an explicit `(kernel, row)` table in the original
   component order. Even an irregular component can keep typed kernels.

This last path is important for coverage. Failure to find a regular
schedule only affects how the component runs. An invalid input graph,
such as a genuine cycle, fails earlier.

### 4. Remove redundant work under explicit guards

| Opportunity | Guard and action |
|---|---|
| Compact iteration | Try a linear record, then a rectangle. Reconstruct every original record including indices, lexical bindings and span. Keep explicit records on mismatch. |
| Private intermediate | A deterministic scalar has exactly one consuming neighbor and every access selects that same scalar. Delay the producer to its consumer if needed. Forward a `Float64` into a matching array representation. Preserve ordinary storage semantics for widening or conversion. |
| Several independent probabilities | For long rectangular rows of private producers with `exp` or `ilogit`, compute small groups before scoring read-only observations in their original order. Producers cannot read the destination array. The thresholds are empirical. |
| Repeated sum or mean | The [reduction pass](src/model/graph_plan/reductions.jl) checks the function identity, slice, writes and all uses of the input. Reuse a total within the current batch or row. Recompute on the next proposal. |
| Identical distribution | When the function is invariant across the batch and reads neither loop variables nor its output, construct the distribution once. For eligible full normals score several columns with one triangular solve. |

For a row of `K` probabilities that each divide by the same sum of `K`
weights, reuse cuts the reduction cost from quadratic to linear. The graph
still stores the original edges. Likewise, compressing the schedule does
not release the graph, the proposal vector or Mooncake's reverse tape.

## What Julia and Mooncake compile

The hot path lives in [graph_plan.jl](src/model/graph_plan.jl). A tuple
of batches exposes a fixed sequence of concrete types to Julia. For a
repeated group, `@generated _run_batch` emits a call per kernel with a
constant tuple field index. The loop trip count stays dynamic. For a
selector table the generated code branches on the selector and each arm
has a constant field index. For more than 32 top-level groups,
`_run_wide_plan` emits direct field accesses to avoid recursive tuple
slicing. The generators specialize on types without reading model data
or executing user functions during generation.

**Density calls.** Newly compiled node functions may be newer than the
caller's Julia world. The [opaque closure wrapper](src/opaque_closure.jl)
obtains typed IR for the traversal at the current world and caches a
`Core.OpaqueClosure` per argument signature. It retains an ordinary
Julia callable. On serialization the implementation can rebuild execution
state in the loading process.

**Gradient calls.** [Gradient preparation](src/model/logdensityproblems.jl)
passes a callable plan and workspace to AbstractPPL. Mooncake differentiates
the numerical Julia code. The [Mooncake extension](ext/JuliaBUGSMooncakeExt.jl)
marks scheduling records and selected read-only data lookups as constant.
A data lookup can return a constant even when its result is multiplied
by a parameter. The multiplication still differentiates with respect to
that parameter.

Only a fully overwritten floating-point array that cannot read its
initial destination qualifies for the reusable write buffer. Mixed arrays
need their unmodified observations and fixed entries on every call. The
plain density path makes private copies of writable fields. The public
gradient interface also returns an independent gradient so the next call
cannot overwrite it. Code working directly with a prepared cache must
respect the lifetime of borrowed results.

## How the design evolved

These are the experiments that changed implementation decisions. The
[first report](benchmark/graph_plan.md) records earlier prototypes.
The [current report](benchmark/graph_plan_schedules.md) measures the
result after the scheduling and numerical changes.

### Establish a reference before optimizing

First compare ordinary graph evaluation, generated source and a typed
traversal on the same proposal. This required a parameter mapping.
Source generation changed flat order in 25 of 35 layout comparisons.
Matching the same position in two vectors could compare different
parameters. The benchmark matches the variable name and coordinate
within the block, then maps the gradient back. It also asserts the
requested mode is active, so source fallback cannot silently become a
timing for generated code.

### Find the sources of dynamic dispatch

The first grouped version retained a selector for cyclic kernel groups.
Indexing a heterogeneous tuple with a runtime integer gave an inferred
result of `Any` on a ring of 34 series. Constant-index branches restored
a `Float64` result. On a separate 48-prior model, repeated `Base.tail`
left 16 generic calls in optimized LLVM. That motivated the wide-tuple
generator. See the [IR inspection procedure](benchmark/graph_plan.md#inspecting-a-graph-specialization).

There was a second cost. Even a type-stable traversal could ask Mooncake
to compile many similar transitions. Sharing the indexed function in
the coupled example cut the median time to the first gradient from
135.71 s to 15.79 s. It improved warm time too, despite storing a larger
schedule.

### Test the ABI hypothesis

I compared Julia vectors, Julia `Memory`, raw pointers and a
[`@cfunction` callback](benchmark/graph_plan_abi.jl). The callback used
the same prepared reverse cache and rooted buffers. Across five models
it ran at 0.791× to 1.078× the speed of a Julia call writing into a
preallocated output. Both allocated the same number of bytes. I kept the
Julia interface. Calling through an internal method-instance pointer
would add a version and lifetime dependency without a demonstrated gain.

### Measure changes separately

The [benchmark driver](benchmark/graph_plan.jl) has controls for each
major change. On a 64 × 32 panel, a table took 119.69 µs, the planned
loop keeping ordinary stores took 110.15 µs, and direct forwarding
reduced that to 74.72 µs. The retained schedule shrank from 222,416
bytes to 224 bytes. On the 64-choice example, reusing the denominator
cut the planned gradient from 7.85 ms to 0.465 ms.

| Flag | Question the control answers |
|---|---|
| `--with-table` | What happens with selector tables and explicit rectangular records? |
| `--with-stores` | What changes when private values are written and read normally? |
| `--scalar` | What does grouping add over one forwarded probability at a time? |
| `--separate` | What is the cost of keeping distinct node functions? |
| `--recompute` | How much does reusing reductions save? |
| `--rewritten` | How does this graph compare with a hand rewrite that permits source generation? |

An early version lost to generated code in forward mode on Dogs.
Grouping independent probabilities recovered much of the lost performance.
Across two Julia versions, three models and both AD modes, the grouped
version beat scalar forwarding in 129 of 144 paired rounds. On Oxford,
three longer forward-mode reruns gave ratios close to one. The report
retains the slow original measurement.

### Use an independent derivative

Graph and generated code could agree on a wrong gradient. For the
BiRats example, a diagonal Cholesky factor triggered a triangular solve
path that lost the derivative of a lower off-diagonal entry. The exact
score change at the test point is `-18000t - 540.1t²`. The derivative at
zero is therefore `-18000`. On Julia 1.11 and 1.12 the [scoring helper](src/model/utils.jl)
uses the three-argument solve to respect the specified triangle.
The [minimal reproducer](benchmark/graph_plan_schedules.md#a-derivative-can-be-wrong-in-two-evaluators)
and [Julia regression](test/model/full_normal.jl)
test different parts of this failure. This shared scoring change is also
why the benchmark includes an unmodified upstream checkout.

## How to change the planner

1. Record a minimal program where the current schedule misses an
   opportunity. Inspect `planned.evaluation_mode.plan.batches`. These
   internal types are diagnostic tools and can change.
2. State which dependency, storage or purity condition makes the change
   sound. Include a nearby negative example. A second consumer, dynamic
   index, missing cell or changed parameter width often exposes a bad rule.
3. Keep a conservative fallback and verify the emitted records against
   original occurrences. Add a [regression](test/model/graph_plan.jl).
4. Compare graph order, scores and gradients at more than one proposal.
   Test the same cache after a perturbation. Check the mode actually in use
   and include an independent numerical reference.
5. Separate construction, first use, warm calls and retained data. Rotate
   timing order. Compare against generated code and the graph. If source
   generation falls back, report the fallback and label any hand rewrite.

Use the repository's test runner with an explicit group or file. From
the package directory, these commands exercise the main evaluator, the
numerical reference and a short performance comparison.

```sh
julia --project=. -e 'using Pkg; Pkg.test(; test_args=["model/graph_plan.jl"])'
julia --threads=1 --project=benchmark benchmark/validate_graph_plan.jl rats
julia --threads=1 --project=benchmark benchmark/graph_plan.jl --rounds=3 --seconds=0.2 --skip-graph rats pumps > short.csv
julia --project=benchmark benchmark/summarize_graph_plan.jl short.csv
```

Use the [full protocol](benchmark/graph_plan_schedules.md#reproduction)
for performance claims.
