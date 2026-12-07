# Fit the national count model without enumerating its integer trajectories.
include("lapwing_sampling.jl")
using AbstractMCMC: LogDensityModel
using AbstractPPL: condition
using AdvancedHMC: HMC, Leapfrog
using AdvancedMH: AdvancedMH, MetropolisHastings, SymmetricRandomWalkProposal
using LinearAlgebra: BLAS
using MCMCDiagnosticTools: ess, mcse
using Random: AbstractRNG
using Statistics: cov, quantile
include("lapwing_window_proposal.jl")

struct LatticeIncrements{D}
    gaussian::D
    integer_indices::Vector{Int}
end

# Round increments, not population estimates. The increment law is symmetric:
# round(-d) == -round(d). Never clip a proposal at a population boundary.
function AdvancedMH.propose(
    rng::AbstractRNG,
    p::SymmetricRandomWalkProposal{<:LatticeIncrements},
    ::LogDensityModel,
    x,
)
    d = rand(rng, p.proposal.gaussian)
    for j in p.proposal.integer_indices
        d[j] = round(d[j])
    end
    return x + d
end

function lapwing_hybrid(
    model,
    names,
    covariance,
    method="hybrid";
    mh_steps=1,
    relaxation=nothing,
    adtype=AutoForwardDiff(),
)
    vars = JuliaBUGS.Model.model_parameters(model)
    iscount(v) = getsym(v) in (:Na, :N1)
    windows = method in ("windows", "conditional-windows")
    h = if method == "hybrid" || windows
        filter(!iscount, vars)
    else
        filter(v -> getsym(v) in (:alphal, :betal, :tauy), vars)
    end
    m = setdiff(vars, h)
    # Conditional covariance is the inverse of the *block of the precision*.
    # Use each conditioned model's flat order, not the order of the sampler map.
    precision = if isnothing(relaxation)
        inv(Symmetric(Matrix(covariance) * (length(names) / 2.38^2)))
    else
        relaxation.precision
    end
    function block_cov(block)
        idx = Int[indexin(block, names)...]
        return inv(Symmetric(precision[idx, idx]))
    end
    function flat_order(group)
        JuliaBUGS.Model.model_parameters(condition(model, setdiff(vars, group)))
    end
    hmc = HMC(
        3;
        integrator=Leapfrog(0.55),
        metric=DenseEuclideanMetric(Matrix(block_cov(flat_order(h)))),
    )
    blocks = OrderedDict()
    blocks[h] = (hmc, adtype)
    mh_groups = if windows
        [
            intersect(
                m,
                vcat(
                    [@varname(Na[t]) for t in lo:min(lo + 7, data.T)],
                    [@varname(N1[t]) for t in lo:min(lo + 7, data.T - 1)],
                ),
            ) for lo in 2:8:(data.T)
        ]
    elseif method == "three-block"
        early = [@varname(Na[2]), @varname(N1[2]), @varname(Na[3]), @varname(N1[3])]
        (setdiff(m, early), early)
    else
        (m,)
    end
    for group in mh_groups
        order = flat_order(group)
        proposal = if method == "conditional-windows"
            lapwing_window_proposal(relaxation.model, relaxation.mode, precision, names, order)
        else
            SymmetricRandomWalkProposal(
                LatticeIncrements(
                    MvNormal(Symmetric(block_cov(order) * (2.38^2 / length(group)))),
                    findall(iscount, order),
                ),
            )
        end
        mh = MetropolisHastings(proposal)
        blocks[group] = mh_steps == 1 ? mh : (mh, mh_steps)
    end
    return Gibbs(model, blocks)
end

function lapwing_count_chain(
    i,
    names,
    covariance,
    out;
    method="joint",
    mh_steps=1,
    relaxation=nothing,
    adtype=AutoForwardDiff(),
    keep=if method == "joint"
        8000
    elseif method == "conditional-windows"
        19000
    else
        4000
    end,
    burn=if method == "joint"
        100000
    elseif method == "reblocked" && mh_steps == 1
        20000
    else
        2000
    end,
    thin=if method == "joint"
        100
    elseif method == "reblocked" && mh_steps == 1
        30
    else
        2
    end,
)
    method in
    ("joint", "hybrid", "reblocked", "three-block", "windows", "conditional-windows") ||
        error("Unknown method: $method")
    hybrid = method != "joint"
    !hybrid && mh_steps != 1 && error("MH steps per block apply only inside Gibbs")
    initial = lapwing_start(i)
    initial.Na[2] = (100, 550, 950, 1300)[i]
    initial.N1[2] = 1400 - initial.Na[2]
    graph = lapwing_model(; counts=true, initial)
    model = if hybrid
        graph
    else
        JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGeneratedLogDensityFunction())
    end
    sampler = if hybrid
        lapwing_hybrid(graph, names, covariance, method; mh_steps, relaxation, adtype)
    else
        vars = JuliaBUGS.Model.model_parameters(model)
        order = Int[indexin(vars, names)...]
        indices = findall(v -> getsym(v) in (:Na, :N1), vars)
        proposal = LatticeIncrements(MvNormal(Symmetric(covariance[order, order])), indices)
        MetropolisHastings(SymmetricRandomWalkProposal(proposal))
    end
    hmc_accept = Bool[]
    numerical_error = Bool[]
    groups = hybrid ? collect(keys(sampler.sampler_map)) : []
    mh_accept = [Bool[] for _ in groups[2:end]]
    function observe(rng, m, s, draw, state, n; kwargs...)
        st = state.sub_states[first(groups)].transition.stat
        push!(hmc_accept, st.is_accept)
        push!(numerical_error, st.numerical_error)
        for (k, acc) in enumerate(mh_accept)
            push!(acc, state.sub_states[groups[k + 1]].accepted)
        end
        if n == 1 || n % 1000 == 0
            println(
                "Gibbs chain $i: retained $n/$keep draws; HMC errors in saved draws: $(sum(numerical_error))",
            )
            flush(stdout)
        end
    end
    x = JuliaBUGS.getparams(model)
    lp = logdensity(model, x)
    @assert isfinite(lp) &&
        isapprox(lp, logdensity(graph, JuliaBUGS.getparams(graph)); atol=1e-8, rtol=0)
    if hybrid
        println(
            "Starting Gibbs chain $i ($adtype): discard $burn, retain $keep, thin by $thin"
        )
        flush(stdout)
    end
    draws = sample(
        Xoshiro((hybrid ? 11700 : 10700) + i),
        model,
        sampler,
        keep;
        initial_params=x,
        discard_initial=burn,
        thinning=thin,
        progress=false,
        callback=hybrid ? observe : nothing,
    )
    monitored = [
        coefficients
        @varname(sigy)
        [@varname(Na[t]) for t in 2:(data.T)]
        [@varname(N1[t]) for t in 2:(data.T - 1)]
    ]
    z = [d.params[v] for d in draws, v in monitored]
    @assert all(d -> isfinite(d.stats.lp), draws) &&
        all(isinteger, view(z, :, 10:size(z, 2)))
    graph_vars = JuliaBUGS.Model.model_parameters(graph)
    for d in draws[1:max(1, keep ÷ 10):end]
        q = [v == @varname(tauy) ? log(d.params[v]) : d.params[v] for v in graph_vars]
        @assert isapprox(d.stats.lp, logdensity(graph, q); atol=1e-8, rtol=0)
    end
    open(joinpath(out, "counts-$i.csv"), "w") do io
        print(io, join(monitored, ','), ",lp,")
        if hybrid
            println(
                io,
                "hmc_accepted,mh_accepted,numerical_error",
                join(",mh_accepted_$k" for k in 2:length(mh_accept)),
            )
        else
            println(io, "accepted")
        end
        for (j, (row, d)) in enumerate(zip(eachrow(z), draws))
            stats = if hybrid
                (
                    hmc_accept[j],
                    first(mh_accept)[j],
                    numerical_error[j],
                    (acc[j] for acc in Iterators.drop(mh_accept, 1))...,
                )
            else
                (d.stats.accepted,)
            end
            println(io, join(row, ','), ',', d.stats.lp, ',', join(Int.(stats), ','))
        end
    end
    if hybrid
        println(
            "Hybrid chain $i: kept-step HMC/MH accept $(mean(hmc_accept))/$(mean.(mh_accept)); HMC numerical errors $(sum(numerical_error))",
        )
    else
        println(
            "Finished count chain $i; retained-step acceptance = ",
            mean(d.stats.accepted for d in draws),
        )
    end
    flush(stdout)
    return (; z, monitored)
end

function fit_lapwing_counts(out; method="joint", kwargs...)
    mkpath(out)
    BLAS.set_num_threads(1)
    normal = JuliaBUGS.set_evaluation_mode(
        lapwing_model(; initial=lapwing_start(1)),
        JuliaBUGS.UseGeneratedLogDensityFunction(),
    )
    names = JuliaBUGS.Model.model_parameters(normal)
    covariance, relaxation = if method == "conditional-windows"
        mode, H, s = normal_mode_curvature(normal)
        precision = Symmetric(Diagonal(inv.(s)) * H * Diagonal(inv.(s)))
        nothing, (; model=normal, mode, precision)
    else
        cov(normal_rwmh(normal).proposal.proposal), nothing # scaled for a joint move
    end
    chains =
        fetch.([
            Threads.@spawn lapwing_count_chain(
                i, names, covariance, out; method, relaxation, kwargs...
            ) for i in 1:4
        ])
    z = stack([c.z for c in chains]; dims=2)
    ds = ess_rhat(z)
    tails = ess(z; kind=:tail)
    errors = mcse(z)
    open(joinpath(out, "summary.csv"), "w") do io
        println(io, "parameter,mean,sd,rhat,bulk_ess,tail_ess,mcse_mean")
        for (j, v) in enumerate(first(chains).monitored)
            col = view(z, :, :, j)
            println(
                io,
                join(
                    (v, mean(col), std(col), ds.rhat[j], ds.ess[j], tails[j], errors[j]),
                    ',',
                ),
            )
        end
    end
    println(
        "All 78 parameters: max Rhat = $(maximum(ds.rhat)), min bulk ESS = $(minimum(ds.ess)), min tail ESS = $(minimum(tails))",
    )
    adults = view(z, :, :, 10) # Na[2]
    threshold = quantile(vec(adults[:, 1:2]), 0.05)
    for (i, chain) in enumerate(eachcol(adults))
        low = chain .<= threshold
        println(
            "Chain $i: Na[2] ≤ $threshold share $(mean(low)), entries $(count(diff(Int.(low)) .== 1))",
        )
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    1 <= length(ARGS) <= 3 ||
        error("Expected output directory [method [MH steps per block]]")
    fit_lapwing_counts(
        first(ARGS); method=get(ARGS, 2, "joint"), mh_steps=parse(Int, get(ARGS, 3, "1"))
    )
end
