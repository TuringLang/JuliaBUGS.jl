# Independent score differences and gradients for the three bundled
# examples with grouped observations. Run in the benchmark environment.
include("graph_plan.jl")
using Test
using JuliaBUGS: AbstractPPL
using LogDensityProblems: logdensity, logdensity_and_gradient

function scalar_coordinates(model)
    at = Dict{Tuple{Symbol,Int},Int}()
    for (k, vn) in enumerate(JuliaBUGS.model_parameters(model))
        ix = AbstractPPL.getoptic(vn)
        j = ix isa AbstractPPL.Iden ? 0 : only(ix.ix)
        at[AbstractPPL.getsym(vn), j] = k
    end
    @assert length(at) == LogDensityProblems.dimension(model)
    return at
end

# Constants independent of x are omitted. We evaluate the analytic
# expressions with MPFR, without AD, Bijectors or distribution calls.
function dogs_reference(d, at, x, trans)
    index = [at[:alpha, 0], at[:beta, 0]]
    p = x[index]
    g = zeros(BigFloat, 2)
    total = BigFloat(0)
    u = inv.(1 .+ exp.(-p))
    width = 10 - BigFloat("0.00001")
    if trans
        p = width .* u .- 10
        total += sum(log.(u) .+ log1p.(-u))
    end
    for i in 1:(d.Dogs)
        successes = d.Y[i, 1]
        for j in 2:(d.Trials)
            failures = j - 1 - successes
            eta = successes * p[1] + failures * p[2]
            if iszero(d.Y[i, j])
                total += eta
                slope = one(eta)
            else
                total += log(-expm1(eta))
                slope = -inv(expm1(-eta))
            end
            g[1] += slope * successes
            g[2] += slope * failures
            successes += d.Y[i, j]
        end
    end
    if trans
        g = g .* (width .* u .* (1 .- u)) .+ (1 .- 2 .* u)
    end
    return total, g[invperm(index)]
end

function leukemia_reference(d, at, x, trans)
    g = zero(x)
    rate = BigFloat("0.001")
    shift = trans ? 0 : 1 # log-Jacobian cancels the minus one
    k = at[:beta, 0]
    beta = x[k]
    total = -beta^2 / 2_000_000
    g[k] = -beta / 1_000_000
    if haskey(d, :Npairs)
        t = at[:tau, 0]
        tau = trans ? exp(x[t]) : x[t]
        a = rate - shift + BigFloat(d.Npairs) / 2
        total += a * log(tau) - rate * tau
        g[t] = a / tau - rate
        for l in 1:(d.Npairs)
            b = at[:b, l]
            total -= tau * x[b]^2 / 2
            g[b] -= tau * x[b]
            g[t] -= x[b]^2 / 2
        end
        trans && (g[t] *= tau)
    end
    for j in 1:(d.T)
        h = at[:dL0, j]
        hazard = trans ? exp(x[h]) : x[h]
        shape = rate * (d.t[j + 1] - d.t[j]) / 10
        total += (shape - shift) * log(hazard) - rate * hazard
        slope = shape - shift - rate * hazard
        for i in 1:(d.N)
            time = d.var"obs.t"[i]
            # Outside the risk set, count and intensity are both
            # identically zero. No evaluation of log(0) is needed.
            time + d.eps < d.t[j] && continue
            count = d.t[j + 1] - time >= d.eps ? d.fail[i] : 0
            b = haskey(d, :Npairs) ? at[:b, d.pair[i]] : 0
            eta = beta * d.Z[i] + (iszero(b) ? 0 : x[b]) + log(hazard)
            lambda = exp(eta)
            total += count * eta - lambda
            slope += count - lambda
            g[k] += (count - lambda) * d.Z[i]
            iszero(b) || (g[b] += count - lambda)
        end
        g[h] = trans ? slope : slope / hazard
    end
    return total, g
end

# Check the symbolic derivatives independently at a noninitial point.
function reference_error(f, d, at, x, trans)
    h = BigFloat(2)^(-60)
    _, g = f(d, at, x, trans)
    return maximum(eachindex(x)) do k
        plus, minus = copy(x), copy(x)
        plus[k] += h
        minus[k] -= h
        slope = (first(f(d, at, plus, trans)) - first(f(d, at, minus, trans))) / (2h)
        abs(slope - g[k]) / max(1, abs(g[k]))
    end
end

function check_grouped(name, ad)
    Random.seed!(123)
    base = benchmark_model(name)
    data = getfield(JuliaBUGS.BUGSExamples, name).data
    reference = name == :dogs ? dogs_reference : leukemia_reference
    for trans in (true, false)
        graph = JuliaBUGS.settrans(base, trans)
        model = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
        M = JuliaBUGS.Model
        blocks = [
            M._forward_width(b) for
            b in model.evaluation_mode.plan.batches if b isa M._RepeatedBatch
        ]
        @test blocks == [name == :dogs ? 4 : 2]
        wrapper = JuliaBUGS.BUGSModelWithGradient(model, ad)
        at = scalar_coordinates(model)
        x = JuliaBUGS.getparams(model)
        index = eachindex(x)
        probe = x .+ 0.37 .* sin.(index)
        oracle_error = reference_error(reference, data, at, BigFloat.(probe), trans)
        @test oracle_error < 1e-28
        v0 = logdensity(graph, x)
        c0, _ = reference(data, at, BigFloat.(x), trans)
        score_error = gradient_error = 0.0
        for q in (x, probe, x .- 0.53 .* cos.(index), x)
            c, dx = reference(data, at, BigFloat.(q), trans)
            v, g = logdensity_and_gradient(wrapper, q)
            @test v ≈ logdensity(graph, q)
            dv = abs((v - v0) - Float64(c - c0))
            dg = maximum(abs.(g .- Float64.(dx)) ./ max.(1, abs.(Float64.(dx))))
            @test dv < 1e-8
            @test dg < 1e-9
            score_error = max(score_error, dv)
            gradient_error = max(gradient_error, dg)
        end
        @info "Grouped analytic check" name trans score_error gradient_error oracle_error
    end
end

function grouped_checks(args)
    forward = "--forward" in args
    ad = forward ? AutoMooncakeForward(; config=nothing) : AutoMooncake(; config=nothing)
    names = Symbol.(filter(!=("--forward"), args))
    setprecision(BigFloat, 192) do
        @testset "Grouped observation derivatives" begin
            for name in (isempty(names) ? (:dogs, :leuk, :leukfr) : names)
                @testset "$name" begin
                    check_grouped(name, ad)
                end
            end
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    grouped_checks(ARGS)
end
