# The lapwing count model is a different target

The [lapwing case study](lapwing.md) samples the Normal version of the Brooks, King & Morgan (2004) model. The Annex also gives a count version with Poisson recruits and binomial survivors. The two define different posteriors, so nothing measured on one is a statement about the other.

**Two fits of the national count model agree:** a joint Metropolis reference and a Gibbs fit that advances its slow MH block several times per HMC update. Across four chains their worst R̂ values were 1.0018 and 1.0055, respectively. The regression coefficients and census variance were close to the national Normal estimates. The unobserved year-two adult count was not.

A six-block Gibbs fit kept all continuous parameters in HMC and recovered similar estimates. It also exposed a boundary where HMC could not move. Below we compare the block partitions, check their estimates, and reproduce the failing gradient.

## What changes

`lapwing_model(; counts=true)` in `examples/lapwing.jl` builds the count model.

- **The populations are integers,** so NUTS does not apply to them.
- **The first two years need integer priors, which the Annex does not give.** The example uses independent discrete uniforms on 0–4,000. That choice is ours and is part of the target.
- **There is no published national reference.** Table 1 of the paper is for the Normal model and Table 2 for a single site. The paper says only that the national count estimates were "very similar" to the Normal ones.

## Propose the counts together; score them as integers

A joint random walk that independently added −4 to +4 birds to each count mixed poorly. Four chains of 499,900 moves (`lapwing_sampling.jl counts-rwmh`) gave a largest R̂ of 1.54 and a smallest bulk ESS of 37. The problem with those small steps is easiest to see in year two: the data constrain the population total more closely than the split between adults and recruits. A move that adds adults while subtracting recruits can change the split without changing the total.

`examples/lapwing_counts.jl` uses the covariance from the Normal model's [joint random-walk proposal](lapwing.md#A-reference-that-does-not-use-gradients) to move correlated parameters together. It draws a single centered Gaussian increment, rounds **only the count increments** to integers, and leaves the regression and log-precision increments continuous. Rounding preserves the symmetry of the joint increment: the forward move and its reverse have the same probability. A proposal outside the model's support is rejected, not clipped.

Only the proposal uses Normal-model information. AdvancedMH runs the Metropolis transition; JuliaBUGS evaluates the original Poisson and binomial probabilities, both likelihoods, and the count-model priors. No populations are marginalized. From `JuliaBUGS/`:

```sh
julia -t4 --project=examples examples/lapwing_counts.jl results
```

The script writes one CSV of retained draws per chain and `summary.csv` with posterior means, SDs, R̂, bulk and tail ESS, and Monte Carlo standard errors for the means.

## How well did the chains explore?

We started four chains at 100, 550, 950 and 1,300 year-two adults, discarded 100,000 initial records per chain, then saved 8,000 draws per chain at intervals of 100 moves. The table compares the first half of each retained chain to the earlier run at the same number of moves, then shows the result of running longer. The diagnostics cover all 69 sampled counts, eight regression coefficients and the observation variance.

| Proposal | Moves per chain | Largest rank R̂ | Smallest bulk ESS |
|:--|--:|--:|--:|
| Independent increments | 499,900 | 1.537 | 37 |
| Correlated increments | 499,900 | 1.0042 | 1,085 |
| Correlated increments | 899,900 | 1.0018 | 2,203 |

The smallest tail ESS was 2,944 in the full run. The first two chains put the fifth percentile of `Na[2]` at 168 birds. The other two spent 5.36% and 6.00% of their saved draws at or below 168; they entered and left this region 329 and 355 times respectively between saved draws. These are count-model cutoffs, not cutoffs borrowed from the Normal fit.

We also checked the sampler against two conditional expectations that do not use the proposal. For each retained draw we enumerated `Na[3]` using the four factors listed below. Averaging those conditional means gave 1,205.86 birds, versus 1,205.82 from the draws (paired difference −0.04, Monte Carlo SE 0.11). For `sigy`, the Gamma conditional for the census precision gives an analytic mean for its reciprocal: 28,758 averaged over draws, versus 28,841 sampled (difference 83, SE 69). These checks test two parts of the target; neither is an independent national reference fit.

## What agrees with the paper?

| Parameter | National count fit: mean (SD) | Paper, national **Normal**, Table 1 Combined: mean (SD) |
|:--|--:|--:|
| `alpha1` | 0.543 (0.068) | 0.543 (0.069) |
| `beta1` | −0.196 (0.060) | −0.197 (0.060) |
| `alphaa` | 1.551 (0.071) | 1.550 (0.071) |
| `betaa` | −0.244 (0.039) | −0.243 (0.039) |
| `alphar` | −0.666 (0.095) | −0.668 (0.095) |
| `betar` | −0.0268 (0.0048) | −0.027 (0.005) |
| `alphal` | −3.910 (0.087) | −3.910 (0.087) |
| `betal` | −0.0344 (0.0038) | −0.034 (0.004) |
| `sigy` | 28,841 (8,666) | 28,599 (8,615) |

All nine count means were within 0.10 of a published Normal posterior SD. But the count fit put the mean of `Na[2]` at **822 birds** (SD 366), against **1,193** in our Normal reference. The first census is in year three. Year-two recruits cannot be negative in the count model, whereas they were negative in 36% of our Normal draws. Both the initial priors and the transition distributions differ, so the age-split difference cannot be attributed to the Poisson transition alone.

## What if HMC updates the continuous parameters?

We also ran `Gibbs` with two blocks. Static HMC updates the eight coefficients and log census precision given the counts (three leapfrog steps of size 0.55). Then AdvancedMH makes one correlated integer move for **all 69 counts together**, given the new coefficients and precision. No count is marginalized or enumerated. For each block, invert the corresponding block of the Normal approximation's **precision** to obtain a *conditional* covariance. This sets the HMC inverse mass and, scaled by 2.38²/69, the MH increment covariance. The posterior is still the national count model.

The example defaults to ForwardDiff for HMC, the backend used for all four-chain results below. To try reverse-mode Mooncake, load `Mooncake` and `ADTypes: AutoMooncake` in Julia and pass `adtype=AutoMooncake(; config=nothing)` to `fit_lapwing_counts` after including `examples/lapwing_counts.jl`. This changes only the HMC backend, not the count proposals. We have tested Mooncake on short runs, not to four-chain convergence.

```sh
julia -t4 --project=examples examples/lapwing_counts.jl hybrid-results hybrid
```

**The blocks accepted moves, but the four chains did not agree.** From the same dispersed starts as the joint fit, we discarded 2,000 initial records per chain and retained 4,000 draws spaced two sweeps apart (9,998 sweeps per chain). On the retained sweeps HMC accepted 89.9–90.8%, with no nonfinite-energy flags, and count MH accepted 24.4–27.9%. Nevertheless, `N1[33]` had R̂ **2.045** and bulk ESS **36**. The adult-survival intercept `alphaa` averaged **1.406** (R̂ 1.759); the joint count reference gives **1.551** (SD 0.071). These are different run lengths, not a comparison at equal computational cost.

The split cuts across a strong posterior dependence. In the reference draws, `alphaa` has correlation **0.979** with the log-odds of the realized adult survival fraction: total surviving adults divided by the total number of birds exposed to survival across the 34 transitions. Holding those counts fixed lets HMC explore the *conditional* for survival but not the joint change in counts and survival.

## Is the partition slow, or is its update slow?

Test those explanations separately. First, fit a Gaussian to the count-reference draws in sampling coordinates. On that Gaussian, we can calculate how the conditional mean in each block changes after updating the other block, assuming **independent draws from both full conditionals**. For the real/count split this gives about 135 sweeps per effective draw of `alphaa`. That is a prediction on a surrogate, not a mixing-time bound on the discrete posterior.

Then hold one block fixed and run the other kernel on the **actual count model**. At one retained state from each of four independent reference chains, we ran 2,000 HMC steps with counts fixed and 20,000 MH steps with coefficients and precision fixed. HMC needed 0.73–0.88 steps per effective draw of `alphaa` (negative autocorrelation can give a value below one). MH needed 196–245 steps per effective draw of the linear combination of counts that best predicts `alphaa` in the reference. The HMC trajectory length is not the first thing to tune here. The count update can accept a quarter of its proposals and still make little progress in the direction that matters for survival.

JuliaBUGS can assign different kernels to any number of disjoint blocks. The example also tries:

- `reblocked`: HMC on the ring-reporting intercept and slope and the log census precision; one MH move on all 69 counts **together with** the six demographic coefficients. Only count increments are rounded.
- `three-block`: the same HMC block, one MH move on the demographic coefficients and the year-4-and-later counts, then a separate MH move on the four counts in years 2 and 3. Each update sees the values accepted earlier in the same sweep.
- `windows`: HMC on all nine reals, then five MH updates, one for the counts in each time window (years 2–9, 10–17, 18–25, 26–33 and 34–36).

Reblocking made a large difference to the *predicted* coupling: the Normal curvature left only 2.1% of the marginal variance of `alphaa` when counts were fixed, versus 81.8% when the counts could move with it. But at 9,998 sweeps per chain the reblocked sampler's worst R̂ was **2.085**, no better than the original split. Reducing dependence *between* blocks does not make a 75-dimensional random walk *within* a block fast.

A smaller MH block also introduces a new place to check. At the same number of sweeps the three-block sampler's worst R̂ was **1.728 on `Na[4]`**, the adult count immediately across the new boundary. The early-count MH accepted 24.8–27.1% of retained proposals, but the four chains entered the reference low tail (`Na[2]` ≤ 168) **0, 7, 7 and 2 times** between saved draws. This run does not support posterior estimates. Matching sweeps does not match CPU time: this partition makes two MH proposals per sweep instead of one.

With **six blocks**, every chain entered the low tail (23–35 times), but their means of `alphaa` ranged from 1.421 to 1.597. The pooled mean of 1.524 looks close to the joint reference of 1.551; its R̂ of **1.833** says not to trust that agreement. On the Gaussian surrogate even independent draws in the five count windows would cost about 150 sweeps per effective `alphaa` draw, compared with 135 for one count block. Smaller count blocks can make a local proposal easier without making the survival coefficient easier to estimate.

Running the `[3, 75]` partition longer also helps separate initialization from precision. After 139,970 sweeps per chain, `alphaa` averaged 1.552 and all 78 means were within 0.051 reference posterior SD. Yet the worst R̂ was still **1.027** and the minimum bulk ESS **261**, both on `N1[23]`. Agreement of pooled means with a reference does not replace a between-chain check.

## Spend more of each sweep on the slow block

Keep the `[3, 75]` partition, but take **64 MH steps with the same three conditioning values** before starting another HMC trajectory. Each MH proposal uses the latest accepted state. The number 64 is a tested setting, not an optimum. The sampler map is `OrderedDict(h => (hmc, adtype), m => (mh, 64))`; both transitions come from their usual packages.

```sh
julia -t4 --project=examples examples/lapwing_counts.jl results-64 reblocked 64
```

Four chains of 9,998 sweeps each made 639,872 MH proposals per chain. We discarded 2,000 initial records and retained every second sweep (16,000 draws total). The worst R̂ was **1.0055**; minimum bulk and tail ESS were **1,490 and 2,014**. All 78 means differed from the joint count reference by at most **1.63 combined Monte Carlo standard errors**, using the square root of the sum of the squared SEs for the two independent fits. The four chains spent **5.15–5.43%** of saved draws at or below the reference threshold of 168 adults and entered it **166–172 times per chain**. In the CSV, an MH acceptance flag describes the *last* substep of the retained sweep, not all 64 substeps.

The count model gave `alphaa` = 1.552 and `sigy` = 28,761. Table 1 gives 1.550 and 28,599 for the **Normal** national model; the direct numerical comparison for the count target is the independent joint MH fit above. The two conditional checks also passed: sampled `Na[3]` minus its enumerated conditional mean was −0.14 birds (SE 0.15); for `sigy` the difference was 54 (SE 60). Repeating transitions buys additional MH work, not a 64-fold speedup. Compare ESS per unit time, not only per sweep, when choosing a block schedule.

As a control, `three-block 64` repeats **both** MH blocks 64 times. All four chains now revisited the low-count tail, and `alphaa` averaged 1.550. But even with twice the number of MH proposals per sweep, `Na[4]` had R̂ **1.0135** and bulk ESS **211**. The more precise fit here kept the early and late populations in the same update. That is a result for these proposals and this model, not a rule that fewer blocks are better.

## Keep all nine reals in HMC; change the five count proposals

Can we keep the HMC block intact? In `conditional-windows`, `Gibbs` runs the same HMC trajectory on the nine reals, followed by one AdvancedMH step in each of the five count windows (16, 16, 16, 16 and 5 integers). The change from `windows` is **where MH proposes to go**. Instead of adding noise to the current counts, it proposes a new population history for the window given the *latest* values outside it.

The custom proposal in `examples/lapwing_window_proposal.jl` starts at the Normal surrogate's conditional mean. It evaluates the gradient and curvature of the Normal model there and takes one Newton step. If the derivatives are finite and the negative Hessian is positive definite, its inverse sets the covariance; otherwise the proposal keeps the original Gaussian approximation. Neither calculation uses the current counts *inside* the window.

Counts must still be integers. Draw and round one coordinate at a time, using the **rounded** earlier coordinates to set the next coordinate's Normal mean. This gives a computable probability for the integer vector: multiply the successive Normal probabilities of landing within half a bird of each integer. AdvancedMH uses the forward and reverse proposal probabilities along with the **Poisson/binomial** target. This is an MH proposal, not an independent draw from the true full conditional. No count is marginalized. From `JuliaBUGS/`:

```sh
julia -t4 --project=examples examples/lapwing_counts.jl window-results conditional-windows
```

| Five count updates per HMC trajectory | Sweeps per chain | Worst R̂ | Minimum bulk / tail ESS |
|:--|--:|--:|--:|
| Rounded random walks | 9,998 | 1.833 | 36 / 56 |
| Conditional proposals, prefix of the long run | 9,998 | 1.055 | 107 / 106 |
| Conditional proposals, full run | 39,998 | 1.008 | 629 / 1,326 |

These are four chains with the same dispersed starts, 2,000 initial records discarded, and every second sweep retained. At equal sweeps the new proposal improved mixing, but still gave insufficient precision. The longer run took 87 minutes on four threads. Its `alphaa` mean was 1.5532 versus 1.5514 in the joint count reference; all 78 means agreed to within 1.79 combined Monte Carlo SE. Each chain entered the reference low-adult tail 264–301 times. The table compares sweeps, not CPU budgets: evaluating five Hessians per sweep has a cost.

The two conditional-expectation checks did not detect a discrepancy: `Na[3]` averaged 0.031 birds below its enumerated conditional mean (paired SE 0.067), and `sigy` averaged 14 below its analytic conditional mean (paired SE 28).

**Broad agreement hid a boundary failure.** All 148 retained HMC numerical errors occurred in one chain, in one run of consecutive saved draws with `Na[2] = N1[3] = 0`. HMC rejected those steps. Only this chain visited zero in 76,000 saved draws; the joint reference had seven zero draws in 32,000. Neither count estimates the mass at exactly zero precisely.

With no adults, the year-three recruitment rate is zero for *every* value of the demographic coefficients. A zero recruit count therefore contributes log probability zero and should supply no gradient with respect to those coefficients. At one of these states the nine-real conditional had a finite log density (−1150.63). Finite differences gave nine finite derivatives; ForwardDiff gave nine `NaN`s. Changing **only** `Na[2]` from zero to one restored agreement between ForwardDiff and finite differences. The underlying scalar failure on the tested package versions does not need HMC or JuliaBUGS to reproduce:

```julia
using Distributions, ForwardDiff
ForwardDiff.derivative(λ -> logpdf(Poisson(λ), 0), 0.0)  # NaN; right derivative is −1
```

**The same state does not break the recommended `reblocked 64` configuration.** Its HMC block differentiates only the two reporting coefficients and log census precision; none controls the Poisson recruitment rate. At the saved zero-adult state, default ForwardDiff produced three finite derivatives that agreed with finite differences. The long `reblocked 64` run included five retained draws with zero adults and no retained HMC numerical errors across any chain.

**Mooncake differentiated all nine continuous parameters at zero adults.** With `AutoMooncake(; config=nothing)` on the graph evaluator, the log density was unchanged and all nine derivatives agreed with finite differences (largest absolute error divided by one plus the absolute finite-difference value: 8.1 × 10⁻⁷). With the counts held at the failing state, the same HMC trajectory length, metric, step size and seed gave 232 distinct `alphaa` values in 256 records, with no numerical errors (Mooncake 0.5.74, Julia 1.12.7). No ForwardDiff preference was needed. The window proposals still use ForwardDiff for the gradient and Hessian of their *Normal approximation*, not for HMC on the count target.

We also checked that HMC saw the latest counts as the windows moved. Over 512 alternating sweeps from a separate start, its stored log density matched a fresh evaluation conditional on that sweep's counts every time; the largest scaled gradient difference from finite differences was 7.2 × 10⁻⁵. HMC accepted 459 times with no numerical errors, and all five count windows moved. This checks the block updates, not posterior convergence.

For comparison, the ForwardDiff replay required the following `LocalPreferences.toml` setting in an isolated project and a Julia restart:

```toml
[ForwardDiff]
nansafe_mode = true
```

With ForwardDiff 1.5.0 and Distributions 0.25.136, the scalar derivative became −1 and the fixed-count replay also gave 232 distinct `alphaa` values with no numerical errors. These replays test the HMC conditional; they do not estimate how often an alternating chain visits zero. The long six-block run in the table used ForwardDiff with its default settings.

**Time a sweep separately from compilation.** On the graph evaluator, `Gibbs` reuses the reverse-mode Mooncake preparation for each HMC block in each chain. It supplies the latest counts and recomputes the starting gradient: the previous sweep's gradient belongs to a different conditional if any counts moved. Preparing Mooncake twice per sweep took 205 ms per complete sweep; reusing its preparation took 142 ms. These are medians of 64 warm, single-threaded six-block sweeps with the same seed and proposals. Allocations fell from 165 to 150 MB per sweep. Both runs used Mooncake and excluded compilation, output and finite-difference checks.

In a separate profile of 96 warm sweeps, 41% of stack samples were in AdvancedHMC and 51% in the five count-window proposals. Optimizing Mooncake alone would not remove that proposal cost.

For a short pilot, call `fit_lapwing_counts("pilot"; method="conditional-windows", burn=32, keep=64, thin=1)` after including `examples/lapwing_counts.jl`. Each chain logs its start and first retained draw; on longer runs it also reports every 1,000 retained draws. Progress messages are not checkpoints: the example writes each chain's CSV only after the chain finishes.

For estimates from this example, we prefer the repeated mixed MH block above. For JuliaBUGS development, the six-block run exposes two separate needs: a way to give proposals the conditioning values in both sampling and Hastings-ratio calculations (the example caches the fitted mean and covariance factor per chain and window), and a diagnostic that identifies a finite factor whose derivative failed at a valid state. Raising HMC acceptance or excluding zero adults would not repair that derivative; excluding zero would change the model.

## What one enumerated update evaluates

The example uses JuliaBUGS's `Gibbs` with `EnumeratedSampler()` for count variables with a finite support, and random-walk Metropolis for the Poisson recruits, the eight regression coefficients and the observation precision.

`EnumeratedSampler()` draws a variable from its exact conditional distribution by scoring every value it can take. At the initial values the previous year has 1,000 adults and 400 first-year birds, so `Na[3]` has **1,401 candidate values**.

Holding everything else fixed, a change in `Na[3]` changes **four probability factors**:

| Factor | Why it depends on `Na[3]` |
|:--|:--|
| `Na[3]` given `N1[2] + Na[2]` | its own distribution |
| `y[3]` given `Na[3]` | its census observation |
| `Na[4]` given `N1[3] + Na[3]` | next year's survivors |
| `N1[4]` given `mean1[4]` | next year's recruits, through the deterministic node `mean1[4]` |

In the version we tested, the enumerator evaluated **381 graph nodes** for each candidate, including all 35 ring-recovery rows, which do not involve `Na[3]`. At two test states, normalizing only the four factors gave the same conditional probabilities as normalizing the full log density over all 1,401 values, to a total variation distance below 6 × 10⁻¹².

The two counts are not a speedup. Four is a number of probability factors and 381 a number of evaluated nodes, deterministic ones included; nodes differ widely in cost, and we did not time a restricted enumerator. Five sweeps of the whole model took about two minutes on our machine:

```sh
julia --project=examples examples/lapwing_sampling.jl counts
```

That shows the model runs. It says nothing about convergence.

## What this suggests

When a variable is enumerated, the factors that can change are its own and those of the stochastic nodes it reaches, directly or through deterministic nodes. Restricting the enumerator to that set would be a general change to `EnumeratedSampler()`, not a sampler written for lapwings. The set is not always small: a variable that feeds a widely used deterministic node can reach many factors, so the saving depends on the model.
