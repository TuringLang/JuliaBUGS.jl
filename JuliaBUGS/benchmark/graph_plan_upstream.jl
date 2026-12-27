# Run this same file in two Julia processes with different projects.
# First run "source DIR MODELS..." against an unmodified JuliaBUGS,
# then "plan DIR MODELS..." with this checkout. The two CSVs are
# compatible with summarize_graph_plan.jl. See graph_plan_schedules.md.
using ADTypes, Chairmarks, JuliaBUGS, LinearAlgebra, LogDensityProblems, Mooncake
using Random, Statistics

# A name identifies a draw, not an element of the flat vector. Preserve
# the order of the sampling coordinates within multivariate draws.
function coordinates(model)
    @assert model.transformed
    ids = Tuple{String,Int}[]
    for vn in JuliaBUGS.model_parameters(model)
        for j in 1:model.transformed_var_lengths[vn]
            push!(ids, (string(vn), j))
        end
    end
    @assert allunique(ids) && length(ids) == LogDensityProblems.dimension(model)
    p = sortperm(ids)
    return ids[p], p
end

function check_point(graph, gm, q, to_graph, to_model)
    x = q[to_graph]
    y = q[to_model]
    ref = LogDensityProblems.logdensity(graph, x)
    lp = LogDensityProblems.logdensity(gm.base_model, y)
    value, grad = LogDensityProblems.logdensity_and_gradient(gm, y)
    @assert isfinite(value) && all(isfinite, grad)
    @assert isapprox(lp, ref; atol=1e-9, rtol=1e-9)
    @assert isapprox(value, ref; atol=1e-9, rtol=1e-9)
    g = grad[invperm(to_model)]
    d = cos.(eachindex(x))
    f(t) = LogDensityProblems.logdensity(graph, x .+ t .* d)
    h = 2e-4
    slope = (8 * (f(h) - f(-h)) - (f(2h) - f(-2h))) / (12h)
    @assert isapprox(dot(g[to_graph], d), slope; rtol=1e-6, atol=1e-6)
    return [value; g]
end

function measure_call(f::F, model, x, seconds) where {F}
    f(model, x)
    sample = median(Chairmarks.@be $f($model, $x) seconds = seconds)
    return sample.time * 1e9, sample.bytes
end

function compare_upstream(name, mode, dir; rounds=10, seconds=0.35)
    Random.seed!(123)
    source = mode === :source
    (; model_def, data, inits) = getfield(JuliaBUGS.BUGSExamples, name)
    graph = compile(model_def, data, inits)
    ids, pg = coordinates(graph)
    path = joinpath(dir, "$name.tsv")
    # Read data as numbers only. Neither code nor Julia objects cross
    # the boundary between the two package revisions.
    lines = source ? String[] : readlines(path)
    source || @assert length(lines) == 4 && first(lines) == repr(ids)
    numbers(i) = parse.(Float64, split(lines[i], '\t'))
    initial = JuliaBUGS.getparams(graph)[pg]
    q = source ? initial : numbers(2)
    @assert length(q) == length(initial)

    selector = source ? JuliaBUGS.UseGeneratedLogDensityFunction : JuliaBUGS.UseGraphPlan
    setup = @elapsed begin
        model = JuliaBUGS.set_evaluation_mode(graph, selector())
        @assert model.evaluation_mode isa selector
        gm = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))
        @assert gm.base_model.evaluation_mode isa selector
    end
    labels, pm = coordinates(gm.base_model)
    @assert ids == labels && JuliaBUGS.getparams(model)[pm] ≈ initial
    to_graph = invperm(pg)
    to_model = invperm(pm)
    y = q[to_model]
    first_call = @elapsed LogDensityProblems.logdensity_and_gradient(gm, y)
    results = map((q, q .+ 0.001 .* sin.(eachindex(q)))) do point
        check_point(graph, gm, point, to_graph, to_model)
    end
    if source
        open(path, "w") do io
            println(io, repr(ids))
            for row in (q, results...)
                println(io, join(row, '\t'))
            end
        end
    else
        for (i, row) in enumerate(results)
            ref = numbers(i + 2)
            @assert length(ref) == length(row)
            @assert isapprox(first(row), first(ref); rtol=1e-9, atol=1e-9)
            delta = maximum(abs.(row .- ref) ./ max.(1, abs.(ref)))
            @assert delta < 1e-7
            @info "Matched upstream" name i delta
        end
    end

    for round in 1:rounds
        d = Base.invokelatest(
            measure_call, LogDensityProblems.logdensity, gm.base_model, y, seconds
        )
        g = Base.invokelatest(
            measure_call, LogDensityProblems.logdensity_and_gradient, gm, y, seconds
        )
        row = (name, mode, length(q), round, d..., g..., setup, first_call, :AutoMooncake)
        println(join(row, ','))
        flush(stdout)
    end
end

function run_upstream(args)
    length(args) >= 3 || error("Expected source|plan DIR MODELS...")
    mode = Symbol(first(args))
    @assert mode in (:source, :plan)
    @assert isdefined(JuliaBUGS, :UseGraphPlan) == (mode === :plan)
    BLAS.set_num_threads(1)
    @info "Upstream comparison" VERSION pkgdir(JuliaBUGS) pkgversion(Mooncake) mode
    dir = mode === :source ? mkpath(args[2]) : args[2]
    println(
        "model,mode,dimension,round,density_ns,density_bytes,gradient_ns,gradient_bytes,setup_seconds,first_gradient_seconds,backend",
    )
    for name in Symbol.(args[3:end])
        compare_upstream(name, mode, dir)
        GC.gc()
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    run_upstream(ARGS)
end
