# Fit the bundled BUGS examples and compare the posteriors with their published results.
# These fits take too long for the test suite. From the root of the repository:
#
#     julia --project=JuliaBUGS/test --threads=4 JuliaBUGS/test/reference_fits.jl [example...]
#
# Without arguments, every example in `SETTINGS` is fitted. `SEED` sets the random seed.

using ADTypes: AutoForwardDiff, AutoMooncake
using AbstractMCMC: MCMCThreads, sample
using AdvancedHMC: NUTS
using ForwardDiff: ForwardDiff
using JuliaBUGS
using JuliaBUGS.BUGSExamples: VOLUME_1, VOLUME_2
using MCMCChains: Chains, ess, ess_rhat, mcse
using Mooncake: Mooncake
using Printf: @sprintf
using StableRNGs: StableRNG
using Statistics: mean, std

const N_SAMPLES = 5_000
const N_ADAPTS = 1_000
const CHAINS_PER_START = 2

# A fit that misses one of these counts as not converged, whatever the comparison says.
const MAX_RHAT = 1.01
const MIN_ESS = 400
const MAX_DIVERGENT = 0.001

# The largest accepted difference, in standard errors of that difference. With about 120
# comparisons, a correct posterior exceeds it in fewer than 1 in 100 runs.
const MAX_Z = 4
# The largest difference in a mean that may go unnoticed, in posterior standard deviations.
const MAX_TOLERANCE = 0.3

const GENERATED = (
    mode=JuliaBUGS.UseGeneratedLogDensityFunction(), adtype=AutoMooncake(; config=nothing)
)
# ForwardDiff is much faster than Mooncake for the few parameters left after marginalization.
const MARGINALIZED = (mode=JuliaBUGS.UseAutoMarginalization(), adtype=AutoForwardDiff())

const SETTINGS = (
    rats=GENERATED,
    seeds=GENERATED,
    equiv=GENERATED,
    stacks=GENERATED,
    dugongs=GENERATED,
    eyes=MARGINALIZED,
    beetles=GENERATED,
    alligators=GENERATED,
    endo=GENERATED,
)

# Reference quantities that the chain stores under another name or leaves out.
const DERIVED = Dict(
    (:eyes, "P[1]") => draws -> draws("P[1:2][1]"),
    (:eyes, "P[2]") => draws -> draws("P[1:2][2]"),
    (:eyes, "lambda[2]") => draws -> draws("lambda[1]") .+ draws("theta"),
)

# Half of the last published digit, as a standard error. BUGS prints four digits.
rounding_error(x) = exp10(floor(log10(abs(x))) - 3) / (2 * sqrt(3))

"""
    compare(x, reference)

Compare draws `x`, an iterations by chains matrix, with a published mean and standard deviation.

Both sides have Monte Carlo error. BUGS publishes it for the mean only, so the error of the
published standard deviation comes from the published effective sample size and the error per
effective draw seen in `x`.
"""
function compare(x::AbstractMatrix, reference)
    chain = Chains(reshape(x, size(x, 1), 1, size(x, 2)), [:x])
    only_value(table, column) = only(table.nt[column])

    diagnostics = ess_rhat(chain)
    ess_std = only_value(ess(chain; kind=std), :ess)
    mcse_mean = only_value(mcse(chain; kind=mean), :mcse)
    mcse_std = only_value(mcse(chain; kind=std), :mcse)
    reference_ess = (reference.std / reference.mc_error)^2

    error_mean = hypot(mcse_mean, reference.mc_error, rounding_error(reference.mean))
    error_std = hypot(
        mcse_std, mcse_std * sqrt(ess_std / reference_ess), rounding_error(reference.std)
    )
    return (
        mean=mean(x),
        std=std(x),
        z_mean=(mean(x) - reference.mean) / error_mean,
        z_std=(std(x) - reference.std) / error_std,
        tolerance=MAX_Z * error_mean / reference.std,
        rhat=only_value(diagnostics, :rhat),
        ess=min(only_value(diagnostics, :ess), ess_std),
    )
end

function fit(rng, example, inits, (; mode, adtype))
    model = JuliaBUGS.compile(example.model_def, example.data, inits)
    model = JuliaBUGS.set_evaluation_mode(model, mode)
    model = JuliaBUGS.BUGSModelWithGradient(model, adtype)
    return sample(
        rng,
        model,
        NUTS(0.9),
        MCMCThreads(),
        N_SAMPLES,
        CHAINS_PER_START;
        chain_type=Chains,
        n_adapts=N_ADAPTS,
        discard_initial=N_ADAPTS,
        progress=false,
    )
end

function check(io, name, seed)
    example = merge(VOLUME_1, VOLUME_2)[name]
    rng = StableRNG(seed)
    # Starting from both published sets of initial values lets R-hat notice chains that
    # stay where they started.
    seconds = @elapsed chains = map((example.inits, example.inits_alternative)) do inits
        fit(rng, example, inits, SETTINGS[name])
    end
    # The chain prints `b[1, 2]` where BUGS has `b[1,2]`.
    columns = Dict(replace(string(c), " " => "") => c for c in names(first(chains)))
    draws(variable) =
        mapreduce(hcat, chains) do chain
            Matrix{Float64}(chain[:, columns[variable], :].data)
        end

    divergent = mean(draws("numerical_error"))
    rows = map(collect(pairs(example.reference_results))) do (variable, reference)
        x = get(DERIVED, (name, string(variable)), draws -> draws(string(variable)))(draws)
        (; variable, reference, compare(x, reference)...)
    end

    converged =
        divergent <= MAX_DIVERGENT &&
        all(row -> row.rhat <= MAX_RHAT && row.ess >= MIN_ESS, rows)
    outcome = if !converged
        "not converged"
    elseif any(row -> !(abs(row.z_mean) <= MAX_Z && abs(row.z_std) <= MAX_Z), rows)
        "DISAGREES"
    elseif any(row -> !(row.tolerance <= MAX_TOLERANCE), rows)
        "too imprecise"
    else
        "agrees"
    end

    println(io, "### ", name, ": ", outcome, "\n")
    println(
        io, @sprintf("%.0f s, %.2f%% divergent transitions\n", seconds, 100 * divergent)
    )
    println(io, "| | mean | published | z | std | published | z | R-hat | ESS |")
    println(io, "|:--|--:|--:|--:|--:|--:|--:|--:|--:|")
    for row in rows
        println(
            io,
            @sprintf(
                "| `%s` | %.4g | %.4g | %.1f | %.4g | %.4g | %.1f | %.3f | %.0f |",
                row.variable,
                row.mean,
                row.reference.mean,
                row.z_mean,
                row.std,
                row.reference.std,
                row.z_std,
                row.rhat,
                row.ess
            )
        )
    end
    println(io)
    return outcome
end

function main(args)
    selected = isempty(args) ? collect(keys(SETTINGS)) : Symbol.(args)
    unknown = setdiff(selected, keys(SETTINGS))
    isempty(unknown) || error(
        "No settings for $(join(unknown, ", ")). Choose from $(join(keys(SETTINGS), ", ")).",
    )
    seed = parse(Int, get(ENV, "SEED", "1"))

    outcomes = map(selected) do name
        report = IOBuffer()
        outcome = try
            check(report, name, seed)
        catch err
            @error "$name failed" exception = (err, catch_backtrace())
            println(report, "### ", name, ": error, see the log\n")
            "error"
        end
        text = String(take!(report))
        print(text)
        flush(stdout)
        if haskey(ENV, "GITHUB_STEP_SUMMARY")
            open(io -> print(io, text), ENV["GITHUB_STEP_SUMMARY"], "a")
        end
        name => outcome
    end

    failed = filter(!=("agrees") ∘ last, outcomes)
    println(length(selected) - length(failed), " of ", length(selected), " examples agree.")
    foreach(((name, outcome),) -> println(name, ": ", outcome), failed)
    return isempty(failed) ? 0 : 1
end

exit(main(ARGS))
