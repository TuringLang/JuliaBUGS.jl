# Graph plans with Mooncake

See [the current implementation and measurements](graph_plan_schedules.md)
for the repeated schedules, shared node functions and matrix compression.
The results below describe the original graph plan and earlier experiments.
The benchmark commands now run the current implementation.

Across 30 continuous BUGS models in volumes 1 and 2, `UseGraphPlan()`
gave a **1.41× geometric mean speedup** over source generation for warm
`logdensity_and_gradient` calls with reverse-mode Mooncake. In the
[ten-round comparison](#ten-rounds-per-model) the median speedup was 1.27×.
The plan had a lower median time on all 30 models and allocated **82.5%
fewer bytes** by geometric mean. Endo was effectively tied. The plan also
sped up a [large hierarchical example](#a-large-hierarchical-model) by
1.52× and an [end-to-end HMC run](#end-to-end-hmc) by 1.24×.

The benefit comes from repeated gradient evaluations. Density alone had
a median speedup of 1.02×, with 18 of 30 models favoring the plan.
[Preparing a first gradient](#density-alone-and-preparation) took longer
for the plan in fresh processes on Rats and Schools. The default remains
`UseGraph()`. See the [usage example](../docs/src/inference/evaluation_modes.md#usegraphplan).

Two earlier six-round runs gave geometric mean speedups of **1.40×** and
**1.42×** for reverse gradients. Both had a median speedup of 1.26× and
each favored the plan on 29 of 30 models. The first set of tables below
reports the first run. For the nine examples in `run_benchmarks.jl`, it
also measures the ordinary graph. All three evaluators start from the
same compiled graph.

## What gets compiled

The plan keeps the compiled graph's node functions and flat parameter offsets.
The first version grouped nodes by concrete Julia types, ordered groups by
dependency and kept graph order inside cycles between groups. Inference can
specialize each group while the loop counts and offsets stay runtime values.
Groups that must run in alternating order use a generated branch per kernel.
Each branch selects a fixed tuple field, so the Julia compiler can infer
which node function to call even though the order is data.
Repeated draws from one multivariate normal can share a matrix solve.

Mooncake differentiates the typed traversal and the distribution functions.
The extension excludes read-only scheduling metadata and scalar reads of
constant data from differentiation. Each prepared gradient wrapper owns its
work arrays. Buffers are reused for indexed fields that the plan writes in
full. Partly observed arrays are copied for each evaluation.

The 30 model schedules had 2 to 24 groups, with a median of six. Their
median retained size was 2,684 bytes, ranging from 104 to 320,232 bytes
according to `Base.summarysize(plan)`. LSAT was largest because this version
stored tables for two-dimensional indices. Verified regular one-dimensional loops
can store strides and counts instead. These sizes exclude the original graph,
input arrays, machine code and gradient caches.

## Reproduce

Use the `JuliaBUGS/` package directory of this checkout. Julia 1.13
resolves the local package from the benchmark project's `[sources]` entry.

```sh
julia --project=benchmark -e 'using Pkg; Pkg.instantiate()'
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan.jl > timings.csv
```

For a shorter comparison, use `--skip-graph` to omit the ordinary graph timing
and list the cases to run. The graph still supplies reference densities.
Pass `--forward` to compare the two modes with forward-mode Mooncake.
This also omits the ordinary graph timing because that mode would switch to
source generation for forward-mode Mooncake.
`recurrence` is a separate 500-step Gaussian chain with alternating deterministic
and stochastic nodes. The benchmark also logs the group count and the size of
each schedule to stderr.

```sh
julia --threads=1 --project=benchmark benchmark/graph_plan.jl --skip-graph rats pumps recurrence
```

Each CSV row records the median of one Chairmarks run. The summaries use the
median across six rounds, rotating the measurement order. Each run requests
0.2 seconds of sampling. The benchmarks use the initial parameters.
Times are in nanoseconds in the CSV and microseconds in the tables. Gradient timings include
the density and the returned gradient copy. Bytes measure allocations per warm
call and exclude the memory retained by each prepared evaluator.

## Correctness checks

Source generation can change the order of the flat parameter vector.
The benchmark matches variable names and all their coordinates, checks
the initial values, then compares densities and individual gradient components
at both the initial point and a deterministic perturbation. It stops on
an unexpected fallback, non-finite result or mismatch. Relative and absolute tolerances
are 1e-9 for densities and 1e-7 for gradient components. At each point
the benchmark also compares a directional derivative against a five-point
stencil on ordinary graph densities, with both tolerances set to 1e-6.

Run the independent checks separately on Julia 1.13.5. An optional list of
example names restricts the run to those models.

```sh
julia --threads=1 --startup-file=no --project=benchmark benchmark/validate_graph_plan.jl
```

This check covered all 34 examples in volumes 1 and 2. Both
parameter spaces preserved the graph's parameter order and agreed with the
ordinary graph at the initial values and on perturbations. Discrete coordinates
were held fixed for continuous perturbations. A separate perturbation of all
coordinates also checked that invalid discrete inputs raised the same errors.

For the 30 continuous models, the check compared the planned reverse gradient with
independent derivatives at the initial point and the benchmark perturbation.
The reference was ForwardDiff on the ordinary graph for 27 models, analytic
derivatives for Bones, and a five-point stencil for Leuk and Leukfr. Across the
60 vectors the largest component error divided by
`max(1, abs(reference))` was below 6e-10. The four models with discrete
latent variables (Biopsies, Cervix, Eyes and Hearts) were checked for density
only.

The independent sweep passed 798 assertions. Separate package tests covered
both front ends, both Mooncake directions, transformed and constrained
parameters, fixed and observed values, mode switches and serialization.
The two overlapping runs below passed 6,427 and 1,021 checks respectively,
including subprocess checks. The second run followed the change to how
source generation matches graph nodes.

```sh
julia --threads=2 --project=. -e 'using Pkg; Pkg.test(; test_args=["log_density","serialization","elementary","opaque_closure.jl"])'
julia --threads=2 --project=. -e 'using Pkg; Pkg.test(; test_args=["compilation_source_gen","model_operations","model/graph_plan.jl","serialization"])'
```

In a separate two-process check, the writer saved a prepared model and
gradient wrapper with a fixed array element, an updated scalar observation
and the order inherited from source generation. The reader recovered the
parameter vector, density and gradient, with fresh execution caches. A
four-thread check also matched 768 shared density calls and 192 gradients
per Mooncake direction with one wrapper per task.

## Reverse-mode density and gradient

The ratio is the generated time divided by the planned time.
A ratio above 1 favors the plan.

| Model | Parameters | Graph (µs) | Generated (µs) | Plan (µs) | Ratio | Generated bytes | Plan bytes |
|---|---:|---:|---:|---:|---:|---:|---:|
| rats | 65 | 7,720 | 12.37 | 10.71 | 1.15× | 6,784 | 656 |
| pumps | 12 | 688.3 | 2.36 | 1.91 | 1.23× | 1,552 | 240 |
| bones | 13 | 34,660 | 351.1 | 282.4 | 1.24× | 304,800 | 270,432 |
| oxford | 244 | 33,739 | 64.12 | 62.71 | 1.02× | 18,848 | 2,240 |
| epil | 303 | 18,726 | 48.24 | 39.35 | 1.23× | 26,984 | 10,312 |
| lsat | 1006 | 187,388 | 343.2 | 324.7 | 1.06× | 153,544 | 8,312 |
| schools | 133 | 119,977 | 924.3 | 375.3 | 2.46× | 404,688 | 31,136 |
| beetles | 2 | 589.8 | 4.59 | 4.40 | 1.04× | 5,520 | 4,512 |
| air | 5 | 488.7 | 1.75 | 0.98 | 1.78× | 1,408 | 176 |

For warm reverse-mode density and gradient calls the geometric mean
of the ratios was **1.30×** against generated evaluation and
**359×** against ordinary graph evaluation.
The plan had the lowest median time on all nine examples. Small differences
can change sign across runs.
The geometric mean of per-model allocated bytes was 81% lower
than with generated evaluation.

## Density alone and preparation

| Model | Graph (µs) | Generated (µs) | Plan (µs) | Graph setup (s) | Generated setup (s) | Plan setup (s) |
|---|---:|---:|---:|---:|---:|---:|
| rats | 68.39 | 1.63 | 1.78 | 66.9 | 10.5 | 14.0 |
| pumps | 10.03 | 0.54 | 0.55 | 16.5 | 5.1 | 5.8 |
| bones | 343.1 | 39.73 | 39.42 | 19.5 | 8.2 | 8.0 |
| oxford | 238.8 | 17.92 | 17.43 | 36.4 | 6.9 | 14.8 |
| epil | 257.3 | 11.43 | 10.20 | 55.1 | 12.9 | 20.3 |
| lsat | 2,047 | 85.59 | 84.44 | 20.5 | 11.9 | 7.2 |
| schools | 1,289 | 86.19 | 49.04 | 91.6 | 23.8 | 25.0 |
| beetles | 6.10 | 0.96 | 0.88 | 15.1 | 5.4 | 7.3 |
| air | 5.87 | 0.33 | 0.34 | 14.7 | 5.7 | 7.5 |

For density alone the geometric mean of generated time divided by planned
time was 1.08×. The median setup cost across examples was
8.0 s for the plan and 8.2 s for generated evaluation.

The setup columns add the CSV's `setup_seconds` (mode selection and gradient
wrapper construction) and `first_gradient_seconds` (the first call to
`logdensity_and_gradient`).
They exclude the common model compilation and include the JIT work triggered
during those steps. The graph runs first, then the other two modes alternate
which is prepared first across models. These are single observations in one
process. Later evaluations can reuse compilation work from earlier ones.

A separate run used a fresh Julia process for each model and mode. Elapsed
time covers selecting the mode, constructing the wrapper, obtaining parameters
and taking one gradient. It excludes package loading and compiling the common
graph. For Rats the plan took 22.2 s and generated evaluation took 21.9 s.
For Schools the plan took 91.9 s and generated evaluation took 81.4 s. These
are single measurements. Reuse the prepared wrapper across many calls.

For an estimate of when the extra setup pays off, divide the setup
difference by the time saved per call. In those same fresh processes
the warm gradient saved 2.13 µs on Rats and 604 µs on Schools. This puts
the crossover near 166,000 gradient calls for Rats and 17,300 for Schools.
Rats in particular had a setup difference of only 0.36 s, so measure this
on your own system if the first run matters.

The setup and first-call measurements above preceded a further improvement
to switching into source generation. JuliaBUGS now puts the active graph
nodes in a set to filter the new parameter order. The previous linear
search for every node was quadratic in the graph size. On a standalone
8,192-node ordering check the two filters returned identical results,
allocating 0.61 MB for set lookup and 537 MB for repeated scans. The
change affects preparation only.

I repeated the fresh-process comparison after changing that filter. Rats
took **22.6 s with the plan and 20.1 s with generation** to prepare and
return the first gradient. Schools took **78.4 s and 74.7 s** respectively.
Each run started after the common graph was built. Differences between
the runs reflect both the implementation change and timing variation.

The benchmarks used JuliaBUGS 0.18.3 based on `f205dbe` with this change,
Julia 1.13.5, Mooncake 0.5.74, AbstractPPL 0.15.7, ADTypes 1.25.0 and
Chairmarks 1.3.1 on a Linux AMD EPYC 9V74 virtual machine. Each process
used one Julia thread and one BLAS thread. Other work ran on the VM on
separate cores. Small timing differences are sensitive to load.

## Forward-mode Mooncake

Run the same benchmark with `--forward` for `AutoMooncakeForward()`.
Ordinary graph mode normally redirects this backend to source generation,
so only the plan and generated evaluator are timed here.

| Model | Generated (µs) | Plan (µs) | Ratio | Generated bytes | Plan bytes |
|---|---:|---:|---:|---:|---:|
| rats | 329.8 | 300.1 | 1.10× | 564,352 | 324,112 |
| pumps | 34.11 | 32.34 | 1.05× | 35,776 | 29,360 |
| bones | 1,486 | 1,422 | 1.05× | 3,134,352 | 3,111,136 |
| oxford | 12,791 | 13,825 | 0.93× | 5,423,840 | 2,795,456 |
| epil | 10,787 | 10,624 | 1.02× | 8,021,992 | 5,003,464 |
| lsat | 179,073 | 169,134 | 1.06× | 163,926,232 | 66,797,240 |
| schools | 47,475 | 12,883 | 3.69× | 44,582,448 | 10,471,656 |
| beetles | 8.15 | 8.02 | 1.02× | 9,776 | 9,616 |
| air | 12.34 | 11.30 | 1.09× | 14,304 | 12,208 |

The geometric mean of the forward-mode ratios was 1.19×.
The plan took less time on eight of the nine models and allocated fewer
bytes on all nine. Forward-mode Oxford took about 8% longer on the plan.

## Additional reverse-mode examples

These are the other continuous examples from volumes 1 and 2. This run omits
the timing of ordinary graph gradients. It uses the same points, checks, six
rounds and alternating preparation order as the main comparison.

```sh
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan.jl --skip-graph \
    dogs seeds surgical_realistic magnesium salm equiv dyes stacks blockers \
    mice kidney leuk leukfr dugongs orange_trees orange_trees_multivariate \
    jaws birats alligators endo surgical_simple > more.csv
```

| Model | Generated (µs) | Plan (µs) | Ratio | Generated bytes | Plan bytes |
|---|---:|---:|---:|---:|---:|
| dogs | 48.59 | 36.78 | 1.32× | 19,032 | 12,368 |
| seeds | 6.82 | 5.27 | 1.30× | 2,192 | 352 |
| surgical_realistic | 3.51 | 2.97 | 1.18× | 1,584 | 256 |
| magnesium | 40.64 | 36.64 | 1.11× | 11,632 | 2,400 |
| salm | 3.20 | 2.56 | 1.25× | 2,048 | 320 |
| equiv | 3.17 | 2.16 | 1.47× | 2,256 | 256 |
| dyes | 1.88 | 1.38 | 1.37× | 864 | 208 |
| stacks | 2.75 | 1.81 | 1.52× | 2,592 | 272 |
| blockers | 11.82 | 13.30 | 0.89× | 3,888 | 608 |
| mice | 18.99 | 15.99 | 1.19× | 3,456 | 1,840 |
| kidney | 21.52 | 17.19 | 1.25× | 6,896 | 2,384 |
| leuk | 70.76 | 56.66 | 1.25× | 32,248 | 384 |
| leukfr | 78.33 | 60.09 | 1.30× | 33,176 | 576 |
| dugongs | 4.11 | 2.52 | 1.63× | 1,776 | 176 |
| orange_trees | 6.38 | 5.01 | 1.27× | 3,792 | 416 |
| orange_trees_multivariate | 71.97 | 37.04 | 1.94× | 50,768 | 25,088 |
| jaws | 218.1 | 37.19 | 5.86× | 179,136 | 31,872 |
| birats | 249.1 | 90.00 | 2.77× | 162,480 | 22,800 |
| alligators | 7.65 | 5.96 | 1.28× | 4,256 | 1,456 |
| endo | 143.3 | 132.8 | 1.08× | 132,928 | 114,336 |
| surgical_simple | 4.19 | 3.03 | 1.38× | 1,088 | 240 |

For these 21 cases the geometric mean of the ratios was 1.45×. The plan
allocated fewer bytes for all 21 and had a lower median time for 20.
Blockers had the highest relative cost for the plan, with three of six
rounds favoring each mode.

## Replication

I repeated the benchmark in fresh processes after adding the generated
helpers for wide and interleaved tuples. This run also preceded the
set-based layout change. Each pair of evaluators was timed on the same
CPU. Other tests ran on the VM, including on CPUs sharing cache.

| Measurement | First run | Second run |
|---|---:|---:|
| Reverse gradient, 30 models, generated / plan | 1.40× | 1.42× |
| Lower planned gradient time | 29/30 | 29/30 |
| Fewer bytes per planned gradient | 30/30 | 30/30 |
| Density only, 30 models, generated / plan | 1.09× | 1.11× |
| Reverse gradient, first nine, graph / plan | 359× | 434× |
| Reverse gradient, first nine, generated / plan | 1.30× | 1.33× |
| Forward gradient, first nine, generated / plan | 1.19× | 1.32× |
| Lower planned forward gradient time | 8/9 | 7/9 |

Each ratio is a geometric mean across models. For reverse gradients, 28
models favored the plan in both runs. Blockers went from 0.89× to 1.07×
and Bones went from 1.24× to 0.99×. In forward mode, Oxford favored
generated evaluation twice and Beetles did so in the second run.

## Ten rounds per model

For a longer comparison on the original implementation, I gave each process
a different L2 cache as reported by Linux. I used one Julia thread and
one BLAS thread per process. Each model had ten rounds, alternating which
mode was timed first. The sampling budget was 0.35 s per measurement.
The ordinary graph supplied reference densities and directional derivatives.
Only the plan and generated evaluation were timed.

To reproduce, run the code below in the benchmark environment. Use one
fresh process per group. The first group is the nine default examples
followed by Dogs. The second and third groups continue in the order of
the additional examples above. The forward comparison uses the nine
default examples in a fourth process.

```julia
include("benchmark/graph_plan.jl")
BLAS.set_num_threads(1)
groups = (
    (benchmark_examples..., :dogs),
    (:seeds, :surgical_realistic, :magnesium, :salm, :equiv, :dyes,
     :stacks, :blockers, :mice, :kidney),
    (:leuk, :leukfr, :dugongs, :orange_trees, :orange_trees_multivariate,
     :jaws, :birats, :alligators, :endo, :surgical_simple),
    benchmark_examples
)
group = 1  # Choose 1, 2, 3 or 4 in each fresh process.
for (i, name) in enumerate(groups[group])
    compare_modes(name; seconds=0.35, rounds=10, include_graph=false,
                  source_first=iseven(i), forward=group == 4)
    GC.gc()
end
```

### Reverse-mode measurements

These timings include both the density and its gradient. Each ratio is the
median generated time divided by the median planned time. Values above 1
favor the plan. The last column counts paired rounds in which the plan took
less time.

| Model | Generated (µs) | Plan (µs) | Ratio | Rounds favoring plan |
|---|---:|---:|---:|---:|
| rats | 12.40 | 10.50 | 1.182× | 8/10 |
| pumps | 2.34 | 1.95 | 1.204× | 10/10 |
| bones | 332.08 | 279.96 | 1.186× | 10/10 |
| oxford | 62.78 | 60.07 | 1.045× | 9/10 |
| epil | 46.77 | 38.87 | 1.203× | 10/10 |
| lsat | 338.04 | 325.91 | 1.037× | 8/10 |
| schools | 920.55 | 389.78 | 2.362× | 10/10 |
| beetles | 4.19 | 3.84 | 1.090× | 7/10 |
| air | 1.60 | 0.97 | 1.644× | 10/10 |
| dogs | 50.67 | 37.43 | 1.354× | 10/10 |
| seeds | 6.88 | 5.26 | 1.308× | 10/10 |
| surgical_realistic | 3.49 | 3.05 | 1.145× | 10/10 |
| magnesium | 39.39 | 36.57 | 1.077× | 10/10 |
| salm | 3.30 | 2.54 | 1.300× | 10/10 |
| equiv | 2.92 | 2.20 | 1.329× | 10/10 |
| dyes | 1.82 | 1.36 | 1.339× | 9/10 |
| stacks | 2.60 | 1.82 | 1.429× | 9/10 |
| blockers | 11.72 | 10.57 | 1.109× | 9/10 |
| mice | 18.67 | 16.05 | 1.163× | 10/10 |
| kidney | 22.20 | 17.57 | 1.264× | 9/10 |
| leuk | 72.19 | 55.77 | 1.294× | 10/10 |
| leukfr | 78.66 | 59.91 | 1.313× | 10/10 |
| dugongs | 3.06 | 2.57 | 1.191× | 10/10 |
| orange_trees | 6.48 | 5.08 | 1.275× | 10/10 |
| orange_trees_multivariate | 68.62 | 39.07 | 1.756× | 10/10 |
| jaws | 224.91 | 39.58 | 5.682× | 10/10 |
| birats | 227.72 | 46.51 | 4.896× | 10/10 |
| alligators | 7.25 | 5.72 | 1.267× | 10/10 |
| endo | 138.80 | 137.87 | 1.007× | 5/10 |
| surgical_simple | 5.20 | 3.04 | 1.710× | 10/10 |

The plan took less time in 283 of 300 pairs and in every round on 21
models. The geometric mean speedup was 1.41× over all 30 and 1.28× over
the first nine. Each model allocated fewer bytes for the plan, with a
geometric mean reduction of 82.5% across all 30.

The smallest differences were on Endo, LSAT and Oxford. Endo split the
ten rounds evenly. The largest speedups came from models with repeated
multivariate normal draws, including Jaws and BiRats. Excluding the four
cases with the shared matrix changes (Jaws, BiRats, Schools and multivariate
Orange Trees), the other 26 models had a geometric mean speedup of 1.24×
for reverse gradients and 1.02× for density alone.
For a comparison with the original code for those four models, see the
[upstream measurements](#checks-against-upstream-and-other-julia-versions).

### Forward-mode measurements

| Model | Generated (µs) | Plan (µs) | Ratio | Rounds favoring plan |
|---|---:|---:|---:|---:|
| rats | 329.01 | 297.76 | 1.105× | 10/10 |
| pumps | 34.69 | 32.45 | 1.069× | 10/10 |
| bones | 1,353.26 | 1,390.51 | 0.973× | 0/10 |
| oxford | 11,981.74 | 12,350.25 | 0.970× | 1/10 |
| epil | 8,157.25 | 7,017.73 | 1.162× | 10/10 |
| lsat | 180,362.59 | 157,698.95 | 1.144× | 8/10 |
| schools | 54,237.02 | 13,962.18 | 3.885× | 10/10 |
| beetles | 12.00 | 8.31 | 1.444× | 10/10 |
| air | 13.13 | 10.90 | 1.204× | 8/10 |

For the nine examples, the forward gradient had a geometric mean speedup
of 1.29× and a median speedup of 1.14×. The plan was faster in 67 of
90 pairs and had lower median times on seven models. Bones and Oxford
took about 3% longer with the plan. All nine allocated fewer bytes with
the plan, with a geometric mean reduction of 38.8%.

## Longer runs on selected cases

Twelve more rounds with a 0.5 s sampling budget per measurement gave the
following times. These follow-up results are separate from the summary
above. Each comparison prepared the modes once and alternated the timing
order. The recurrence has 500 latent variables and alternating node types.

| Model | Mooncake | Generated (µs) | Plan (µs) | Ratio | Rounds favoring plan |
|---|---|---:|---:|---:|---:|
| blockers | Reverse | 11.53 | 10.47 | 1.10× | 12/12 |
| lsat | Reverse | 342.0 | 329.8 | 1.04× | 11/12 |
| oxford | Reverse | 61.89 | 60.99 | 1.015× | 11/12 |
| oxford | Forward | 13,138 | 13,885 | 0.95× | 3/12 |
| recurrence | Reverse | 23.63 | 22.46 | 1.05× | 12/12 |

Blockers changed rank. Oxford remained slightly faster with the plan in
reverse mode and slower with the plan in forward mode. To repeat these
measurements in the benchmark environment, use

```julia
include("benchmark/graph_plan.jl")
BLAS.set_num_threads(1)
for (i, name) in enumerate((:blockers, :lsat, :oxford, :oxford, :recurrence))
    compare_modes(name; seconds=0.5, rounds=12, include_graph=false,
                  source_first=isodd(i), forward=i == 4)
end
```

## Stress cases

These commands cover 48 distinct scalar statements, coupled time series,
a large regular loop and a model with a negative time dependency. All use reverse-mode Mooncake.
They are separate from the 30-model comparison.

```sh
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan.jl --skip-graph wide plate
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan.jl --skip-graph recurrence coupled
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan.jl backward
```

### Many distinct kernels

The `wide` model has 48 independent standard normal priors. In an early
prototype, repeatedly taking `Base.tail` of a long tuple of kernels left
16 generic calls in optimized LLVM. A reverse gradient took 2.88 ms and
allocated 2.15 MB. For more than 32 groups a Julia `@generated` helper now
emits one call per group, with constant tuple field indices. The generated
body depends only on the tuple arity. In the same diagnostic the reverse
gradient took 0.743 µs and allocated 480 bytes.

In the six-round benchmark, density and gradient took 0.626 µs with the plan
and 0.726 µs with source generation. Both allocated 480 bytes. Density alone
favored generated code at 55 ns against 73 ns.

### Coupled time series

The `coupled` case uses 34 time series over five steps. Each series
depends on its neighbor at the previous step, with the last series
depending on the first. The first version used 34 transition kernels
that had to take turns. Indexing their tuple with an ordinary runtime
index produced a density with inferred return type `Any`. The generated
branch gave `Float64` with zero generic calls in the optimized LLVM.
Both Mooncake modes matched analytic gradients at four inputs.
The current implementation shares the transition function. Use
`--separate --with-table` to compare both schedules for distinct kernels.

In six rounds, reverse-mode density and gradient took 11.46 µs with
the plan and 12.31 µs with source generation, allocating 1,600 and 6,448
bytes respectively. Density alone took 1.01 µs and 0.36 µs respectively.
With the same selection code the 500-step `recurrence` case took 21.85 µs
for a reverse gradient, against 23.74 µs for generated evaluation.

### A large regular loop

As a scaling check I used `theta ~ dnorm(0, 1)`, `lambda ~ dgamma(2, 2)`
and `y[i] ~ dnorm(theta, lambda)` with `y[i] = sin(i)`. I initialized
`theta = 0.2` and `lambda = 1.4`, and checked the gradients analytically
in transformed coordinates. The plan's schedule occupied 80 bytes at
all three sizes. The graph, data and AD buffers are separate.

| Observations | Generated (µs) | Plan (µs) | Generated bytes/call | Plan bytes/call |
|---:|---:|---:|---:|---:|
| 32 | 1.125 | 0.721 | 720 | 80 |
| 1,024 | 35.06 | 19.73 | 8,664 | 80 |
| 32,768 | 1,130 | 533.3 | 262,616 | 80 |

### A large hierarchical model

The synthetic [Methadone example](../src/BUGSExamples/Volume_4/11_Methadone.md)
has 425,112 observations, 20,426 random effects and 20,438 parameters in
total. Its inputs come from the JSON file in the same directory. The
benchmark sets the region effects and their prior mean to 10, the five
standard deviations to 0.5 and all other parameters to zero. Use a machine
with several GB of free memory. The common graph alone can take minutes
to build.

```sh
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan.jl --skip-graph methadone
```

In a separate run, the full graph had 870,667 nodes. The 21-group schedule
occupied 520 bytes, the same size as a schedule for a subset with 17,081
nodes. The graph, data, compiled code and Mooncake cache are separate.
Building the graph took 166 s, then preparing the schedule took 5.4 s
before gradient preparation. Those measurements include compilation.

I also checked every gradient component against a calculation using normal
residuals. For a group of `n` residuals `r` with standard deviation `s`,
the derivative with respect to each mean is `r / s^2`. For the unconstrained
scale coordinate, `p = s / 10` is the logistic function of that coordinate.
The contribution is `(1 - p) * (sum(abs2, r) / s^2 - n) + 1 - 2p`, including
the log-Jacobian. The calculation accumulates contributions for every
effect, coefficient and hyperparameter.

At the initial point and the same perturbation as in the main benchmark,
the largest scaled component errors were below 6.85e-13 for the plan
and 8.13e-13 for source generation. Ten rounds with a 0.35 s budget per
measurement gave these medians.

| Mode | Density (ms) | Density and gradient (ms) | Bytes per gradient |
|---|---:|---:|---:|
| Generated | 4.97 | 69.73 | 14,261,536 |
| Plan | 4.47 | 45.76 | 163,768 |

The plan had the lower gradient time in all ten rounds, a **1.52×** ratio
of medians. It allocated 98.85% fewer bytes. The returned vector alone
contains 163,504 bytes of numeric data. Density without AD allocated
3,564,792 bytes in both modes. The plan can reuse the arrays for intermediate
values inside a gradient wrapper. Density-only calls make private copies.

Selecting the mode, preparing Mooncake and taking a first gradient together
took 60 s for the plan and 115 s for source generation. This run prepared
the plan first and included the set-based layout filter in source generation.
The separate graph build is excluded from both setup times.

Repeating the comparison with the six-round command above gave 33.03 ms
for the plan and 54.64 ms for source generation. The plan was faster on
all six reverse-gradient rounds, with exactly the same allocation counts
as above. Density alone changed rank, at 5.57 ms for the plan and 5.11 ms
for source generation.

### A backward chain

For a graph-only case, I added observations `y[i] ~ dnorm(x[i], 4)` to the
backward chain in the [usage example](../docs/src/inference/evaluation_modes.md#usegraphplan).
At 500 steps, with `y[i] = sin(i)` and initial `x[i] = cos(i)`, the plan took
17.4 µs for a warm density and gradient. Requesting source generation fell
back to `UseGraph()`, which took 16.4 ms. Both matched the analytic gradient.
The `backward` benchmark checks that fallback explicitly and labels it `graph`.

As a sampling check, I used eight steps, data `0.5 .* sin.(1:8)` and zero
initial values. AdvancedHMC's `HMC(0.15, 5)` with `StableRNG(808)`, no
adaptation, 100 discarded draws and 4,000 retained draws gave maximum
absolute errors of 0.0108 for posterior means and 0.0072 or less for
posterior standard deviations. The reference is the Gaussian posterior
with precision `D' * D + 4I`, where `D * x` collects the successive
differences and the final coordinate.

## End-to-end HMC

I compared both evaluators with AdvancedHMC 0.8.8 and reverse-mode
Mooncake, including construction of an MCMCChains `Chains` object.
The model was `mu ~ dnorm(0, 1)` and `y[i] ~ dnorm(mu, 1)`, with
`N = 4096` and `y[i] = 0.3 + sin(i)`. The exact posterior mean is
`sum(y) / (N + 1)` and its standard deviation is `1 / sqrt(N + 1)`.

I started at that mean and used `HMC(0.25 / sqrt(N + 1), 6)` with no
adaptation, 32 discarded draws and 1,024 retained draws. After warming
both evaluators, I timed six pairs of `AbstractMCMC.sample` calls,
alternating the order. Each pair used the same `StableRNG` seed, from
8001 through 8006. The package test environment provides these dependencies.

The plan ran faster in five of six pairs. The median elapsed times were
**1.019 s with the plan and 1.262 s with generated evaluation**, a 1.24×
speedup. Total allocations per call were 470 MB and 715 MB respectively.
All 6,144 retained values of `mu` matched exactly across the two modes
on this system. The pooled mean was 0.299576 and the standard deviation
was 0.015565, compared with 0.299898 and 0.015623 analytically.

## Checks against upstream and other Julia versions

The main comparisons use the same JuliaBUGS build for every mode. That build
also fixes a derivative issue in the shared conversion from precision to
covariance. The inverse of a lower Cholesky factor now uses a lower triangular
solve even if the current factor happens to be diagonal. The plan also uses
the matrix likelihood for a single full-normal draw. This preserves
off-diagonal derivatives that could disappear in vector solves on Julia 1.12.

I ran unmodified source generation at `f205dbe` and the plan in separate
processes with the same Julia 1.13.5 dependencies.
These four models use the affected matrix operations. Each time is the median
of eight 0.3 s Chairmarks runs. The order of the models was reversed for the
second process. Across both input points the largest scaled gradient
difference was below 2e-12.

| Model | Upstream generated (µs) | Plan (µs) | Ratio |
|---|---:|---:|---:|
| orange_trees_multivariate | 65.73 | 44.62 | 1.47× |
| jaws | 191.1 | 41.61 | 4.59× |
| birats | 205.6 | 83.23 | 2.47× |
| schools | 1,008 | 530.5 | 1.90× |

On Julia 1.12.7 with Mooncake 0.5.74 the nine standard reverse-mode cases
also ran faster with the plan, by a geometric mean of 1.38×. This run used
`--skip-graph`. Median preparation plus first call was 17.0 s for the plan
and 13.6 s for source generation. The planned gradients of BiRats and Jaws
passed componentwise five-point checks in both AD modes at two points on
this version and on Julia 1.10.14 with Mooncake 0.5.27.
On 1.12.7, ForwardDiff on the ordinary graph returned a non-finite primal
for Jaws. The validation script detects this case and switches to five-point
checks of every component. The maximum scaled error on Jaws was below 4e-9
at both points.

## Inspecting a graph specialization

Run the following at the Julia REPL in the benchmark environment. The plan
is callable with a parameter vector and the model environment. These
internal fields are useful for inspecting the compiled traversal.

```julia
include("benchmark/graph_plan.jl")
using InteractiveUtils
model = JuliaBUGS.set_evaluation_mode(benchmark_model(:pumps), JuliaBUGS.UseGraphPlan())
plan = model.evaluation_mode.plan
x = JuliaBUGS.getparams(model)
env = model.evaluation_env
args = Tuple{typeof(x), typeof(env)}
plan(x, env)
ir, result = only(Base.code_ircode(plan, args))
sig = Tuple{typeof(plan), typeof(x), typeof(env)}
@show any(mi -> mi isa Core.MethodInstance && mi.specTypes === sig,
          Base.specializations(which(plan, args)))
@show result length(ir.stmts) isbitstype(typeof(plan)) Base.summarysize(plan)
@code_llvm debuginfo=:none plan(x, env)
```

For Pumps, Rats, Oxford, LSAT and the alternating recurrence, Julia inferred
a `Float64` result. Each graph traversal had a matching specialized
`Core.MethodInstance`. The optimized LLVM for these inputs had no calls
to generic dispatch or to the batch traversal helpers. In a separate
experiment, expanding the kernel tuple with an explicit `@generated` function
gave the same LLVM line and native call counts for these five cases.

I tested the density traversal with a `Vector{Float64}`, a Julia
`Memory{Float64}` and two `@cfunction` callbacks. Passing the Julia vector as
`Any` over the C ABI added 160 to 560 allocated bytes per call. Passing a
borrowed pointer and a length removed those extra allocations, but gave
no consistent speedup. On Pumps the direct vector, Julia memory and raw
pointer took 526, 528 and 528 ns respectively, each allocating 288 bytes.
These are density-only calls on valid inputs. The implementation uses
ordinary Julia arrays and avoids a custom C calling convention.

The implementation keeps the node functions visible to Mooncake, which can
differentiate their Julia IR. For density-only calls JuliaBUGS caches one
`Core.OpaqueClosure` for a traversal signature. Regular one-dimensional
batches use verified strides. The Oxford schedule used 384 bytes according to
`Base.summarysize(plan)`, down from 17,688 bytes in the explicit-table
prototype. This counts the schedule only. The model retains its original
graph and the gradient wrapper also owns work buffers.

## Gradient buffers and the C ABI

I tested reverse gradients through a Julia `@cfunction` callback. It
accepted input and output pointers plus a length. The callback copied
the input into a Julia vector of the prepared type, asked Mooncake for the
gradient and copied it into caller-owned storage. Julia kept the callback
handle and arrays alive with `GC.@preserve`. A direct Julia comparison used
the same cache and `copyto!` into a preallocated output.

The [benchmark](graph_plan_abi.jl) makes synchronous calls on a Julia
thread using its own buffers and checks the results against the public
API. It also measures the cost of borrowing the gradient from the cache
directly, reported as `cache` in the CSV. To repeat the experiment, use
a platform where Julia supports `@cfunction` with closures. I used Linux
on x86-64.

```sh
julia --threads=1 --startup-file=no --project=benchmark benchmark/graph_plan_abi.jl
```

| Model | Public API (µs) | Julia preallocated (µs) | C callback (µs) | Public bytes | Preallocated bytes, both paths |
|---|---:|---:|---:|---:|---:|
| pumps | 1.791 | 1.721 | 1.736 | 240 | 80 |
| rats | 10.874 | 10.425 | 10.491 | 656 | 80 |
| plate | 512.008 | 511.470 | 514.928 | 80 | 0 |
| lsat | 324.689 | 324.752 | 322.048 | 8,312 | 176 |
| recurrence | 22.685 | 21.202 | 21.352 | 4,184 | 80 |

These are medians from eight rotating rounds with 0.12 s per measurement.
For each model I checked 12 perturbed inputs and forced garbage collection
after every fourth check. Preallocating the output saved memory. Crossing
the C ABI provided no consistent timing advantage.

The supported `LogDensityProblems.logdensity_and_gradient` call returns a
gradient that stays valid across subsequent calls and handles invalid
proposals. The low-level experiment used
`AbstractPPL.value_and_gradient!!(target.prep, x)` on valid inputs only.
The returned storage belongs to the cache and may be overwritten on the
next evaluation. The direct cache call bypasses JuliaBUGS's handling of
invalid proposals. The callback was only a benchmark experiment.
