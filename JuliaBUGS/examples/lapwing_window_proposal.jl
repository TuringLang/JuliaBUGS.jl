# A conditional independence proposal for one count window, not a Gibbs sampler.
using AbstractPPL: getoptic
using Distributions: logdiffcdf
using LinearAlgebra: isposdef

# AdvancedMH passes the conditioned model to propose, but not to the Hastings
# ratio. Keep the same proposal parameters for both directions of that step.
# Build a separate instance (and relaxation) for each window in each chain.
mutable struct LapwingWindowProposal{F,L}
    fit::F
    mu::Vector{Float64}
    factor::L
end

function lapwing_window_proposal(normal, mode, precision, names, block)
    b = Int[indexin(block, names)...]
    r = setdiff(eachindex(names), b)
    rest = names[r]
    qbb = Symmetric(precision[b, b])
    A = qbb \ precision[b, r]
    factor = cholesky(inv(qbb)).L
    perm = invperm([b; r])
    # Differentiate the graph evaluator: the generated evaluator writes into Float64 arrays.
    relax = JuliaBUGS.set_evaluation_mode(deepcopy(normal), JuliaBUGS.UseGraph())
    function fit(env)
        xr = map(rest) do v
            x = getoptic(v)(getproperty(env, getsym(v)))
            return getsym(v) == :tauy ? log(x) : Float64(x)
        end
        mu = mode[b] - A * (xr - mode[r])
        f(q) = logdensity(relax, [q; xr][perm])
        g = ForwardDiff.gradient(f, mu)
        H = -ForwardDiff.hessian(f, mu)
        if all(isfinite, g) && all(isfinite, H) && isposdef(Symmetric(H))
            C = inv(Symmetric(H))
            return mu + C * g, cholesky(Symmetric(C)).L
        end
        return mu, factor
    end
    return AdvancedMH.StaticProposal(LapwingWindowProposal(fit, copy(mode[b]), factor))
end

function lattice_normal(p::LapwingWindowProposal, j, e)
    m = p.mu[j]
    for i in 1:(j - 1)
        m += p.factor[j, i] * e[i]
    end
    return Normal(m, p.factor[j, j])
end

function AdvancedMH.propose(
    rng::AbstractRNG,
    prop::AdvancedMH.StaticProposal{false,<:LapwingWindowProposal},
    model::LogDensityModel,
    x,
)
    p = prop.proposal
    p.mu, p.factor = p.fit(model.logdensity.evaluation_env)
    y = similar(p.mu)
    e = similar(y)
    for j in eachindex(y)
        d = lattice_normal(p, j, e)
        y[j] = round(mean(d) + std(d) * randn(rng))
        e[j] = (y[j] - mean(d)) / std(d)
    end
    return y
end

function lattice_logmass(p::LapwingWindowProposal, y)
    e = similar(p.mu)
    lp = 0.0
    for j in eachindex(y)
        d = lattice_normal(p, j, e)
        lp += logdiffcdf(d, y[j] + 0.5, y[j] - 0.5)
        e[j] = (y[j] - mean(d)) / std(d)
    end
    return lp
end

function AdvancedMH.logratio_proposal_density(
    prop::AdvancedMH.StaticProposal{false,<:LapwingWindowProposal}, state, candidate
)
    return lattice_logmass(prop.proposal, state) - lattice_logmass(prop.proposal, candidate)
end
