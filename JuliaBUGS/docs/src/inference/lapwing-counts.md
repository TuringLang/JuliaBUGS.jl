# The lapwing count model is a different target

The [lapwing case study](lapwing.md) samples the Normal version of the Brooks, King & Morgan (2004) model. The Annex also gives a count version with Poisson recruits and binomial survivors. The two define different posteriors, so nothing measured on one is a statement about the other.

**We do not have a validated fit of the national count model.** This note records an observation about one sampler, not estimates.

## What changes

`lapwing_model(; counts=true)` in `examples/lapwing.jl` builds the count model.

- **The populations are integers,** so NUTS does not apply to them.
- **The first two years need integer priors, which the Annex does not give.** The example uses independent discrete uniforms on 0–4,000. That choice is ours and is part of the target.
- **There is no published national reference.** Table 1 of the paper is for the Normal model and Table 2 for a single site. The paper says only that the national count estimates were "very similar" to the Normal ones.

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

The count model remains unfitted here. A joint random-walk alternative (`lapwing_sampling.jl counts-rwmh`, four chains of 499,900 moves) ended with a largest R̂ of 1.54 and a smallest bulk ESS of 37.
