# From JuliaBUGS/, after instantiating the benchmark project:
# julia --project=benchmark benchmark/graph_plan.jl [options] [rats pumps ...]
# --skip-graph --forward --with-table --with-stores --recompute --separate
# --rewritten --scalar --rounds=6 --seconds=0.2
# Use one Julia thread and one BLAS thread. The CSV goes to stdout.
using ADTypes, Chairmarks, JuliaBUGS, LinearAlgebra, LogDensityProblems, Mooncake
using Random, Statistics

include("graph_plan_methadone.jl")

const benchmark_examples = (
    :rats, :pumps, :bones, :oxford, :epil, :lsat, :schools, :beetles, :air
)

# The large synthetic example is outside the two registered example sets.
# Load only its @bugs definition and read the accompanying JSON by its actual
# filename, independently of the working directory.
function hierarchical_model()
    dir = joinpath(pkgdir(JuliaBUGS), "src", "BUGSExamples", "Volume_4")
    file = Meta.parseall(read(joinpath(dir, "11_Methadone.jl"), String))
    definition = only(
        ex.args[2] for ex in file.args if Meta.isexpr(ex, :(=)) && ex.args[1] == :model_def
    )
    program = Core.eval(@__MODULE__, definition)
    raw = JuliaBUGS.BUGSExamples.JSON.parsefile(joinpath(dir, "11_Methadone_data.json"))
    column(key, T=Int) = T.(raw[key])
    data = (;
        n_indexed=raw["n_indexed"],
        n_nonindexed=raw["n_nonindexed"],
        n_persons=raw["n_persons"],
        n_regions=raw["n_regions"],
        outcome_y=column("outcome_y", Float64),
        outcome_z=column("outcome_z", Float64),
        person_indexed=column("person_indexed"),
        region_indexed=column("region_indexed"),
        source_indexed=column("source_indexed"),
        region_nonindexed=column("region_nonindexed"),
        source_nonindexed=column("source_nonindexed"),
        x1=column("x1"),
        x2=column("x2"),
        x3=column("x3"),
        x4=column("x4"),
    )
    initial = (;
        lambda=0.0,
        beta=zeros(4),
        mu_source=0.0,
        mu_region=10.0,
        person_effect=zeros(data.n_persons),
        region_effect=fill(10.0, data.n_regions),
        source_effect=zeros(data.n_regions),
        sd_epsilon=0.5,
        sd_eta=0.5,
        sd_person=0.5,
        sd_region=0.5,
        sd_source=0.5,
    )
    return compile(program, data, initial)
end

# Optional stress cases exercise the different schedules.
function panel_model(N, T)
    program = @bugs begin
        for i in 1:N
            a[i, 1] ~ dnorm(0, 1)
            for t in 2:T
                mu[i, t - 1] = a[i, t - 1] * 0.5
                a[i, t] ~ dnorm(mu[i, t - 1], 1)
            end
        end
    end
    a = reshape(sin.(1.0:(N * T)), N, T)
    return compile(program, (; N, T), (; a))
end

const choice_sizes = (; choices2=2, choices8=8, choices32=32, choices64=64)

function choice_model(K)
    program = @bugs begin
        beta ~ dnorm(0, 1)
        for i in 1:N
            for j in 1:K
                e[i, j] = exp(beta * x[i, j])
                p[i, j] = e[i, j] / sum(e[i, :])
            end
            y[i, 1:K] ~ dmulti(p[i, 1:K], 1)
        end
    end
    N = 64
    x = reshape(sin.(1.0:(N * K)), N, K)
    y = [Int(j == mod1(3 * i, K)) for i in 1:N, j in 1:K]
    return compile(program, (; N, K, x, y), (; beta=0.4))
end

function check_choices(data, beta, value, gradient)
    lp = -(log(2π) + beta^2) / 2
    g = -beta
    for (x, y) in zip(eachrow(data.x), eachrow(data.y))
        selected = x[only(findall(isone, y))]
        weights = exp.(beta .* x)
        lp += beta * selected - log(sum(weights))
        g += selected - dot(weights, x) / sum(weights)
    end
    @assert isapprox(value, lp; rtol=1e-10, atol=1e-10)
    @assert isapprox(only(gradient), g; rtol=1e-10, atol=1e-10)
end

# The matched pairs with equal exposures have constant probability 1/2.
# Collapse all 183 strata before differentiating the one-parameter model.
function check_endo(data, beta, value, gradient)
    (; n10, n01, I) = data
    n = n10 + n01
    lp =
        (log(1e-6 / (2π)) - 1e-6 * beta^2) / 2 + n10 * beta - n * log1p(exp(beta)) -
        (I - n) * log(2.0)
    g = n10 - n / (1 + exp(-beta)) - 1e-6 * beta
    @assert isapprox(value, lp; rtol=1e-10, atol=1e-10)
    @assert isapprox(only(gradient), g; rtol=1e-10, atol=1e-10)
end

function check_beetle_fit(graph, x, value, gradient)
    (; n, r) = graph.data
    @assert map(JuliaBUGS.AbstractPPL.getsym, JuliaBUGS.model_parameters(graph)) ==
        [Symbol("alpha.star"), :beta]
    a, beta = x
    z = graph.data.x .- sum(graph.data.x) / length(n)
    logits = a .+ beta .* z
    lp = log(0.001 / (2π)) - 0.0005 * dot(x, x)
    for i in eachindex(n)
        lp += log(binomial(n[i], r[i])) + r[i] * logits[i] - n[i] * log1p(exp(logits[i]))
    end
    residual = r .- n ./ (1 .+ exp.(-logits))
    g = [sum(residual), dot(residual, z)] .- 0.001 .* x
    @assert isapprox(value, lp; rtol=1e-10, atol=1e-10)
    @assert all(isapprox.(gradient, g; rtol=1e-10, atol=1e-10))
end

function check_normalized(name, graph, p, value, gradient)
    if name == :beetles
        check_beetle_fit(graph, p, value, gradient)
    elseif name == :endo
        check_endo(graph.data, only(p), value, gradient)
    else
        @assert haskey(choice_sizes, name)
        check_choices(graph.data, only(p), value, gradient)
    end
end

function lagged_program()
    # N means but N-1 transition factors, each reading two means.
    return @bugs begin
        x[1] ~ dnorm(0, 1)
        for i in 1:N
            mu[i] = x[prev[i]] / 4
        end
        for j in 1:(N - 1)
            x[j + 1] ~ dnorm(mu[j] + mu[j + 1], 1)
        end
    end
end

function lagged_model(N)
    return compile(lagged_program(), (; N, prev=[1; 1:(N - 1)]), (; x=sin.(1.0:N)))
end

function delayed_program()
    # Consumers need both an early and a late value of a running
    # filter. Starting the shorter filter immediately leaves no
    # complete rounds. It can wait until the midpoint instead.
    return @bugs begin
        x[1] ~ dnorm(0, 1)
        a[1] = x[1] / 2
        c[1] = x[1] / 3
        for i in 1:(2 * L)
            a[i + 1] = (a[i] + x[prev[i]]) / 4
        end
        for j in 1:L
            c[j + 1] = (c[j] + a[j + 1]) / 4
        end
        for k in 1:L
            x[k + 1] ~ dnorm(c[k + 1] + a[k + L + 1], 1)
        end
    end
end

function delayed_model(L)
    return compile(
        delayed_program(), (; L, prev=[ones(Int, L); 1:L]), (; x=sin.(1.0:(L + 1)))
    )
end

function benchmark_model(name)
    if name == :methadone
        return hierarchical_model()
    elseif haskey(choice_sizes, name)
        return choice_model(choice_sizes[name])
    elseif name == :panel
        return panel_model(64, 32)
    elseif name == :narrow_panel
        return panel_model(8, 512)
    elseif name == :wide_panel
        return panel_model(1024, 8)
    elseif name in (:tree, :fanout, :ragged)
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 2:N
                mu[i - 1] = x[parent[i - 1]] / 2
                x[i] ~ dnorm(mu[i - 1], 1)
            end
        end
        # A binary tree, a truncated 8-ary tree or a recursive random tree.
        N = name == :tree ? 8191 : 8192
        rng = Random.Xoshiro(879)
        parent = if name == :ragged
            [rand(rng, 1:(i - 1)) for i in 2:N]
        else
            arity = name == :tree ? 2 : 8
            [div(i - 2, arity) + 1 for i in 2:N]
        end
        return compile(program, (; N, parent), (; x=sin.(1.0:N)))
    elseif name == :lagged
        return lagged_model(1024)
    elseif name == :staggered
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 1:N
                mu[i] = x[i] / 2
            end
            for j in 2:N
                x[j] ~ dnorm(mu[j - 1], 1)
            end
            y ~ dnorm(mu[N], 1)
        end
        return compile(program, (; N=1024, y=0.1), (; x=sin.(1.0:1024.0)))
    elseif name == :delayed
        return delayed_model(1024)
    elseif name == :cascade
        # Three streams. The common interval has a three-operation
        # prefix and a two-operation suffix, both using two kernels.
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 1:N
                a[i] = x[prev[i]] / 4
            end
            for j in 1:(N - 1)
                b[j] = a[j] + a[j + 1]
            end
            for k in 1:(N - 3)
                x[k + 1] ~ dnorm((b[k] + b[k + 1]) / 2, 1)
            end
            y ~ dnorm(b[N - 1], 1)
        end
        N = 1026
        return compile(
            program, (; N, prev=[1; 1; 1:(N - 2)], y=0.2), (; x=sin.(1.0:(N - 2)))
        )
    elseif name == :recurrence
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 2:N
                mu[i - 1] = x[i - 1] / 2
                x[i] ~ dnorm(mu[i - 1], 1)
            end
        end
        return compile(program, (; N=500), (; x=sin.(1.0:500.0)))
    elseif name == :wide
        # More distinct node functions than the compiler will reliably inline
        # through recursive tuple traversal.
        vars = ntuple(i -> Symbol("var_", i), 48)
        program = Expr(:block, [:($v ~ dnorm(0.0, 1.0)) for v in vars]...)
        return compile(program, (;), NamedTuple{vars}(Tuple(sin.(1.0:48.0))))
    elseif name == :coupled
        # Each row depends on the next row at the previous time. Their
        # statement types form one strongly connected component.
        k, n = 34, 5
        program = Expr(:block)
        steps = Expr(:block)
        for j in 1:k
            other = mod1(j + 1, k)
            push!(program.args, :(x[$j, 1] ~ dnorm(0, 1)))
            push!(steps.args, :(x[$j, t] ~ dnorm(0.5 * x[$other, t - 1], 1)))
        end
        push!(program.args, Expr(:for, :(t = 2:N), steps))
        x = reshape(sin.(1.0:(k * n)), k, n)
        return compile(program, (; N=n), (; x))
    elseif name == :plate
        program = @bugs begin
            theta ~ dnorm(0, 1)
            lambda ~ dgamma(2, 2)
            for i in 1:N
                y[i] ~ dnorm(theta, lambda)
            end
        end
        data = (; N=32768, y=sin.(1.0:32768.0))
        return compile(program, data, (; theta=0.2, lambda=1.4))
    elseif name == :backward
        program = @bugs begin
            x[N] ~ dnorm(0, 1)
            for i in 1:(N - 1)
                x[i] ~ dnorm(x[i + 1], 1)
            end
            for i in 1:N
                y[i] ~ dnorm(x[i], 4)
            end
        end
        data = (; N=500, y=sin.(1.0:500.0))
        return compile(program, data, (; x=cos.(1.0:500.0)))
    end
    (; model_def, data, inits) = getfield(JuliaBUGS.BUGSExamples, name)
    return compile(model_def, data, inits)
end

# Same graph, kernels, workspace, AD and parameter layout. Restore the
# selector and rectangular node tables to isolate traversal costs.
expand_matrix(batch) = batch
function expand_matrix(batch::JuliaBUGS.Model._MatrixBatch{S,N}) where {S,N}
    rows = N[
        JuliaBUGS.Model._batch_node(batch, i) for
        i in 1:JuliaBUGS.Model._batch_length(batch)
    ]
    return JuliaBUGS.Model._NodeBatch{S,N}(rows)
end
function expand_matrices(plan::JuliaBUGS.Model._GraphPlan{T,W}) where {T,W}
    batches = map(expand_matrix, plan.batches)
    return JuliaBUGS.Model._GraphPlan{T,W,typeof(batches)}(batches, plan.dimension)
end

function table_model(graph)
    plan = expand_matrices(JuliaBUGS.Model._graph_plan(graph; layers=false))
    return plan_model(graph, plan)
end

# Keep the production schedule and its iteration order. Restore the
# ordinary array write and read for every forwarded scalar. Both passes
# use the same workspace and gradient preparation protocol.
restore_stores(b) = b
function restore_stores(b::JuliaBUGS.Model._RepeatedBatch{S,B,L,F}) where {S,B,L,F}
    return JuliaBUGS.Model._RepeatedBatch{S,B,L,F,0}(b.kernels, b.layout, b.rounds)
end
function store_plan(batches, full::JuliaBUGS.Model._GraphPlan{T,W}) where {T,W}
    return JuliaBUGS.Model._GraphPlan{T,W,typeof(batches)}(batches, full.dimension)
end
# Preserve forwarding, but evaluate one producer and its observation at a time.
unblock(b) = b
function unblock(b::JuliaBUGS.Model._RepeatedBatch{S,B,L,F,P}) where {S,B,L,F,P}
    P > 1 || return b
    return JuliaBUGS.Model._RepeatedBatch{S,B,L,F,1}(b.kernels, b.layout, b.rounds)
end
function scalar_model(graph)
    plan = JuliaBUGS.Model._graph_plan(graph)
    batches = map(unblock, plan.batches)
    @assert typeof(batches) != typeof(plan.batches)
    return plan_model(graph, store_plan(batches, plan))
end

function stored_model(graph)
    plan = JuliaBUGS.Model._graph_plan(graph)
    full = JuliaBUGS.Model._graph_plan(graph; layers=false)
    batches = map(restore_stores, plan.batches)
    return plan_model(graph, store_plan(batches, full))
end
function plan_model(graph, plan)
    mode = JuliaBUGS.UseGraphPlan(
        plan, JuliaBUGS._OpaqueClosureFunction(JuliaBUGS.Model._evaluate_plan)
    )
    return JuliaBUGS.BangBang.setproperty!!(graph, :evaluation_mode, mode)
end

# Recreate one ordinary Julia function per original statement. The graph
# stores that expression separately from the shared executable. Neither
# dependency edges nor the graph traversal change during this comparison.
function separate_functions(graph)
    g = copy(graph.g)
    cache = IdDict{Expr,Any}()
    order = graph.graph_evaluation_data.sorted_nodes
    for vn in order
        node = graph.g[vn]
        f = get!(cache, node.node_function_expr) do
            JuliaBUGS._make_opaque_closure(
                node.node_function_expr, graph.compile_options.eval_module
            )
        end
        g[vn] = JuliaBUGS.BangBang.setproperty!!(node, :node_function, f)
    end
    gd = JuliaBUGS.Model.GraphEvaluationData(g, order)
    m = JuliaBUGS.Model.BUGSModel(graph; g, graph_evaluation_data=gd)
    @assert JuliaBUGS.model_parameters(m) == JuliaBUGS.model_parameters(graph)
    return m
end

# On cases where the original source falls back, give the source
# compiler an equivalent program with hand-aligned loops. Keep the
# same variable names and data for the independent permutation check.
function rewritten_graph(name, graph)
    program = if name == :lagged
        @bugs begin
            x[1] ~ dnorm(0, 1)
            mu[1] = x[prev[1]] / 4
            for i in 2:N
                mu[i] = x[prev[i]] / 4
                x[i] ~ dnorm(mu[i - 1] + mu[i], 1)
            end
        end
    elseif name == :staggered
        @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 2:N
                mu[i - 1] = x[i - 1] / 2
                x[i] ~ dnorm(mu[i - 1], 1)
            end
            mu[N] = x[N] / 2
            y ~ dnorm(mu[N], 1)
        end
    elseif name == :delayed
        @bugs begin
            x[1] ~ dnorm(0, 1)
            a[1] = x[1] / 2
            c[1] = x[1] / 3
            for i in 1:L
                a[i + 1] = (a[i] + x[prev[i]]) / 4
            end
            for i in 1:L
                c[i + 1] = (c[i] + a[i + 1]) / 4
                a[i + L + 1] = (a[i + L] + x[prev[i + L]]) / 4
                x[i + 1] ~ dnorm(c[i + 1] + a[i + L + 1], 1)
            end
        end
    elseif name == :cascade
        @bugs begin
            x[1] ~ dnorm(0, 1)
            a[1] = x[prev[1]] / 4
            a[2] = x[prev[2]] / 4
            b[1] = a[1] + a[2]
            for i in 3:(N - 1)
                a[i] = x[prev[i]] / 4
                b[i - 1] = a[i - 1] + a[i]
                x[i - 1] ~ dnorm((b[i - 2] + b[i - 1]) / 2, 1)
            end
            a[N] = x[prev[N]] / 4
            b[N - 1] = a[N - 1] + a[N]
            y ~ dnorm(b[N - 1], 1)
        end
    elseif name == :backward
        @bugs begin
            x[N] ~ dnorm(0, 1)
            for i in 1:(N - 1)
                x[N - i] ~ dnorm(x[N - i + 1], 1)
            end
            for i in 1:N
                y[i] ~ dnorm(x[i], 4)
            end
        end
    else
        throw(ArgumentError("No hand-aligned comparison for $name"))
    end
    return compile(program, graph.data, (; x=copy(graph.evaluation_env.x)))
end

# Source generation can permute parameters. This indexes a graph-order vector
# into the current model's order, including all entries of multivariate nodes.
function permutation(graph, model)
    params = JuliaBUGS.model_parameters(graph)
    spans = Dict{eltype(params),UnitRange{Int}}()
    offset = 1
    for vn in params
        len = graph.transformed_var_lengths[vn]
        spans[vn] = offset:(offset + len - 1)
        offset += len
    end
    indices = Int[]
    for vn in JuliaBUGS.model_parameters(model)
        append!(indices, spans[vn])
    end
    @assert isperm(indices) && length(indices) == LogDensityProblems.dimension(graph)
    return indices
end

function measure(f::F, model, x, seconds) where {F}
    f(model, x)
    sample = median(Chairmarks.@be $f($model, $x) seconds = seconds)
    return (sample.time * 1e9, sample.bytes)
end

# All timed evaluators use Mooncake, so a bug in a shared AD rule could go
# unnoticed. Check against a five-point stencil on the ordinary graph too.
function check_direction(graph, x, gradient)
    direction = cos.(eachindex(x))
    f(t) = LogDensityProblems.logdensity(graph, x .+ t .* direction)
    h = 2e-4
    slope = (8 * (f(h) - f(-h)) - (f(2h) - f(-2h))) / (12h)
    @assert isfinite(slope) &&
        isapprox(dot(gradient, direction), slope; rtol=1e-6, atol=1e-6)
end

# At the bundled BiRats initial point the Cholesky diagonal is (1,1).
# Vary only its lower off-diagonal. The exact score is quadratic in t.
function check_birats(graph, gm, initial, order, base)
    i = 1
    for vn in JuliaBUGS.model_parameters(graph)
        if JuliaBUGS.AbstractPPL.getsym(vn) === :R
            @assert graph.transformed_var_lengths[vn] == 3
            @assert all(iszero, initial[i:(i + 2)])
            x = copy(initial)
            j = only(findall(==(i + 1), order))
            for t in (0.0, 0.125, -0.125, 0.0)
                x[i + 1] = t
                v, g = LogDensityProblems.logdensity_and_gradient(gm, x[order])
                @assert isapprox(v - base, -18000t - 540.1t^2; atol=1e-7, rtol=1e-10)
                @assert isapprox(g[j], -18000 - 1080.2t; atol=1e-8, rtol=1e-10)
            end
            return nothing
        end
        i += graph.transformed_var_lengths[vn]
    end
    error("Expected the BiRats precision parameter")
end

function compare_modes(
    name;
    seconds=0.2,
    rounds=6,
    include_graph=true,
    source_first=false,
    forward=false,
    with_table=false,
    with_stores=false,
    scalar=false,
    recompute=false,
    rewritten=false,
    separate=false,
)
    Random.seed!(123)
    graph = benchmark_model(name)
    if separate
        before = graph
        graph = separate_functions(before)
        q = JuliaBUGS.getparams(before)
        @assert LogDensityProblems.logdensity(graph, q) ≈
            LogDensityProblems.logdensity(before, q)
    end
    x = JuliaBUGS.getparams(graph)
    points = (x, x .+ 0.001 .* sin.(eachindex(x)))
    reference = map(p -> LogDensityProblems.logdensity(graph, p), points)
    reference_gradients = nothing
    modes = Tuple{Symbol,Type}[(:plan, JuliaBUGS.UseGraphPlan)]
    aligned = rewritten ? rewritten_graph(name, graph) : nothing
    with_stores && push!(modes, (:stores, JuliaBUGS.UseGraphPlan))
    scalar && push!(modes, (:scalar, JuliaBUGS.UseGraphPlan))
    with_table && push!(modes, (:table, JuliaBUGS.UseGraphPlan))
    recompute && push!(modes, (:recompute, JuliaBUGS.UseGraphPlan))
    if name in (:backward, :staggered, :lagged, :cascade, :delayed)
        # Verify the fallback and time it under its actual mode.
        (include_graph && !forward) ||
            rewritten ||
            throw(ArgumentError("$name needs graph timing or --rewritten"))
        fallback = JuliaBUGS.set_evaluation_mode(
            graph, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        @assert fallback.evaluation_mode isa JuliaBUGS.UseGraph
        rewritten && push!(modes, (:rewritten, JuliaBUGS.UseGeneratedLogDensityFunction))
    else
        push!(modes, (:source, JuliaBUGS.UseGeneratedLogDensityFunction))
    end
    source_first && reverse!(modes)
    # Ordinary graph + AutoMooncakeForward would switch to generated evaluation.
    include_graph && !forward && pushfirst!(modes, (:graph, JuliaBUGS.UseGraph))
    ad = forward ? AutoMooncakeForward(; config=nothing) : AutoMooncake(; config=nothing)
    inputs = []
    for (label, mode) in modes
        @info "Preparing" name label
        setup = @elapsed begin
            model = if label == :table
                table_model(graph)
            elseif label == :scalar
                scalar_model(graph)
            elseif label == :stores
                stored_model(graph)
            elseif label == :recompute
                plan_model(graph, JuliaBUGS.Model._graph_plan(graph; reductions=false))
            elseif label == :rewritten
                JuliaBUGS.set_evaluation_mode(aligned, mode())
            else
                JuliaBUGS.set_evaluation_mode(graph, mode())
            end
            @assert model.evaluation_mode isa mode
            gm = JuliaBUGS.BUGSModelWithGradient(model, ad)
            @assert gm.base_model.evaluation_mode isa mode
        end
        order = permutation(graph, model)
        to_graph_order = invperm(order)
        @assert label ∉ (:plan, :table, :stores, :scalar, :recompute) || issorted(order)
        initial = x[order]
        @assert JuliaBUGS.getparams(model) ≈ initial
        first_call = @timed LogDensityProblems.logdensity_and_gradient(gm, initial)
        gradients = map(points, reference) do p, ref
            q = p[order]
            lp = LogDensityProblems.logdensity(gm, q)
            v, g = LogDensityProblems.logdensity_and_gradient(gm, q)
            @assert isfinite(v) && all(isfinite, g)
            @assert isapprox(lp, ref; rtol=1e-9, atol=1e-9)
            @assert isapprox(v, ref; rtol=1e-9, atol=1e-9)
            return g[to_graph_order]
        end
        v0, g0 = first_call.value
        name == :birats && check_birats(graph, gm, x, order, first(reference))
        name == :methadone && check_methadone(graph, points, reference, gradients, label)
        if name in (:endo, :beetles) || haskey(choice_sizes, name)
            for (p, lp, g) in zip(points, reference, gradients)
                check_normalized(name, graph, p, lp, g)
            end
        end
        @assert isapprox(v0, first(reference); rtol=1e-9, atol=1e-9)
        @assert all(isapprox.(g0[to_graph_order], first(gradients); rtol=1e-7, atol=1e-7))
        if isnothing(reference_gradients)
            reference_gradients = gradients
        else
            for (g, ref) in zip(gradients, reference_gradients)
                @assert all(isapprox.(g, ref; rtol=1e-7, atol=1e-7))
            end
        end
        if label in (:plan, :table, :stores, :scalar, :recompute)
            plan = model.evaluation_mode.plan
            repeated = [
                (b.layout isa Int ? b.layout : :variable, b.rounds) for
                b in plan.batches if b isa JuliaBUGS.Model._RepeatedBatch
            ]
            @info "Graph schedule" name label repeated groups = length(plan.batches) bytes = Base.summarysize(
                plan
            )
            reuse = count(b -> b isa JuliaBUGS.Model._ReductionBatch, plan.batches)
            if recompute && label in (:recompute, :plan)
                @assert (label == :plan ? reuse > 0 : reuse == 0)
            end
            if reuse > 0
                @info "Reused reductions" name label reuse
            end
        end
        push!(inputs, (label, gm, initial, setup, first_call.time))
    end
    for (p, gradient) in zip(points, reference_gradients)
        check_direction(graph, p, gradient)
    end
    # Rotate the order each round. Enter the world containing the new node
    # functions *outside* the timed loops, as in a top-level benchmark.
    times = Dict(label => Float64[] for (label, _) in modes)
    for round in 1:rounds
        for (label, gm, q, setup, first_call) in circshift(inputs, round - 1)
            d = Base.invokelatest(
                measure, LogDensityProblems.logdensity, gm.base_model, q, seconds
            )
            g = Base.invokelatest(
                measure, LogDensityProblems.logdensity_and_gradient, gm, q, seconds
            )
            push!(times[label], g[1])
            row = (
                name,
                label,
                length(x),
                round,
                d...,
                g...,
                setup,
                first_call,
                nameof(typeof(ad)),
            )
            println(join(row, ','))
            flush(stdout)
        end
    end
    microseconds = Dict(k => median(t) / 1000 for (k, t) in times)
    reference_mode = if rewritten
        :rewritten
    elseif haskey(microseconds, :source)
        :source
    else
        :graph
    end
    ratio = microseconds[reference_mode] / microseconds[:plan]
    @info "Median density and gradient time" name microseconds reference_mode ratio
end

function run_graph_plan_benchmarks(args)
    BLAS.set_num_threads(1)
    cpu = Sys.cpu_info()[1].model
    @info "Environment" VERSION cpu Threads.nthreads() pkgversion(Mooncake)
    println(
        "model,mode,dimension,round,density_ns,density_bytes,gradient_ns,gradient_bytes,setup_seconds,first_gradient_seconds,backend",
    )
    selected = Symbol[]
    seconds = 0.2
    rounds = 6
    for arg in args
        if startswith(arg, "--rounds=")
            rounds = parse(Int, split(arg, '='; limit=2)[2])
        elseif startswith(arg, "--seconds=")
            seconds = parse(Float64, split(arg, '='; limit=2)[2])
        elseif startswith(arg, "--")
            arg in (
                "--skip-graph",
                "--forward",
                "--with-table",
                "--with-stores",
                "--scalar",
                "--recompute",
                "--separate",
                "--rewritten",
            ) || throw(ArgumentError("Unknown option $arg"))
        else
            push!(selected, Symbol(arg))
        end
    end
    rounds > 0 && isfinite(seconds) && seconds > 0 ||
        throw(ArgumentError("Rounds and seconds must be positive and finite"))
    for (i, name) in enumerate(isempty(selected) ? benchmark_examples : selected)
        compare_modes(
            name;
            seconds,
            rounds,
            include_graph="--skip-graph" ∉ args,
            source_first=iseven(i),
            forward="--forward" ∈ args,
            with_table="--with-table" ∈ args,
            with_stores="--with-stores" ∈ args,
            scalar="--scalar" ∈ args,
            recompute="--recompute" ∈ args,
            rewritten="--rewritten" ∈ args,
            separate="--separate" ∈ args,
        )
        GC.gc()
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    run_graph_plan_benchmarks(ARGS)
end
