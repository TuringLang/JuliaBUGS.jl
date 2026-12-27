# Optional independent reference checks. Run with the benchmark environment
# on Julia 1.13 and pass example names to check a subset.
include("graph_plan.jl")
using ForwardDiff, Test
using JuliaBUGS: AbstractPPL, Distributions
using LogDensityProblems: dimension, logdensity, logdensity_and_gradient

# For Bones the probability of category k is the difference of two logistic
# tails. Its log derivative is delta * (1 - lower - upper), including the
# two extreme categories. This avoids differentiating zero-probability bins.
function bones_gradient(graph, x)
    data = JuliaBUGS.BUGSExamples.bones.data
    gradient = -0.001 .* x
    for (k, vn) in enumerate(JuliaBUGS.model_parameters(graph))
        i = only(AbstractPPL.getoptic(vn).ix)
        for j in 1:(data.nInd)
            category = data.grade[i, j]
            ismissing(category) && continue
            tail(c) = inv(1 + exp(-data.delta[j] * (x[k] - data.gamma[j, c])))
            lower = category == 1 ? 1.0 : tail(category - 1)
            upper = category == data.ncat[j] ? 0.0 : tail(category)
            gradient[k] += data.delta[j] * (1 - lower - upper)
        end
    end
    return gradient
end

function reference_gradient(name, graph, x, density)
    # On the two Leuk models, dual arithmetic at zero risk can produce NaNs.
    if name ∉ (:leuk, :leukfr, :bones)
        result = ForwardDiff.DiffResults.GradientResult(x)
        ForwardDiff.gradient!(result, t -> logdensity(graph, t), x)
        primal = ForwardDiff.DiffResults.value(result)
        if isfinite(primal)
            @test isapprox(density, primal; rtol=1e-9, atol=1e-8)
            return ForwardDiff.DiffResults.gradient(result)
        end
        # A dual-valued matrix can fail a symmetry check (Jaws on Julia 1.12).
        # Never use a zero gradient from a rejected point as the reference.
        @warn "Non-finite ForwardDiff primal. Checking each coordinate numerically." name primal
    end
    h = 2e-4
    numerical = map(eachindex(x)) do i
        f(r) = logdensity(graph, x .+ r .* (i .== eachindex(x)))
        (8 * (f(h) - f(-h)) - (f(2h) - f(-2h))) / (12h)
    end
    name == :bones || return numerical
    analytic = bones_gradient(graph, x)
    @test all(isapprox.(numerical, analytic; atol=1e-7, rtol=1e-7))
    return analytic
end

function check_parameter_space(graph, model, stored)
    x = JuliaBUGS.getparams(graph)
    @test JuliaBUGS.getparams(model) == x
    jitter = x .+ 0.001 .* sin.(eachindex(x))
    continuous = copy(jitter)
    lengths =
        graph.transformed ? graph.transformed_var_lengths : graph.untransformed_var_lengths
    i = 1
    for vn in JuliaBUGS.model_parameters(graph)
        node = graph.g[vn]
        dist = node.node_function(graph.evaluation_env, node.loop_vars)
        j = i + lengths[vn] - 1
        if Distributions.value_support(typeof(dist)) === Distributions.Discrete
            continuous[i:j] .= x[i:j]
        end
        i = j + 1
    end
    # Also compare the behavior on deliberately invalid discrete coordinates.
    for q in (x, continuous, jitter)
        ref = try
            logdensity(graph, q)
        catch err
            err isa Union{InexactError,BoundsError} || rethrow()
            @test_throws typeof(err) logdensity(model, q)
            continue
        end
        @test isapprox(logdensity(model, q), ref; rtol=1e-9, atol=1e-8)
    end
    @test isequal(stored, model.evaluation_env)
end

function validate_graph_plan(name)
    Random.seed!(123)
    graph = benchmark_model(name)
    model = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
    stored = deepcopy(model.evaluation_env)
    @test JuliaBUGS.model_parameters(graph) == JuliaBUGS.model_parameters(model)
    @test dimension(graph) == dimension(model)
    @test isnothing(model.log_density_computation_function)
    for t in (true, false)
        check_parameter_space(
            JuliaBUGS.settrans(graph, t), JuliaBUGS.settrans(model, t), stored
        )
    end
    name in (:hearts, :biopsies, :eyes, :cervix) && return nothing
    target = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))
    @test target.base_model.evaluation_mode isa JuliaBUGS.UseGraphPlan
    x = JuliaBUGS.getparams(graph)
    for q in (x, x .+ 0.001 .* sin.(eachindex(x)))
        density = logdensity(graph, q)
        value, gradient = logdensity_and_gradient(target, q)
        ref = reference_gradient(name, graph, q, density)
        @test isfinite(density) && isfinite(value)
        @test isapprox(value, density; atol=1e-8, rtol=1e-9)
        @test all(isfinite, gradient) && all(isfinite, ref)
        @test all(isapprox.(gradient, ref; atol=1e-7, rtol=1e-7))
        scaled_error = maximum(abs.(gradient .- ref) ./ max.(1, abs.(ref)); init=0.0)
        @info "Gradient check" name scaled_error
    end
    @test isequal(model.evaluation_env, stored)
end

function run_validation(args)
    BLAS.set_num_threads(1)
    examples = JuliaBUGS.BUGSExamples
    selected =
        isempty(args) ? (keys(examples.vol_1)..., keys(examples.vol_2)...) : Symbol.(args)
    @testset "Check planned densities and gradients" begin
        for name in selected
            @testset "$name" begin
                validate_graph_plan(name)
            end
            flush(stderr)
            flush(stdout)
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    run_validation(ARGS)
end
