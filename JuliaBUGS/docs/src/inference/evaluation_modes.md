# Evaluation Modes

JuliaBUGS supports multiple evaluation modes that determine how the log density is computed. The evaluation mode also constrains which AD backends can be used.

## Compiled model

A compiled BUGS model represents a fixed program **assuming the BUGS primitives and helpers used to compute its density are pure and retain stable semantics**. Pure means that the same input values produce the same result, without observable side effects or dependence on hidden mutable state. This requirement applies transitively to custom primitives and ordinary Julia helpers used by `@model`. Changing values belong in explicit model inputs, not hidden mutable globals.

Purity does not prevent a Julia method from being redefined. Definitions must also retain their meaning for the lifetime of a compiled model and when loading it from a saved file.

Stable helper semantics were already needed for reproducibility before the OpaqueClosure implementation (on `main` at commit `5b7bee3`). That implementation did not snapshot helper definitions: evaluation could observe redefinitions, and loading a saved model recompiled against the available definitions. OpaqueClosures make the timing different: cached specializations may retain old helper behavior, while new specializations or gradient preparation may use newer definitions. Neither implementation guarantees preservation of old helper behavior after redefinition.

### Source functions and execution

JuliaBUGS constructs an ordinary Julia function and retains it in an internal callable wrapper as `f.source`. For generated log-density evaluation, the function has this conceptual shape:

```julia
source = (evaluation_env, parameters) -> begin
    # Compute the model's log density using its data and parameters.
end
```

Here `evaluation_env` holds model values, including data. The wrapper retains the function object as `f.source`; it is not source text, typed SSA IR, or a Julia `@generated` function. Julia infers typed SSA IR for particular argument types and builds a cached OpaqueClosure. For example, `Float64` and `Float32` arguments may require separate specializations.

Mooncake differentiates `f.source` using available AD rules, rather than differentiating the execution caches. AD backends may be loaded after compiling the base model, before preparing its gradient wrapper. Loading a backend does not require recompiling the base model.

### Saving and loading

Saving a model retains its definition, data, and settings needed to reconstruct its functions; it does not preserve executable closures or the original Julia world age. When a saved model is loaded, for example in a new Julia session, JuliaBUGS reconstructs its ordinary Julia functions. OpaqueClosure specializations are then built as needed using the Julia methods available when they are prepared. Reproducing the same density and gradients requires compatible package and helper definitions and unchanged model data. Loading a saved gradient-enabled model also prepares its gradients again, so load the required AD backend before deserializing it.

### Editing helpers and package precompilation

Helper definitions are not snapshotted. After editing a helper, compile a new model and prepare its gradients again, using the same compilation options as appropriate for the original model:

```julia
using ADTypes, Mooncake

new_model = compile(model_def, data)
new_gradient_model = JuliaBUGS.BUGSModelWithGradient(
    new_model, AutoMooncake(; config=nothing)
)
```

Continued evaluation of an older model after such edits is unsupported. Pinning a Julia world age alone would not preserve helper definitions across Julia sessions, and world ages do not freeze mutable model data.

For a package-level model constant, define its `@model` constructor in that package, or pass `eval_module=@__MODULE__` to `compile`, with `using JuliaBUGS.BUGSPrimitives` in that module. During package precompilation, node evaluation uses ordinary Julia functions; OpaqueClosures are created after loading the package. Prepare gradient wrappers at runtime. Generated evaluation continues to resolve model functions in the `JuliaBUGS` namespace; register custom primitives there before using that mode.

## Available Modes

| Mode | Description | AD Backends |
|------|-------------|-------------|
| `UseGraph()` | Traverses computational graph (default) | AutoMooncake, ReverseDiff, ForwardDiff |
| `UseGraphPlan()` | Batches nodes from the compiled graph for repeated evaluations | AutoMooncake, AutoMooncakeForward |
| `UseGeneratedLogDensityFunction()` | Compiles a Julia function for log density | AutoMooncake, AutoMooncakeForward |
| `UseAutoMarginalization()` | Graph traversal with discrete variable marginalization | AutoMooncake, ReverseDiff, ForwardDiff |

## UseGraph (Default)

The default mode evaluates the log density by traversing the computational graph. It works with reverse-mode Mooncake, ReverseDiff, and ForwardDiff.

```julia
model = normal_model(data)
# UseGraph() is the default, no need to set explicitly
```

## UseGraphPlan

Use this mode when you expect to evaluate the same graph many times, for example
in Hamiltonian Monte Carlo. It preserves the current graph's parameter order and
works with both constrained and unconstrained parameters.

```julia
using JuliaBUGS, ADTypes, Mooncake, LogDensityProblems

program = @bugs begin
    for i in 1:(N - 1)
        x[i] ~ dnorm(x[i + 1], 1)
    end
    x[N] ~ dnorm(0, 1)
end
graph = compile(program, (; N=4), (; x=[0.2, 0.1, 0.3, 0.5]))
model = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
target = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))
θ = JuliaBUGS.getparams(model)
value, gradient = LogDensityProblems.logdensity_and_gradient(target, θ)
```

The plan groups nodes that use the same Julia function and argument types.
It reads dependency edges for the given data. This also handles the
reverse-time dependence above. Statements that differ only in literal
subscripts can share a function. Each call receives the right indices.
Helpers in the caller's module work with `@model`.

Two groups can depend on one another even when the node graph is acyclic.
The planner looks for a repeating sequence of blocks in such a component.
It checks that each dependency goes from an earlier level to a later one.
For this schedule all groups must have the same number of rows within
a round. Successive rounds can have different sizes, as in a branching tree.

The planner also tries running all the kernels for one row before moving
to the next. It checks the new positions of both endpoints of every
internal edge. For example, a draw that depends on the mean of its own
row can follow that mean immediately. A draw that needs the sum of all
the means has to wait.

If the levels disagree or two loops have different lengths, the planner
tries shifting their starts. Consider a loop computing `N` means and a
second loop computing `N - 1` draws, each reading two consecutive means.
The planner can compute the first mean separately and pair the next mean
with each draw. It solves a set of difference constraints backwards
to maximize the number of complete rounds for a fixed order of rows
within each loop. It then checks every internal edge in the proposed order. Iterations outside
the common interval keep their graph order. If the checks fail, the
entire component keeps its graph order.

Two separate loops can also be paired when every intermediate result
has exactly one consumer at the same position. The planner keeps the
consumer order. A private scalar can pass directly to the next node if
all its reads select that cell. The fast path uses ordinary Float64 arrays
and values. An array with other writers still gets its own buffer.
For other storage or element types, the first store makes a private copy.

For a long row of observations, the planner can compute several independent
private values before scoring their observations. This keeps the score
additions in order. A consumer with a write or a producer reading its own
array rules out this grouping. The planner uses the row width and calls
to `exp` or `ilogit` as cost estimates. This test never evaluates a node
function or inspects a parameter proposal.

Julia `@generated` helpers emit the fixed sequence of calls or a branch per
group for the irregular case. Another helper expands the outer traversal
for more than 32 groups. Loop counts and parameter offsets stay in the plan.
Compilation cost can grow with the number of distinct groups.

Regular one-dimensional loops and rectangular plates can store just the
initial node, strides and counts. Output indices, lexical counters and
parameter offsets can move in different directions. The planner checks
every reconstructed record against the graph first. Irregular indices
retain an explicit table. A group that uses the same
distribution for all its nodes can construct that distribution once per
density call. For example, multiple draws from a shared multivariate normal
can be scored together using a matrix of samples.

For a plate such as `p[i,j] = e[i,j] / sum(e[i,:])`, the planner can
compute the denominator once per row. It checks which cells each loop
iteration selects. The optimization covers a fixed slice of a Float64
vector, row or column, reduced with the standard `sum` or `mean`. Other
reads of that array in the expression must be scalar lookups or the same
reduction. The total is local to this evaluation, so it can depend on the
current proposal. Building the graph still requires recording the reads
of each original expression.

Use deterministic helpers without side effects. The order and number of
calls to a helper can change when nodes are grouped.
Independent terms can be summed in a different order, so expect small
floating-point differences. When comparing with generated evaluation, obtain
the parameter vector from each model because source generation can reorder it.

Preparing the plan and compiling a gradient can be expensive. Build the wrapper
once and reuse it. Calls to `logdensity` can share a model across tasks. Prepare
a separate gradient wrapper per task because each owns mutable AD storage.
After `condition` or `fix`, select the mode again on the returned graph. After
changing data or parameter space, prepare a new gradient wrapper. Updates
to observations used in static indexing or transformed data may trigger
reanalysis. Recompile with the new data if the update changes the graph.
Use the model's update functions and avoid mutating stored arrays directly.

For a comparison of all three evaluators on the bundled examples, see
`benchmark/graph_plan.md`. The current scheduling measurements are in
`benchmark/graph_plan_schedules.md`.
To repeat the measurements, run
`julia --project=benchmark benchmark/graph_plan.jl` from the package directory
after instantiating the benchmark environment.

## UseGeneratedLogDensityFunction

This mode generates and compiles a Julia function for the log density, which can be faster for some models.

```julia
model = normal_model(data)
model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseGeneratedLogDensityFunction())
```

`logdensity` does not modify the model, so calls on the same model can run concurrently.

Use with Mooncake or another mutation-supporting backend for AD:

```julia
using ADTypes, Mooncake
model = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))
```

## UseAutoMarginalization

For models with discrete latent variables, auto-marginalization enables gradient-based inference by marginalizing out discrete parameters. See [Auto-Marginalization](auto_marginalization.md) for details.

```julia
model = normal_model(data)
model = JuliaBUGS.settrans(model, true)  # requires transformed space
model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseAutoMarginalization())
```

## API

```@docs
JuliaBUGS.Model.set_evaluation_mode
JuliaBUGS.Model.UseGraphPlan
```
