# Stock sampler configurations for the national lapwing model.
include("lapwing.jl")
using JuliaBUGS: Gibbs, EnumeratedSampler
using AbstractPPL: getsym
using ADTypes: AutoForwardDiff
using AdvancedHMC: NUTS, DenseEuclideanMetric
using DifferentiationInterface, ForwardDiff # load the AbstractPPL gradient backend
using Distributions: MvNormal
using FiniteDiff: finite_difference_hessian
using LinearAlgebra: Diagonal, Symmetric, cholesky
using Optim: Optim
using OrderedCollections: OrderedDict
using MCMCDiagnosticTools: ess_rhat
using Statistics: mean, std

const coefficients = [
    @varname(alpha1),
    @varname(beta1),
    @varname(alphaa),
    @varname(betaa),
    @varname(alphar),
    @varname(betar),
    @varname(alphal),
    @varname(betal),
]

function lapwing_gibbs(model)
    (; counts, T) = model.data
    blocks = OrderedDict()
    widths = if counts == 1
        (0.07, 0.06, 0.015, 0.015, 0.02, 0.001, 0.1, 0.005, 0.4)
    else
        (0.025, 0.02, 0.012, 0.012, 0.012, 0.0006, 0.06, 0.003, 0.5)
    end
    for (v, w) in zip([coefficients; @varname(tauy)], widths)
        blocks[v] = RWMH([Normal(0, w)]) # tauy moves on the log scale
    end
    if counts == 1
        # Single-site exact blocks avoid enumerating products of finite supports.
        for t in 2:T
            blocks[@varname(Na[t])] = EnumeratedSampler()
            if t < T
                blocks[@varname(N1[t])] =
                    t == 2 ? EnumeratedSampler() : RWMH([DiscreteUniform(-25, 25)])
            end
        end
    else
        for lo in 2:8:T
            adults = [@varname(Na[t]) for t in lo:min(T, lo + 7)]
            juveniles = [@varname(N1[t]) for t in lo:min(T - 1, lo + 7)]
            blocks[adults] = RWMH(fill(Normal(0, 8), length(adults)))
            isempty(juveniles) ||
                (blocks[juveniles] = RWMH(fill(Normal(0, 10), length(juveniles))))
        end
    end
    return Gibbs(model, blocks)
end

# Start the four chains at different coefficients and a smoothed census.
# Initialization affects the chain, not the model or priors.
function lapwing_start(i)
    a = (i - 2.5) / 3
    na = [
        1000.0
        1000.0
        [mean(data.y[max(3, t - 2):min(data.T, t + 2)]) for t in 3:(data.T)]
    ]
    return (;
        Na=na,
        N1=0.25 .* na,
        alpha1=0.4 + a / 4,
        beta1=-0.1 + a / 10,
        alphaa=1.4 + a / 3,
        betaa=-0.2 + a / 10,
        alphar=-0.6 + a / 4,
        betar=-0.02 + a / 100,
        alphal=-4 + a / 3,
        betal=-0.03 + a / 100,
        tauy=inv((150 + 40a)^2),
    )
end

const normal_scales = (;
    Na=40.0,
    N1=20.0,
    tauy=0.3,
    alpha1=0.05,
    beta1=0.05,
    alphaa=0.05,
    betaa=0.04,
    alphar=0.05,
    betar=0.003,
    alphal=0.08,
    betal=0.004,
)

# The mode and curvature are proposal inputs. MH still uses the BUGS target.
function normal_mode_curvature(model)
    x0 = JuliaBUGS.getparams(model)
    s = [normal_scales[getsym(v)] for v in JuliaBUGS.Model.model_parameters(model)]
    f(u) = -logdensity(model, x0 + s .* u)
    fit = Optim.optimize(
        f, zero(x0), Optim.LBFGS(), Optim.Options(; iterations=1000, g_tol=1e-5)
    )
    H = Symmetric(finite_difference_hessian(f, Optim.minimizer(fit)))
    return x0 + s .* Optim.minimizer(fit), H, s
end

function normal_rwmh(model)
    _, H, s = normal_mode_curvature(model)
    covariance = Diagonal(s) * inv(cholesky(H)) * Diagonal(s)
    return RWMH(MvNormal(Symmetric(covariance * (2.38^2 / length(s)))))
end

function lapwing_chain(i, method, joint_sampler)
    counts = method == "counts-rwmh"
    model = lapwing_model(; counts, initial=lapwing_start(i))
    draws = if method == "normal-gibbs"
        sample(
            Xoshiro(7100 + i),
            model,
            lapwing_gibbs(model),
            200;
            discard_initial=500,
            thinning=10,
            progress=false,
        )
    elseif method == "normal-rwmh"
        model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseGeneratedLogDensityFunction())
        sample(
            Xoshiro(8100 + i),
            model,
            joint_sampler,
            4000;
            initial_params=JuliaBUGS.getparams(model),
            discard_initial=20000,
            thinning=100,
            progress=false,
        )
    elseif method == "counts-rwmh"
        # A non-Gibbs comparison: one joint proposal with integer increments on counts.
        model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseGeneratedLogDensityFunction())
        vars = JuliaBUGS.Model.model_parameters(model)
        widths = (;
            tauy=0.15,
            alpha1=0.01,
            beta1=0.01,
            alphaa=0.005,
            betaa=0.005,
            alphar=0.006,
            betar=0.0003,
            alphal=0.03,
            betal=0.0015,
        )
        proposal = [
            if getsym(v) in (:Na, :N1)
                DiscreteUniform(-4, 4)
            else
                Normal(0, widths[getsym(v)])
            end for v in vars
        ]
        sample(
            Xoshiro(9900 + i),
            model,
            RWMH(proposal),
            4000;
            initial_params=JuliaBUGS.getparams(model),
            discard_initial=100000,
            thinning=100,
            progress=false,
        )
    elseif method == "normal-nuts"
        vars = JuliaBUGS.Model.model_parameters(model)
        metric = DenseEuclideanMetric(
            Matrix(Diagonal([normal_scales[getsym(v)]^2 for v in vars]))
        )
        d = sample(
            Xoshiro(700 + i),
            model,
            NUTS(0.8; metric, max_depth=6),
            600;
            adtype=AutoForwardDiff(),
            initial_params=JuliaBUGS.getparams(model),
            n_adapts=700,
            discard_initial=700,
            progress=false,
            verbose=false,
        )
        println(
            "Chain $i: $(count(x -> x.stats.numerical_error, d)) divergences; $(count(x -> x.stats.tree_depth == 6, d)) at maximum tree depth",
        )
        d
    end
    @assert all(d -> isfinite(d.stats.lp), draws)
    vars = [
        coefficients
        @varname(sigy)
        [@varname(Na[t]) for t in 2:(data.T)]
        [@varname(N1[t]) for t in 2:(data.T - 1)]
    ]
    return [d.params[v] for d in draws, v in vars]
end

if abspath(PROGRAM_FILE) == @__FILE__
    if ARGS == ["counts"]
        model = lapwing_model(; counts=true)
        # Six records = initialization followed by five full sweeps.
        draws = sample(Xoshiro(2004), model, lapwing_gibbs(model), 6; progress=false)
        println(
            "Log densities (initialization and five sweeps): ", [d.stats.lp for d in draws]
        )
    elseif length(ARGS) == 1 &&
        only(ARGS) in ("normal-gibbs", "counts-rwmh", "normal-nuts", "normal-rwmh")
        joint_sampler = if only(ARGS) == "normal-rwmh"
            pilot = lapwing_model(; initial=lapwing_start(1))
            normal_rwmh(
                JuliaBUGS.set_evaluation_mode(
                    pilot, JuliaBUGS.UseGeneratedLogDensityFunction()
                ),
            )
        end
        z = stack(
            fetch.([
                Threads.@spawn lapwing_chain(i, only(ARGS), joint_sampler) for i in 1:4
            ]);
            dims=2,
        )
        ds = ess_rhat(z)
        println(
            "All 78 parameters: max Rhat = ",
            maximum(ds.rhat),
            ", min bulk ESS = ",
            minimum(ds.ess),
        )
        # Table 1 is a direct reference only for the Normal national model.
        paper_mean = (0.543, -0.197, 1.550, -0.243, -0.668, -0.027, -3.910, -0.034, 28599)
        paper_sd = (0.069, 0.060, 0.071, 0.039, 0.095, 0.005, 0.087, 0.004, 8615)
        println("parameter\tmean\tTable1_Normal_mean\tSD\tTable1_Normal_SD\tRhat\tbulk_ESS")
        for (i, v) in enumerate([coefficients; @varname(sigy)])
            col = view(z, :, :, i)
            println(
                join(
                    (
                        v,
                        mean(col),
                        paper_mean[i],
                        std(col),
                        paper_sd[i],
                        ds.rhat[i],
                        ds.ess[i],
                    ),
                    '\t',
                ),
            )
        end
    else
        error(
            "Expected counts (five Gibbs sweeps), normal-gibbs, counts-rwmh, normal-rwmh or normal-nuts",
        )
    end
end
