# Run a single preparation in a fresh Julia process from JuliaBUGS.
# julia --project=benchmark benchmark/graph_plan_setup.jl coupled plan [--separate]
include("graph_plan.jl")

function cold_setup(name, mode; separate=false)
    Random.seed!(123)
    BLAS.set_num_threads(1)
    m = benchmark_model(name)
    graph = separate ? separate_functions(m) : m
    x = JuliaBUGS.getparams(m)
    y = LogDensityProblems.logdensity(m, x)
    @assert LogDensityProblems.logdensity(graph, x) ≈ y
    switch = @elapsed begin
        if mode == :source
            plan = JuliaBUGS.set_evaluation_mode(
                graph, JuliaBUGS.UseGeneratedLogDensityFunction()
            )
        elseif mode == :table
            plan = table_model(graph)
        elseif mode == :plan
            plan = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
        else
            throw(ArgumentError("Expected source, table or plan"))
        end
    end
    T = mode == :source ? JuliaBUGS.UseGeneratedLogDensityFunction : JuliaBUGS.UseGraphPlan
    @assert plan.evaluation_mode isa T
    order = permutation(graph, plan)
    q = x[order]
    @assert JuliaBUGS.getparams(plan) ≈ q
    prepare = @elapsed wrapper = JuliaBUGS.BUGSModelWithGradient(
        plan, AutoMooncake(; config=nothing)
    )
    @assert wrapper.base_model.evaluation_mode isa T
    first_call = @elapsed value, g = LogDensityProblems.logdensity_and_gradient(wrapper, q)
    @assert value ≈ y
    check_direction(m, x, g[invperm(order)])
    total = switch + prepare + first_call
    bytes = mode == :source ? missing : Base.summarysize(plan.evaluation_mode.plan)
    @info "First gradient from a compiled graph" name mode separate switch prepare first_call total bytes
    if mode != :source
        batches = plan.evaluation_mode.plan.batches
        @info "Stored batches" kinds = map(b -> nameof(typeof(b)), batches)
    end
    return nothing
end

# Isolate the cost of building a concrete graph from that of planning it.
# The sizes describe retained objects. The allocation counters during
# construction also include temporary arrays and compilation.
function build_cost(kind, n)
    data = (; N=n, y=sin.(1.0:n))
    if kind == :plate
        program = @bugs begin
            theta ~ dnorm(0, 1)
            lambda ~ dgamma(2, 2)
            for i in 1:N
                y[i] ~ dnorm(theta, lambda)
            end
        end
        init = (; theta=0.2, lambda=1.4)
    else
        program = @bugs begin
            x[N] ~ dnorm(0, 1)
            for i in 1:(N - 1)
                x[i] ~ dnorm(x[i + 1], 1)
            end
            for i in 1:N
                y[i] ~ dnorm(x[i], 4)
            end
        end
        init = (; x=cos.(1.0:n))
    end
    GC.gc()
    graph = @timed compile(program, data, init)
    g = graph.value.g
    plan = @timed JuliaBUGS.set_evaluation_mode(graph.value, JuliaBUGS.UseGraphPlan())
    x = JuliaBUGS.getparams(graph.value)
    @assert LogDensityProblems.logdensity(graph.value, x) ≈
        LogDensityProblems.logdensity(plan.value, x)
    # An opaque closure reaches global method tables and compiler caches.
    # Count the graph and its metadata without those shared objects.
    excluded = Union{DataType,Core.TypeName,Core.MethodInstance,Module,Function}
    return (
        kind,
        n,
        JuliaBUGS.Graphs.nv(g),
        JuliaBUGS.Graphs.ne(g),
        graph.time,
        plan.time,
        graph.bytes,
        plan.bytes,
        Base.summarysize(g; exclude=excluded),
        Base.summarysize(plan.value.evaluation_mode.plan),
    )
end

function scaling()
    BLAS.set_num_threads(1)
    Random.seed!(123)
    println(
        "case,n,nodes,edges,graph_s,plan_s,graph_alloc,plan_alloc,graph_bytes,plan_bytes"
    )
    for kind in (:plate, :backward)
        build_cost(kind, 16)
        for n in (128, 1024, 8192, 65536), _ in 1:3
            println(join(build_cost(kind, n), ','))
            flush(stdout)
        end
    end
end

function selector_cost(n, count, use_pairs)
    # The control uses an algebraically equivalent, syntactically distinct
    # second subscript. The extra observation keeps every cell in the target.
    if use_pairs
        program = @bugs begin
            for i in 1:N
                for j in 1:N
                    a[i, j] ~ dnorm(0, 1)
                end
            end
            for k in 1:K
                z[k] ~ dcat(p[1:N])
                y[k] ~ dnorm(a[z[k], z[k]], 1)
            end
            w ~ dnorm(sum(a[1:N, 1:N]), 1)
        end
    else
        program = @bugs begin
            for i in 1:N
                for j in 1:N
                    a[i, j] ~ dnorm(0, 1)
                end
            end
            for k in 1:K
                z[k] ~ dcat(p[1:N])
                y[k] ~ dnorm(a[z[k], z[k + 0]], 1)
            end
            w ~ dnorm(sum(a[1:N, 1:N]), 1)
        end
    end
    a = reshape(sin.(1.0:(n * n)), n, n)
    z = mod1.(1:count, n)
    y = cos.(1.0:count)
    w = 0.1
    data = (; N=n, K=count, p=fill(1 / n, n), y, w)
    init = (; a, z)
    GC.gc()
    setup = @timed compile(program, data, init)
    graph = setup.value
    edges = JuliaBUGS.Graphs.ne(graph.g)
    @assert edges == n * n + count * (1 + (use_pairs ? n : n * n)) (
        edges, n, count, use_pairs
    )
    plan = @timed JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
    x = JuliaBUGS.getparams(plan.value)
    @assert length(x) == n * n + count
    analytic =
        -count * log(n) -
        (
            (n * n + count + 1) * log(2π) +
            sum(abs2, a) +
            (w - sum(a))^2 +
            sum((y[i] - a[z[i], z[i]])^2 for i in eachindex(y))
        ) / 2
    @assert LogDensityProblems.logdensity(graph, x) ≈ analytic
    @assert LogDensityProblems.logdensity(plan.value, x) ≈ analytic
    excluded = Union{DataType,Core.TypeName,Core.MethodInstance,Module,Function}
    return (
        n,
        count,
        use_pairs,
        edges,
        setup.time,
        plan.time,
        setup.bytes,
        plan.bytes,
        Base.summarysize(graph.g; exclude=excluded),
        Base.summarysize(plan.value.evaluation_mode.plan),
    )
end
function selector_scaling()
    BLAS.set_num_threads(1)
    Random.seed!(33)
    for flag in (true, false)
        @info "Sanity check" selector_cost(3, 6, flag)
    end
    println(
        "n,count,paired,edges,compile_s,plan_s,compile_alloc,plan_alloc,graph_bytes,plan_bytes",
    )
    for n in (8, 16, 32, 64), r in 1:3, flag in (iseven(r), isodd(r))
        println(join(selector_cost(n, 256, flag), ','))
        flush(stdout)
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    if ARGS == ["--scale"]
        scaling()
    elseif ARGS == ["--selectors"]
        selector_scaling()
    else
        cold_setup(Symbol(ARGS[1]), Symbol(ARGS[2]); separate="--separate" in ARGS)
    end
end
