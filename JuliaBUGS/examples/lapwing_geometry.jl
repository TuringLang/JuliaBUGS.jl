# Diagnose stock NUTS at its gradient evaluations, without changing its transition.
include("lapwing_sampling.jl")
using AbstractMCMC, AdvancedHMC, LinearAlgebra, Random, Statistics
using Distributions: logistic
using MCMCDiagnosticTools: mcse
import LogDensityProblems as LDP

mutable struct LapwingTrace{G,H}
    target::G
    chart::H
    adults::Vector{Int} # years whose counts feed the next transition
    young::Vector{Int}
    calls::Int
    invalid::Int
    first_invalid::Vector{Float64}
    min_adult2::Float64
    start_adult2::Float64
    first_trial_adult2::Float64
end

struct RecruitmentChart
    child::Int
    alpha1::Int
    beta1::Int
    alphar::Int
    betar::Int
end
function recruitment(c::RecruitmentChart, x, a)
    return x[a] *
           exp(x[c.alphar] + 2 * x[c.betar]) *
           logistic(x[c.alpha1] + data.f[2] * x[c.beta1])
end
logadult(tr) = tr.chart == :logsum || tr.chart isa RecruitmentChart

function sampler_coords(tr, x)
    tr.chart == :original && return x
    a, j = first(tr.adults), first(tr.young)
    y = copy(x)
    y[j] += x[a]
    logadult(tr) && (y[a] = log(x[a]))
    if tr.chart isa RecruitmentChart
        v = recruitment(tr.chart, x, a)
        y[tr.chart.child] = (x[tr.chart.child] - v) / sqrt(v)
    end
    return y
end

function model_coords(tr, y)
    tr.chart == :original && return y
    a, j = first(tr.adults), first(tr.young)
    x = copy(y)
    logadult(tr) && (x[a] = exp(y[a]))
    x[j] -= x[a]
    if tr.chart isa RecruitmentChart
        v = recruitment(tr.chart, x, a)
        x[tr.chart.child] = v + sqrt(v) * y[tr.chart.child]
    end
    return x
end

function logjac(tr, y, x)
    a = first(tr.adults)
    tr.chart isa RecruitmentChart && return y[a] + log(recruitment(tr.chart, x, a)) / 2
    return logadult(tr) ? y[a] : zero(eltype(y))
end

function chart_derivative(tr, x)
    tr.chart isa RecruitmentChart &&
        return ForwardDiff.jacobian(q -> sampler_coords(tr, q), x)
    D = Matrix{Float64}(I, length(x), length(x))
    a, j = first(tr.adults), first(tr.young)
    tr.chart != :original && (D[j, a] = 1)
    tr.chart == :logsum && (D[a, a] = inv(x[a]))
    return D
end

LDP.dimension(tr::LapwingTrace) = LDP.dimension(tr.target)
LDP.capabilities(::Type{<:LapwingTrace}) = LDP.LogDensityOrder{1}()
function LDP.logdensity(tr::LapwingTrace, y)
    x = model_coords(tr, y)
    return LDP.logdensity(tr.target, x) + logjac(tr, y, x)
end

function LDP.logdensity_and_gradient(tr::LapwingTrace, y)
    x = model_coords(tr, y)
    a, j = first(tr.adults), first(tr.young)
    lp, g = LDP.logdensity_and_gradient(tr.target, x)
    if tr.chart isa RecruitmentChart
        # Differentiate only the coordinate map. JuliaBUGS still supplies the
        # complete model-space gradient, and AdvancedHMC still does every step.
        lp += logjac(tr, y, x)
        gx = g
        g = ForwardDiff.gradient(y) do q
            xx = model_coords(tr, q)
            dot(gx, xx) + logjac(tr, q, xx)
        end
    elseif tr.chart != :original
        g[a] -= g[j] # d(S - a)/da = -1
        if tr.chart == :logsum
            lp += y[a]
            g[a] = x[a] * g[a] + 1 # inverse-map Jacobian contributes u to logp
        end
    end
    tr.calls += 1
    tr.min_adult2 = min(tr.min_adult2, x[a])
    if isnan(tr.first_trial_adult2) && x[a] != tr.start_adult2
        tr.first_trial_adult2 = x[a]
    end
    if !isfinite(lp) || !all(isfinite, g)
        tr.invalid == 0 && copyto!(tr.first_invalid, x)
        tr.invalid += 1
    end
    return lp, g
end

function check_chart(tr, x, C)
    y = sampler_coords(tr, x)
    @assert model_coords(tr, y) ≈ x
    a = first(tr.adults)
    value, g = LDP.logdensity_and_gradient(tr, y)
    jac = logjac(tr, y, x)
    if tr.chart isa RecruitmentChart
        @assert isapprox(
            jac,
            first(logabsdet(ForwardDiff.jacobian(q -> model_coords(tr, q), y)));
            atol=1e-9,
        )
    end
    @assert isapprox(value - jac, LDP.logdensity(tr.target, x); atol=1e-8)
    rng = Xoshiro(512)
    for _ in 1:5
        v = cholesky(Symmetric(C)).L * normalize(randn(rng, length(x)))
        # At tiny adults a fixed differencing step spans appreciable curvature.
        h = tr.chart == :original ? min(1e-4, 0.001 * x[a] / abs(v[a])) : 1e-4
        slope(t) = (LDP.logdensity(tr, y + t * v) - LDP.logdensity(tr, y - t * v)) / (2t)
        fd = (4 * slope(h / 2) - slope(h)) / 3
        @assert isapprox(fd, dot(g, v); rtol=1e-5, atol=1e-5) (fd, dot(g, v), h, x[a])
    end
end

# A linear sum change with a transported metric should leave the physical
# leapfrog path unchanged. Couple momenta as covectors, not by equal RNG seeds.
function check_affine(raw, affine, x, C)
    D = chart_derivative(affine, x)
    p = cholesky(Symmetric(C)).U \ randn(Xoshiro(89), length(x))
    function advance(tr, q, r, metric)
        h = Hamiltonian(DenseEuclideanMetric(metric), AbstractMCMC.LogDensityModel(tr))
        z = AdvancedHMC.step(Leapfrog(0.02), h, AdvancedHMC.phasepoint(h, q, r), 8)
        return model_coords(tr, z.θ), z.r
    end
    xx, pp = advance(raw, x, p, C)
    yy, rr = advance(affine, sampler_coords(affine, x), D' \ p, D * C * D')
    @assert all(isapprox.(xx, yy; atol=1e-8, rtol=1e-9))
    @assert all(isapprox.(pp, D' * rr; atol=1e-8, rtol=1e-9))
end

csvrow(io, xs...) = println(io, join(xs, ','))

function geometry_chain(out, chart, i, names, covariance, anchor, n_warm, n_draws)
    m = lapwing_model(; initial=lapwing_start(i))
    vars = JuliaBUGS.Model.model_parameters(m)
    perm = Int[indexin(vars, names)...]
    C = covariance[perm, perm]
    x = JuliaBUGS.getparams(m)
    grad = JuliaBUGS.BUGSModelWithGradient(m, AutoForwardDiff())
    idx(v) = only(findall(==(v), vars))
    adults = [idx(@varname(Na[t])) for t in 2:(data.T - 1)]
    young = [idx(@varname(N1[t])) for t in 2:(data.T - 1)]
    trace(c) = LapwingTrace(grad, c, adults, young, 0, 0, similar(x), Inf, NaN, NaN)
    tr = if chart == :innovation
        sites = [
            @varname(N1[3]),
            @varname(alpha1),
            @varname(beta1),
            @varname(alphar),
            @varname(betar)
        ]
        trace(RecruitmentChart(idx.(sites)...))
    else
        trace(chart)
    end
    a, j = first(adults), first(young)
    @assert x[a] == 1000 # same physical anchor in every chain
    D = chart_derivative(tr, anchor[perm])
    M = Matrix(Symmetric(D * C * D'))
    check_chart(tr, x, M)
    if chart == :original && i == 1
        check_affine(tr, trace(:sum), x, C)
    end
    kernel = HMCKernel(
        Trajectory{MultinomialTS}(Leapfrog(0.1), GeneralisedNoUTurn(; max_depth=6))
    )
    nuts = HMCSampler(
        kernel, DenseEuclideanMetric(M), StepSizeAdaptor(0.95, kernel.τ.integrator)
    )
    model = AbstractMCMC.LogDensityModel(tr)
    rng = Xoshiro(9310 + i)
    _, state = AbstractMCMC.step(
        rng, model, nuts; initial_params=sampler_coords(tr, x), n_adapts=n_warm
    )
    for _ in 2:n_warm
        _, state = AbstractMCMC.step(rng, model, nuts, state; n_adapts=n_warm)
    end
    draws = zeros(n_draws, length(x))
    open(joinpath(out, "events-$chart-$i.csv"), "w") do io
        csvrow(
            io,
            "draw,div,depth,gradients,invalid,step_size,max_energy_error,start_a2,end_a2,min_trial_a2,first_trial_a2,first_step_center,first_step_scale,first_bad_a2,first_bad_sum2,min_bad_adult,adult_year,min_bad_total,total_year",
        )
        for k in 1:n_draws
            start = model_coords(tr, AbstractMCMC.getparams(state))
            tr.start_adult2, tr.first_trial_adult2 = start[a], NaN
            # First leapfrog position, conditional on the start but before the
            # fresh Gaussian momentum. In logsum these two values are in log units.
            eps = AdvancedHMC.step_size(state.κ.τ.integrator)
            center =
                AbstractMCMC.getparams(state)[a] -
                eps^2 / 2 * dot(M[a, :], state.transition.z.ℓπ.gradient)
            scale = eps * sqrt(M[a, a])
            tr.invalid = tr.calls = 0
            tr.min_adult2 = Inf
            t, state = AbstractMCMC.step(rng, model, nuts, state; n_adapts=n_warm)
            z = model_coords(tr, t.z.θ)
            @assert isfinite(t.stat.log_density) && z[a] > 0
            draws[k, :] = z
            bad = if tr.invalid == 0
                ("", "", "", "", "", "")
            else
                b = tr.first_invalid
                ba, ka = findmin(b[adults])
                bs, ks = findmin(b[adults] + b[young])
                (b[a], b[a] + b[j], ba, ka + 1, bs, ks + 1)
            end
            csvrow(
                io,
                k,
                Int(t.stat.numerical_error),
                t.stat.tree_depth,
                tr.calls,
                tr.invalid,
                t.stat.step_size,
                t.stat.max_hamiltonian_energy_error,
                start[a],
                z[a],
                tr.min_adult2,
                tr.first_trial_adult2,
                center,
                scale,
                bad...,
            )
        end
    end
    check_chart(tr, draws[n_draws ÷ 2, :], M)
    draws[:, idx(@varname(tauy))] .= exp.(-draws[:, idx(@varname(tauy))]) # physical sigy
    labels = replace(string.(vars), "tauy" => "sigy")
    open(joinpath(out, "draws-$chart-$i.csv"), "w") do io
        csvrow(io, labels...)
        for row in eachrow(draws)
            csvrow(io, row...)
        end
    end
    println("Finished $chart chain $i")
    flush(stdout)
    return (; labels, draws)
end

function run_geometry(out; n_warm=200, n_draws=400, charts=(:original, :logsum))
    mkpath(out)
    BLAS.set_num_threads(1)
    g = JuliaBUGS.set_evaluation_mode(
        lapwing_model(; initial=lapwing_start(1)),
        JuliaBUGS.UseGeneratedLogDensityFunction(),
    )
    names = JuliaBUGS.Model.model_parameters(g)
    anchor = JuliaBUGS.getparams(g)
    @assert anchor[findfirst(==(@varname(Na[2])), names)] == 1000
    C = cov(normal_rwmh(g).proposal.proposal) * (length(names) / 2.38^2)
    for chart in charts
        chains =
            fetch.([
                Threads.@spawn geometry_chain(
                    out, chart, i, names, C, anchor, n_warm, n_draws
                ) for i in 1:4
            ])
        labels = first(chains).labels
        @assert all(c -> c.labels == labels, chains)
        z = stack([c.draws for c in chains]; dims=2)
        d = ess_rhat(z)
        se = mcse(z)
        open(joinpath(out, "posterior-$chart.csv"), "w") do io
            csvrow(io, "parameter,mean,sd,rhat,bulk_ess,mean_mcse")
            for (k, v) in enumerate(labels)
                col = view(z, :, :, k)
                csvrow(io, v, mean(col), std(col), d.rhat[k], d.ess[k], se[k])
            end
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    if length(ARGS) == 2 && ARGS[2] == "innovation"
        run_geometry(ARGS[1]; n_draws=800, charts=(:innovation,))
    else
        run_geometry(only(ARGS))
    end
end
