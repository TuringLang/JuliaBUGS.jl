# British lapwings: integrated population index and ring-recovery model.
# Brooks, King & Morgan (2004), Animal Biodiversity and Conservation 27.1, Annex.
using JuliaBUGS
using AbstractMCMC: sample
using AdvancedMH: RWMH
using Distributions: Binomial, DiscreteUniform, Normal, Poisson
using LogDensityProblems: logdensity
using Random: Xoshiro

# The Annex does not specify the integer initial priors. Use a broad count prior
# rather than rounding draws from the Normal model or fixing the initial counts.
lapwing_initial(counts, mu) = counts == 1 ? DiscreteUniform(0, 4000) : Normal(mu, 1000)
lapwing_recruits(counts, mu) = counts == 1 ? Poisson(mu) : Normal(mu, sqrt(mu))
function lapwing_survivors(counts, n, p)
    return counts == 1 ? Binomial(Int(n), p) : Normal(n * p, sqrt(n * p * (1 - p)))
end
function lapwing_recovery(i, juvenile, adult, reporting)
    T = promote_type(typeof(juvenile), eltype(adult), eltype(reporting))
    p = fill!(similar(adult, T, length(adult) + 1), zero(T))
    alive = one(juvenile)
    for j in i:length(adult)
        survival = j == i ? juvenile : adult[j]
        p[j] = alive * (1 - survival) * reporting[j]
        alive *= survival
    end
    p[end] = 1 - sum(p)
    return p
end
JuliaBUGS.@bugs_primitive lapwing_initial lapwing_recruits lapwing_survivors lapwing_recovery

lapwing = @bugs begin
    alpha1 ~ dnorm(0, 0.01)
    alphaa ~ dnorm(0, 0.01)
    alphar ~ dnorm(0, 0.01)
    alphal ~ dnorm(0, 0.01)
    beta1 ~ dnorm(0, 0.01)
    betaa ~ dnorm(0, 0.01)
    betar ~ dnorm(0, 0.01)
    betal ~ dnorm(0, 0.01)
    tauy ~ dgamma(0.001, 0.001)
    sigy = 1 / tauy # observation variance, not standard deviation

    for t in 1:K
        phi1[t] = ilogit(alpha1 + beta1 * f[t])
        phia[t] = ilogit(alphaa + betaa * f[t])
        rho[t] = exp(alphar + betar * t)
        lambda[t] = ilogit(alphal + betal * (t + 1))
    end

    for t in 1:2
        N1[t] ~ lapwing_initial(counts, 200)
        Na[t] ~ lapwing_initial(counts, 1000)
    end
    # Poisson recruits and binomial survivors, or their Normal approximations.
    for t in 3:T
        mean1[t] = Na[t - 1] * rho[t - 1] * phi1[t - 1]
        N1[t] ~ lapwing_recruits(counts, mean1[t])
        Na[t] ~ lapwing_survivors(counts, N1[t - 1] + Na[t - 1], phia[t - 1])
        y[t] ~ dnorm(Na[t], tauy)
    end
    for t in 3:(T - 1)
        r[t - 2] = (Na[t + 1] + N1[t + 1]) / (Na[t] + N1[t])
    end

    # Cohort i can be recovered in year j >= i, or never (last column).
    for i in 1:K
        p[i, 1:(K + 1)] = lapwing_recovery(i, phi1[i], phia[:], lambda[:])
        rel[i] = sum(m[i, :])
        m[i, 1:(K + 1)] ~ dmulti(p[i, :], rel[i])
    end
end

observations = include("lapwing_data.jl")
data = (; observations..., T=length(observations.y), K=size(observations.m, 1))
# The Annex labels the productivity starts alphap/betap, but uses alphar/betar in the model.
inits = (;
    tauy=1.0,
    Na=[1000.0; 1000.0; data.y[3:end]],
    N1=fill(400.0, data.T),
    alpha1=1.0,
    alphaa=2.0,
    alphar=-2.0,
    alphal=-4.0,
    beta1=-2.0,
    betaa=0.1,
    betar=-0.7,
    betal=-0.3,
)
function lapwing_model(; counts=false, initial=inits)
    if counts
        initial = merge(initial, (; Na=round.(Int, initial.Na), N1=round.(Int, initial.N1)))
    end
    return compile(lapwing, (; data..., counts=Int(counts)), initial)
end

if abspath(PROGRAM_FILE) == @__FILE__
    model = lapwing_model()
    x0 = JuliaBUGS.getparams(model)
    println("Initial log density: ", logdensity(model, x0))

    # Short execution check, not the million-iteration analysis in the paper.
    sampler = RWMH([Normal(0, 0.01 * max(1, abs(x))) for x in x0])
    draws = sample(Xoshiro(2004), model, sampler, 200; initial_params=x0, progress=false)
    println(
        "Finite log densities: ",
        count(d -> isfinite(d.stats.lp), draws),
        "/",
        length(draws),
    )
    println("Final log density: ", last(draws).stats.lp)
end
