# Debugging inference for British lapwings

The No-U-Turn Sampler (NUTS) reported 70 divergent transitions in 1,600 draws, yet its estimates of low adult abundance agreed closely with an independent reference. Taking the logarithm of adult abundance and sampling the population total prevented negative adult counts, but one chain never left the low tail. Standardizing recruitment then removed the observed divergences. Those chains entered the low tail only 15 times, against 57 in the original variables.

This page follows one variable, `Na[2]`, the number of adult lapwings in the model's second year, and asks two questions of each fit:

1. **Where did a divergent path fail?** A divergence is recorded on the draw a transition returns. The failure happened at a position the sampler tried.
2. **Did each chain enter the region in question, and leave it?** A warning count cannot answer this. A count of visits can.

The three fits, compared on the first 400 retained draws from each of four chains. R̂ compares variation within and between chains; bulk effective sample size (ESS) estimates how many independent draws would carry similar information about the body of the distribution.

| Variables sampled (script name) | Divergences | Largest R̂ | Smallest bulk ESS | ESS per 1,000 gradients | Entries below 401.71 adults | Longest stay |
|:--|--:|--:|--:|--:|--:|--:|
| `Na[2]`, `N1[2]`, `N1[3]` (`original`) | 70 | 1.008 | 477 | 9.78 | 57 | 6 |
| Log adults, total, `N1[3]` (`logsum`) | 381 | 1.573 | 7 | 0.17 | 12 | 400 |
| Log adults, total, standardized recruitment (`innovation`) | 0 | 1.078 | 37 | 0.69 | 15 | 79 |

The cutoff 401.71 is a held-out fifth percentile of `Na[2]`, defined [below](#A-reference-that-does-not-use-gradients). The rows used 48,746, 41,621 and 54,016 gradient evaluations. No prior or likelihood changes between them, and the sampler is stock AdvancedHMC throughout. The better-checked result for this model remains the long random-walk reference; this page is about what the NUTS warnings meant, not a recommendation of a NUTS fit.

The [national Poisson/binomial fit](lapwing-counts.md) uses a correlated integer proposal rather than NUTS. It gives similar regression estimates but a different year-two adult population. A separate note [checks the ring recoveries](lapwing-recoveries.md) in the Normal fit.

## The model: two observations of one population

Brooks, King & Morgan (2004) combined a census with records of ringed birds to ask whether the British lapwing decline came from adult survival or from recruitment. Their model follows the female population: first-year birds `N1[t]` and adults `Na[t]`.

- **34 annual census indices.** `y[t] ~ dnorm(Na[t], tauy)`. In BUGS, `dnorm` takes a **precision**; the paper reports `sigy = 1 / tauy`, the observation **variance**.
- **35 cohorts of ringed birds.** Row `i` of `m` counts the birds ringed in year `i` that were reported dead in each later interval, with a last column for birds never reported. A multinomial likelihood shares the survival probabilities with the census model.

`examples/lapwing.jl` registers ordinary Julia functions with `JuliaBUGS.@bugs_primitive` so that one `@bugs` program covers both of the Annex's transition models. With `counts = 0` they return Normal distributions in Julia's `(mean, standard deviation)` convention; recruitment is `Normal(mu, sqrt(mu))`.

```julia
for t in 3:T
    mean1[t] = Na[t - 1] * rho[t - 1] * phi1[t - 1]
    N1[t] ~ lapwing_recruits(counts, mean1[t])
    Na[t] ~ lapwing_survivors(counts, N1[t - 1] + Na[t - 1], phia[t - 1])
    y[t] ~ dnorm(Na[t], tauy)
end
```

Two properties of the Normal version matter below.

1. **It has edges.** `Normal(mu, sqrt(mu))` does not exist for negative `mu`. Recruitment is undefined when the previous year's adults are negative, and survival when the previous year's total is. For year two those quantities are `Na[2]` and `Na[2] + N1[2]`.
2. **Year two is not observed.** The first two years have Normal priors with mean 1,000 (adults) or 200 (first-years) and standard deviation 1,000; the census enters at `t = 3`. In the reference fit the year-two total is well determined (posterior SD 152) and its split is not (SD of `Na[2]` 487, correlation with `N1[2]` −0.978). `N1[2]` is negative with posterior probability 36%. That belongs to the published model, and we keep it.

## A reference that does not use gradients

The reference is random-walk Metropolis from AdvancedMH, with one joint proposal shaped by the curvature at the posterior mode: four chains of 419,900 moves.

| National Normal estimate | Paper, Table 1 Combined: mean (SD) | Random-walk reference: mean (SD) |
|:--|--:|--:|
| Frost coefficient for first-year survival, `beta1` | −0.197 (0.060) | −0.196 (0.060) |
| Census observation variance, `sigy` | 28,599 (8,615) | 28,493 (8,543) |

All nine published means were within 0.13 of a published standard deviation. Over 78 parameters the largest split R̂ was 1.005 and the smallest bulk effective sample size (ESS) was 949.

For rare values of `Na[2]` we took the first and fifth percentiles from reference chains 1 and 2 (141.92 and 401.71 adults) and evaluated them on chains 3 and 4, which spent **0.90%** and **4.89%** of their draws below them. These held-out shares are the comparison for NUTS. They are estimates with their own Monte Carlo error, not exact values.

## Where the divergent paths failed

All NUTS fits use four chains (seeds 9311–9314) started at `Na[2] = 1000`, 200 warmup iterations adapting only the step size (target acceptance 0.95), a maximum tree depth of 6, and a fixed dense metric from the same mode curvature as the reference proposal. We fixed the metric because NUTS with dense metric adaptation (`lapwing_sampling.jl normal-nuts`) reached the depth limit on all 2,400 retained draws, with R̂ 1.98.

In the model's own variables the chains had 15, 13, 23 and 19 divergent transitions. The quantities we checked agreed with the reference:

| Checked quantity | Original variables | Reference |
|:--|--:|--:|
| Largest R̂, smallest bulk ESS (78 parameters) | 1.008, 477 | 1.005, 949 |
| Largest gap from a Table 1 mean, in published SDs | 0.13 | 0.13 |
| Mean of `Na[2]` | 1,183 | 1,193 |
| Share of draws below the 1% cutoff | 0.94% | 0.90% |
| Share of draws below the 5% cutoff | 4.94% | 4.89% |

A NUTS transition simulates a path of leapfrog steps, up to 63 at depth 6, and returns one position chosen from it. The transition is marked divergent when a position on the path had a nonfinite log density or too large an energy error. JuliaBUGS returns −∞ where a node's distribution is undefined, so the same flag can mean an unstable integrator or a path that left the model.

`examples/lapwing_geometry.jl` records every position NUTS evaluated without altering the transition. For the 70 divergent transitions:

| What the path tried | Transitions |
|:--|--:|
| `Na[2] ≤ 0` at some position | 56 |
| An undefined density with `Na[2]` positive: year-three adults and the year-two total were negative | 4 |
| Only finite densities | 10 |

So 56 of the 70 reached the adult edge. The other 14 are not explained by it. One observation covers all 70: each tried `Na[2]` below 60 at some position, which only 26 of the 1,530 other transitions did.

The returned draws tell a different story from the attempted ones. Every returned `Na[2]` was positive. Of the 56 transitions that tried a nonpositive value, 37 started above the 5% cutoff and 41 returned above it.

![Returned draws for the original variables and for log adults and total, with divergent transitions in orange. In the original variables the 70 divergent returns are scattered through the body of the distribution. With log adults and total, 380 of 381 sit in a narrow column near 100 adults.](lapwing-divergent-returns.png)

In the left panel the orange points, which mark where divergent transitions **ended**, are spread through the cloud. Divergent draws that do not concentrate are themselves informative: the failing position can be far from the returned one. This fits the shape of the posterior, a long ridge of nearly constant `Na[2] + N1[2]` that meets `Na[2] = 0` about 2.5 posterior standard deviations from the mean.

Paths cut short at an edge can bias a sampler, and nothing here shows that they did not. The supported statement is narrower: the checked quantities agreed with the reference.

## Two changes of variables

Both keep the JuliaBUGS log density unchanged, add the log change of volume once, and carry the metric into the new coordinates at `Na[2] = 1000`. The example checks each inverse map, log density and gradient against the original model.

### Log adults and total

Sample `u = log(Na[2])` and `S = Na[2] + N1[2]` in place of `Na[2]` and `N1[2]`. Now `Na[2]` cannot reach zero, and no transition evaluated an undefined density. The divergences moved rather than left.

| Chain | 1 | 2 | 3 | 4 |
|:--|--:|--:|--:|--:|
| Divergent transitions of 400 | 0 | 1 | 380 | 0 |
| Mean of `Na[2]` | 1,284 | 1,199 | 100 | 1,187 |
| Mean acceptance statistic (target 0.95) | 0.97 | 0.96 | 0.10 | 0.94 |
| Median leapfrog steps per transition | 31 | 31 | 6 | 31 |
| E-FMI | 1.00 | 0.87 | 1.02 | 1.02 |

Chain 3 moved, but only within the tail: its `Na[2]` stayed between 88 and 110 for all 400 draws.

![Year-two adult abundance by draw for log adults and total. Chain 3 stays below the dashed reference first percentile for all 400 draws; chains 1, 2 and 4 stay above it.](lapwing-traces.png)

- **R̂ and ESS flagged it:** 1.573 and 7.
- **The energy diagnostic did not.** E-FMI compares changes in Hamiltonian energy between draws with the variance of that energy within the chain. Chain 3's value was 1.02, well above the tool's warning threshold of 0.2, despite its low acceptance statistic.
- **A pooled tail estimate was misleading.** In Michael Betancourt's [`mcmc_diagnostics`](https://github.com/betanalpha/mcmc_diagnostics) tools, the indicator `Na[2] < 141.92` is constant in every chain (0, 0, 1, 0). The tools say so, and the numeric summary is 0.25 with standard error 0 and undefined ESS. The reference share is 0.009.
- **A pooled mean hid the problem.** The four chain means of `Na[2]` average 942. Weighting by within-chain ESS gave 1,197, almost exactly the reference mean of 1,193, because the trapped chain received little weight. Agreement after weighting does not mean that chain explored the posterior.

A possible reason, to be tested below: recruits follow `N1[3] ~ Normal(mu, sqrt(mu))` with `mu = c * Na[2]`. As an illustration take `c = 0.3`. At 1,000 adults the mean is 300 with SD 17.3; at 100 adults it is 30 with SD 5.5. In the original variables the mean is a straight line in `Na[2]`. In `u` it is a curve, rising by 300 per unit of `u` at 1,000 adults and by 30 at 100. A fixed metric built at 1,000 adults matches the first slope and not the second.

### Standardized recruitment

This second change was devised after the first one failed. Keep `u` and `S`, and sample recruitment in units of its own standard deviation:

```julia
z = (N1[3] - mu) / sqrt(mu)        # sampled
N1[3] = mu + sqrt(mu) * z          # rebuilt before the model is evaluated
```

The log change of volume is `u + log(mu) / 2`. These runs had no divergences and evaluated no undefined density, in 400 draws per chain or in 800. That is an observation about these runs. The model's other edges, such as positive totals in later years, are still there.

## Replay at matched starts

Divergence counts from separate fits partly reflect where each chain happened to go: chain 3 above supplied 380 of 381. `examples/lapwing_replay.jl` instead starts every arm from the same positions. It takes 48 draws from reference chains 3 and 4 in each of four ranges of `Na[2]` and integrates for 1.44 time units at a fixed step size. A path fails on a nonfinite state or an energy increase above 1,000.

The momenta are coupled, not identical. One random draw per start is mapped into each chart by that chart's Jacobian at the anchor where the metric was built, `Na[2] = 1000`. Away from the anchor the nonlinear charts therefore begin with related but different physical velocities. A row compares the same starts under coupled randomness, not the same physical moves.

Each cell gives failures of 48 at step size 0.18 → at step size 0.09.

| Starts, by reference `Na[2]` | Original | Log adults + total | + standardized recruits |
|:--|:-:|:-:|:-:|
| Lowest 1% | 21 → 19 | 48 → 26 | 0 → 0 |
| 1% to 5% | 9 → 8 | 16 → 0 | 0 → 0 |
| 5% to 20% | 3 → 3 | 0 → 0 | 0 → 0 |
| Upper 80% | 0 → 0 | 0 → 0 | 0 → 0 |

The original fit adapted to step sizes of 0.176–0.214. The step size 0.09 is below every chain's adapted value in every arm; the smallest was 0.10.

- **The recruitment coordinate matters at low abundance.** The last two columns differ only in that coordinate. From the lowest 1% at the smaller step, 26 paths failed against none.
- **The two failing arms fail differently.** Every log adults + total failure had finite densities and a large energy error. In the first row at 0.18, recruitment was a median 5.3 SDs from its mean one step before failing. Every original failure in that cell met an undefined density with `Na[2] ≤ 0`, with recruitment a median 0.57 SDs from its mean one step before.
- **The smaller step helped one arm more than the other** at these two values. Two step sizes do not show what a smaller one would do.
- **No failure started above the 20th percentile.**

The starts oversample low abundance on purpose. These are stress-test fractions, not rates at which a fit would diverge.

## Visits by chain

For the event `Na[2] < 401.71`, whose held-out reference share is 4.89%, each cell gives share of draws · entries from outside · longest stay in consecutive draws, over the first 400 retained draws.

| Chain | Original | Log adults + total | + standardized recruits |
|:--|:--|:--|:--|
| 1 | 4.50% · 16 · 2 | 0.50% · 2 · 1 | 1.50% · 4 · 3 |
| 2 | 4.00% · 12 · 3 | 3.00% · 5 · 4 | 25.00% · 3 · 79 |
| 3 | 5.25% · 14 · 4 | 100% · 0 · 400 | 2.75% · 5 · 6 |
| 4 | 6.00% · 15 · 6 | 5.25% · 5 · 10 | 2.00% · 3 · 6 |

The original chains entered 57 times and never stayed more than six draws. The standardized chains entered 15 times, and chain 2 stayed for 79 consecutive draws.

Extending the standardized arm to 800 draws per chain gave shares of 1.88%, 13.63%, 5.63% and 8.00% from 33 entries. Their average, 7.28%, is about one between-chain standard error (2.5 points) from 4.89%. That is too few visits to tell either way, at more than twice the gradient evaluations of the original fit. We have not established why this arm moves slowly at low abundance.

The standardized arm also reached the depth limit 62 times, all in chain 4, whose adapted step size was 0.112 against 0.136–0.140 for the others. We reran the retained draws with the limit at 9 and the warmup untouched. Chains 1–3 reproduced every draw. Chain 4 changed from draw 65, reached depth 7 at most, and used 1,984 more gradient evaluations; the fit moved from R̂ 1.033 and ESS 123 to R̂ 1.029 and ESS 145. In that rerun chain 4's share was 2.38% rather than 8.00% and its longest stay 8 draws rather than 36. This is one paired rerun. It shows that the limit changed this chain's path, not why.

What the study supports:

- **The long random-walk fit remains the reference** for the national Normal model.
- **Original variables:** the checked estimates agreed with it. Of 70 divergences, 56 reached the adult edge and 14 are unexplained, so we do not offer this fit as a primary result.
- **Log adults + total:** one chain never left the low tail. Not usable as run.
- **Standardized recruitment:** no divergences, and too few tail visits at this budget to check the tail.

## Check a named event yourself

`examples/lapwing_event.jl` computes the visit table from the files the geometry script writes. It needs no packages.

```sh
julia examples/lapwing_event.jl results original 401.71
```

```text
original: Na[2] < 401.71, first 400 retained draws per chain
chain   share   entries longest div     div_returned_inside     tried_nonpositive
1       0.045   16      2       15      4       11
2       0.04    12      3       13      4       11
3       0.0525  14      4       23      6       22
4       0.06    15      6       19      9       12
```

`div_returned_inside` counts divergent transitions whose returned draw is inside the event. `tried_nonpositive` counts transitions that evaluated `Na[2] ≤ 0` at any position, from the `min_trial_a2` column. Use `logsum` or `innovation` for the other arms, and add `800` as a fourth argument for the longer standardized run. For a chain that is always or never inside the event, the script reports that the Monte Carlo standard error is not estimable from a constant trace.

The function underneath takes any vector of true and false values, so it also works on ordinary `sample` output. In a session started with `julia --project=examples` from `JuliaBUGS/`:

```julia
include("examples/lapwing_sampling.jl")
include("examples/lapwing_event.jl")

model = lapwing_model(; initial=lapwing_start(1))
draws = sample(
    Xoshiro(1), model, NUTS(0.95; max_depth=6), 200;
    adtype=AutoForwardDiff(), initial_params=JuliaBUGS.getparams(model),
    n_adapts=200, discard_initial=200, progress=false,
)

low = [d.params[@varname(Na[2])] < 401.71 for d in draws]
divergent = [d.stats.numerical_error for d in draws]

event_runs(low)                                       # (share, entries, longest)
count(divergent .& low), count(divergent .& .!low)    # where divergent moves returned
```

This single chain with default adaptation shows the interface only. It takes about two minutes and reached the depth limit on every draw when we ran it. `d.stats` also has `tree_depth`, `step_size`, `n_steps`, `acceptance_rate` and `hamiltonian_energy`. It does not have the positions a transition tried; for those, compare `start_a2`, `end_a2` and `min_trial_a2` in `results/events-original-1.csv`.

## Reproduce the comparison

From the `JuliaBUGS/` directory. The second command checks that the model runs, in under a minute; an initial log density near −4.8 × 10¹³ and a warning about transformed data are expected.

```sh
julia --project=examples -e 'using Pkg; Pkg.instantiate()'
julia --project=examples examples/lapwing.jl
julia -t4 --project=examples examples/lapwing_sampling.jl normal-rwmh    # 4 min
julia -t4 --project=examples examples/lapwing_geometry.jl results         # 10 min
julia -t4 --project=examples examples/lapwing_geometry.jl results innovation   # 9 min
julia -t2 --project=examples examples/lapwing_replay.jl results           # 4 min
```

Times are from Julia 1.11.9 on four cores, where the event, posterior and replay CSVs matched the study's files byte for byte. Long paths can differ across CPUs and library versions.

| Numbers | File in `results/` | Columns |
|:--|:--|:--|
| R̂, ESS, means | `posterior-<arm>.csv` | `rhat`, `bulk_ess`, `mean` |
| Divergences, depth, step size, cost | `events-<arm>-<chain>.csv` | `div`, `depth`, `step_size`, `gradients` |
| Attempted and returned adults | `events-<arm>-<chain>.csv` | `min_trial_a2`, `start_a2`, `end_a2` |
| Shares, entries, stays | `draws-<arm>-<chain>.csv` | `Na[2]` |
| Reference cutoffs and shares | `reference-tails.csv` | `adult2`; chains 1–2 set cutoffs, 3–4 give shares |
| Replay table | `replay.csv` | `chart`, `eps`, `stratum`, `invalid`, `finite_large_error`, `prev_z` |

The baseline E-FMI, acceptance statistics and indicator summary came from instrumented runs that reproduced the same draws. The depth-limit comparison required a separate run with the post-warmup cap changed from 6 to 9; the commands above reproduce the cap-6 runs only.

**Source:** S. P. Brooks, R. King & B. J. T. Morgan (2004), [A Bayesian approach to combining animal abundance and demographic data](https://doi.org/10.32800/abc.2004.27.0515), *Animal Biodiversity and Conservation* 27.1, 515–529. Table 1 gives the national estimates; the Annex (pp. 526–529) gives the WinBUGS code, data and initial values.
