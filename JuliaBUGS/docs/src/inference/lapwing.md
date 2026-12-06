# Debugging inference for British lapwings

How many birds survived a cold winter? A census can tell us that the breeding population fell, but not whether fewer adults survived or fewer young birds joined it. Brooks, King & Morgan (2004) combined a British lapwing census with records of ringed birds to distinguish those explanations. Their WinBUGS model gives us a useful inference test: can we recover the published estimates **and** explore the population histories consistent with them?

## Two observations of one population

The model tracks two unobserved quantities each year: first-year birds `N1[t]` and adults `Na[t]`. It connects them to two kinds of observations:

- **34 annual census indices.** `y[t]` measures adult abundance across the surveyed sites, not the number of lapwings in all of Britain. In BUGS notation, `y[t] ~ dnorm(Na[t], tauy)`: `tauy` is the observation **precision**, and the paper reports `sigy = 1 / tauy`, the **variance**.
- **35 cohorts of ringed birds.** Each row of `m` records how many birds ringed in one year were recovered dead in each subsequent interval, including the first interval after ringing. The last column counts birds never recovered. A multinomial likelihood accounts for surviving until an interval, dying in it, and being reported. The juvenile and adult survival probabilities are shared with the census model: information about survival from ring recoveries helps explain a change in the census.

Here is the annual population update from `examples/lapwing.jl`:

```julia
for t in 3:T
    mean1[t] = Na[t - 1] * rho[t - 1] * phi1[t - 1]
    N1[t] ~ lapwing_recruits(counts, mean1[t])
    Na[t] ~ lapwing_survivors(counts, N1[t - 1] + Na[t - 1], phia[t - 1])
    y[t] ~ dnorm(Na[t], tauy)
end
```

Adults produce young at rate `rho`; a fraction `phi1` survive their first year. The next adult population comes from both previous age classes surviving with probability `phia`. Survival depends on winter frost; productivity and reporting vary with year. The first two years have population priors; the first census observation enters at `t = 3`.

The Annex gives **two models** for these transitions. The count model draws recruits from a Poisson and survivors from a binomial. The Normal model replaces each transition with a continuous Normal of the same mean and variance. We use NUTS (the No-U-Turn Sampler) on the continuous model only. Switching between the two models changes the scientific target; changing coordinates within the Normal model does not.

## Establish a reference before diagnosing NUTS

For the national Normal model, the relevant comparison is the **Combined** column of the paper's Table 1. We used stock random-walk Metropolis from AdvancedMH, scaling its joint proposal using the curvature near a fitted posterior mode. Each proposal was still scored against the full JuliaBUGS model. Four chains ran 419,900 moves each.

| National Normal estimate | Paper: mean (SD) | Random-walk reference: mean (SD) |
|:--|--:|--:|
| Frost coefficient for first-year survival, `beta1` | −0.197 (0.060) | −0.196 (0.060) |
| Census observation variance, `sigy` | 28,599 (8,615) | 28,493 (8,543) |

All nine reported means were within 0.13 of a published posterior standard deviation. Across the 78 sampled parameters, the largest split R̂ was 1.005 and the smallest bulk effective sample size (ESS) was 949. R̂ compares variation within and between chains; bulk ESS estimates the information in correlated draws about the main body of a distribution. This gives us a useful independent reference, not exact answers for rare events.

## Follow a failing step to its child distribution

NUTS proposes moves by integrating a path in finite steps. A **divergence** warns that the numerical path was unreliable. It does not tell us which variable caused the problem, or even that the *returned draw* was invalid.

We recorded the trial positions at which NUTS evaluated the model. In the original coordinates, 56 of 70 divergent transitions tried a nonpositive `Na[2]`. Every returned `Na[2]` was positive. Why does this variable matter? Look one year downstream. For the Normal recruitment distribution, in Julia's `(mean, standard deviation)` convention:

```julia
μ = Na[2] * rho[2] * phi1[2]
# Conditional distribution of N1[3] given its parents:
Normal(μ, sqrt(μ))
```

For illustration, hold `rho[2] * phi1[2]` at 0.3. With 1,000 adults the young population has mean 300 and SD 17.3. With ten adults it has mean 3 and SD 1.7. A move of ten young birds goes from less than one SD to nearly six. At a negative adult value the square root is undefined. A single global scaling for NUTS can account for correlation, but it cannot make that conditional width constant.

We tested two changes of coordinates while keeping the priors, likelihood, and NUTS implementation fixed:

1. **Log adults and sample the population total.** Write `u = log(Na[2])` and `S = Na[2] + N1[2]`. Reconstruct `Na[2] = exp(u)` and `N1[2] = S - exp(u)`. This respects positivity and gives the sampler the total that predicts adult survivors. It eliminated the observed adult-boundary crossings, but `N1[3]` still had to follow a narrowing band, now centered on a multiple of `exp(u)`. Divergences **increased**. One chain spent all 400 draws below the reference first percentile for `Na[2]`; the other three never entered it.
2. **Also measure recruitment in conditional standard deviations.** Sample `z = (N1[3] - μ) / sqrt(μ)` instead of `N1[3]`. Reconstruct `N1[3] = μ + sqrt(μ) * z` before evaluating downstream factors. Now `z = 1` means one SD above expectation at *any* adult abundance. The example evaluates the original log density and adds the log change of volume, `u + log(μ) / 2`, once. It checks the inverse map, log density, and gradients; it does not replace the sampler.

The following comparison uses the **first 400 post-warmup draws from each of four chains** per row. Physical starting states and seeds were matched across representations. Each used a fixed dense metric based on the same local curvature, expressed in its own coordinates, and adapted its step size for 200 iterations (target acceptance 0.95, maximum tree depth 6). Diagnostics are for the reconstructed parameters, in the same units in every row.

| Variables sampled for the three nodes | Divergences / 1,600 | Largest R̂ | Smallest bulk ESS |
|:--|--:|--:|--:|
| `Na[2]`, `N1[2]`, `N1[3]` | 70 | 1.008 | 477 |
| `u`, `S`, `N1[3]` | 381 | 1.573 | 7 |
| `u`, `S`, `z` | 0 | 1.078 | 37 |

![Year-two adult abundance by draw for log adults and total: chain 3 stayed below the dashed reference cutoff for all 400 draws; chains 1, 2 and 4 stayed above it.](lapwing-traces.png)

The four traces show why it matters to keep chains separate. Pooling them would suggest that a quarter of the population histories had fewer than 142 adults in year two. In fact, only one chain was visiting that region, and it never left.

**Zero divergences did not establish good exploration either.** At 800 draws per chain the standardized-recruitment fit still had zero divergences, but its smallest bulk ESS was 123. We estimated a fifth-percentile cutoff for `Na[2]` from two reference chains. The other two reference chains spent 4.89% of draws below it. The four longer NUTS chains spent 1.88%, 13.63%, 5.63%, and 8.00% there. Their pooled `sigy` mean of 28,490 agrees with the paper but hides that disagreement about low adult abundance.

## Test the explanation at the same population histories

Two chains can report different divergence counts simply because one never visits a difficult region. To separate **getting there** from **taking a stable step there**, we replayed short, fixed-length integration paths from the same reference draws in each representation. We paired the random momenta using the metric transformation at a common anchor and held integration time and step size fixed. A replay failed on a nonfinite state or an energy increase greater than 1,000.

At step size 0.18, among 48 starts in the lowest 1% of `Na[2]`, **21** paths failed in the original variables, **48** with log adults and total alone, and **none** after standardizing recruitment. Among 48 starts from the upper 80%, all three passed every path. This supports a local explanation: the recruitment scale matters particularly at low adult abundance. We deliberately oversampled that region; these fractions are **not** posterior divergence rates. On another model, repeat the comparison in both the suspected region and an ordinary one, then check exploration separately in unrestricted chains.

## The count model has a different bottleneck

Integer populations cannot be moved by ordinary NUTS. We used JuliaBUGS's `Gibbs` with `EnumeratedSampler()` for finite count supports and random-walk Metropolis updates for the unbounded Poisson recruits and continuous parameters. The Annex asks for integer initial priors but does not specify them; the example uses independent discrete uniforms on 0–4,000 instead of rounding Normal draws.

At initialization `Na[3]` has 1,401 candidate values. Holding other parameters fixed, only four probability factors change: its own transition, its census observation `y[3]`, and the two next-year transitions `Na[4]` and `N1[4]`. The enumerator in the tested version visited a suffix of 381 graph nodes for each candidate, including all 35 ring-recovery rows. At two test states, normalizing just the four factors gave the same conditional probabilities as the full density (total variation distance below 6 × 10⁻¹²). This points to a general opportunity to skip unaffected factors, without writing a lapwing-specific Gibbs kernel.

Five stock Gibbs sweeps showed that the model runs, **not** that it has converged. The paper's Table 2 is for a single site, not this national count model. We do not have a validated national count fit.

## Reproduce the comparison

From the `JuliaBUGS/` directory of the repository, start with the short execution check. The model and Annex data are in `examples/lapwing.jl` and `examples/lapwing_data.jl`.

```sh
julia --project=examples -e 'using Pkg; Pkg.instantiate()'
julia --project=examples examples/lapwing.jl
```

Run the longer experiments separately. `normal-rwmh` prints the nine Table 1 comparisons; `counts` runs only the five Gibbs sweeps. The geometry and replay scripts write CSVs to the directory supplied on the command line.

```sh
julia -t4 --project=examples examples/lapwing_sampling.jl normal-rwmh
julia --project=examples examples/lapwing_sampling.jl counts
julia -t4 --project=examples examples/lapwing_geometry.jl results
julia -t4 --project=examples examples/lapwing_geometry.jl results innovation
julia -t2 --project=examples examples/lapwing_replay.jl results
```

To inspect a divergence, open `events-original-1.csv` in `results/`, filter on `div = 1`, and compare the returned adult value (`end_a2`) with the first nonfinite trial's adult value (`first_bad_a2`, blank if no trial was nonfinite). For exploration, use the per-chain `draws-*.csv` in population units. For the stress test, compare rows in `replay.csv` with the same `case` and `eps` across representations. These answer three different questions: **what failed during a move, where the chains spent time, and whether the same starting history was hard to integrate**.

**Source:** S. P. Brooks, R. King & B. J. T. Morgan (2004), [A Bayesian approach to combining animal abundance and demographic data](https://doi.org/10.32800/abc.2004.27.0515), *Animal Biodiversity and Conservation* 27.1, 515–529. Table 1 gives the national estimates; the Annex (pp. 526–529) supplies the WinBUGS specification, data, and initial values.
