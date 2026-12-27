# Finite-difference the model-space graph along valid parameter paths.
# Ordinary coordinate perturbations can leave a simplex or a symmetric
# matrix. Perturb in sampling coordinates, map back through the graph
# and compare the tangent pairing in model coordinates instead.
include("graph_plan.jl")
using JuliaBUGS: AbstractPPL, Bijectors
using LogDensityProblems: logdensity, logdensity_and_gradient
using Test

function forward_jac(graph, env)
    result = 0.0
    for vn in JuliaBUGS.model_parameters(graph)
        node = graph.g[vn]
        dist = node.node_function(env, node.loop_vars)
        value = AbstractPPL.getvalue(env, vn)
        result += Bijectors.logabsdetjac(Bijectors.bijector(dist), value)
    end
    return result
end

# The largest dose in Salm is 1000. A small change in gamma can move
# the exponential Poisson mean considerably. Differentiate the original
# log density in model coordinates to check the numerical stencil directly.
function salm_gradient(graph, env)
    (; alpha, beta, gamma, tau, lambda, x, y) = env
    lx = log.(x .+ 10)
    residual = y .- exp.(alpha .+ beta .* lx .+ gamma .* x .+ lambda)
    return map(JuliaBUGS.model_parameters(graph)) do vn
        key = AbstractPPL.getsym(vn)
        key == :alpha && return sum(residual) - 1e-6 * alpha
        key == :beta && return sum(residual .* lx) - 1e-6 * beta
        key == :gamma && return sum(residual .* x) - 1e-6 * gamma
        if key == :tau
            return (0.001 - 1 + length(lambda) / 2) / tau - 0.001 - sum(abs2, lambda) / 2
        end
        @assert key == :lambda
        ix = AbstractPPL.getoptic(vn).ix
        return residual[ix...] - tau * lambda[ix...]
    end
end

function path_difference(graph, raw, z, d, h, g)
    data = map((-2, -1, 1, 2)) do k
        moved, _ = AbstractPPL.evaluate!!(graph, z .+ (k * h) .* d)
        y = JuliaBUGS.getparams(raw, moved)
        return logdensity(raw, y), y
    end
    (va, a), (vb, b), (vc, c), (vd, e) = data
    slope = (8 * (vc - vb) + (va - vd)) / (12h)
    tangent = (8 .* (c .- b) .+ (a .- e)) ./ (12h)
    paired = dot(g, tangent)
    err = abs(slope - paired) / max(1, abs(slope))
    return (; slope, paired, err)
end

function check_paths(name, ad)
    Random.seed!(123)
    graph = benchmark_model(name)
    raw = JuliaBUGS.settrans(graph, false)
    plan = JuliaBUGS.set_evaluation_mode(raw, JuliaBUGS.UseGraphPlan())
    target = JuliaBUGS.BUGSModelWithGradient(plan, ad)
    @test target.base_model.evaluation_mode isa JuliaBUGS.UseGraphPlan
    initial = JuliaBUGS.getparams(graph)
    z0 = collect(eachindex(initial))
    for z in (initial, initial .+ 0.001 .* sin.(z0))
        env, t = AbstractPPL.evaluate!!(graph, z)
        x = JuliaBUGS.getparams(raw, env)
        v, g = logdensity_and_gradient(target, x)
        @test isfinite(v) && all(isfinite, g)
        @test isapprox(v, logdensity(raw, x); atol=1e-8, rtol=1e-9)
        @test isapprox(v - forward_jac(graph, env), t; atol=1e-8, rtol=1e-9)
        if name == :salm
            expected = salm_gradient(raw, env)
            analytic = maximum(abs.(g .- expected) ./ max.(1, abs.(expected)))
            @info "Salm analytic gradient" analytic
            @test analytic < 1e-9
        end
        for d in (sin.(0.741 .* z0), cos.(2.437 .* z0))
            h = 2e-4
            (; slope, paired, err) = path_difference(graph, raw, z, d, h, g)
            @info "Model-space path" name slope paired err
            flush(stderr)
            @test isapprox(paired, slope; rtol=1e-6, atol=1e-6)
            if name == :salm
                half = path_difference(graph, raw, z, d, h / 2, g).err
                quarter = path_difference(graph, raw, z, d, h / 4, g).err
                @info "Salm step refinement" half quarter
                @test quarter < 1e-7
            end
        end
    end
end
function check_transforms(args)
    BLAS.set_num_threads(1)
    ad = if "--forward" in args
        AutoMooncakeForward(; config=nothing)
    else
        AutoMooncake(; config=nothing)
    end
    all = JuliaBUGS.BUGSExamples
    names = Symbol.(filter(!=("--forward"), args))
    selected = isempty(names) ? (keys(all.vol_1)..., keys(all.vol_2)...) : names
    @testset "Model-space gradients on constrained paths" begin
        for name in selected
            name in (:hearts, :biopsies, :eyes, :cervix) && continue
            @info "Preparing" name
            @testset "$name" begin
                check_paths(name, ad)
            end
        end
    end
end
if abspath(PROGRAM_FILE) == @__FILE__
    check_transforms(ARGS)
end
