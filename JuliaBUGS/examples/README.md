# JuliaBUGS Examples

We have adapted some examples to show how to use JuliaBUGS in this repository.

Run an example with its project environment, for example:

```sh
julia --project=examples examples/gp.jl
```

The GP, BNN, and SIR examples use Mooncake-backed gradient sampling. The SIR example also loads
SciMLSensitivity because reverse-mode AD through an ODE solve requires SciML's
sensitivity rules.

`lapwing.jl` fits the Annex's Normal state-space model to the 34 population indices
and all 35 ring-recovery cohorts. From the `JuliaBUGS/` directory, run
`julia --project=. examples/lapwing.jl`. It uses the printed starting values and
runs 200 random-walk Metropolis draws as an execution check, not a reproduction of
the paper's million-iteration posterior estimates.

To compare the national Normal model with Table 1, or exercise JuliaBUGS's
built-in Gibbs sampler, run from `JuliaBUGS/`:

```sh
julia --project=examples -e 'using Pkg; Pkg.instantiate()'
julia --threads=4 --project=examples examples/lapwing_sampling.jl normal-rwmh
julia --project=examples examples/lapwing_sampling.jl counts
julia --threads=4 --project=examples examples/lapwing_sampling.jl normal-gibbs
```

`normal-rwmh` gave the best agreement with Table 1 **Combined**. It uses stock
AdvancedMH with one multivariate Normal random-walk proposal. The inverse Hessian
of the negative log density at a fitted mode sets the proposal covariance; it
does not replace the BUGS likelihood. Four chains ran 419,900 moves each (20,000
initial records discarded; 4,000 retained at intervals of 100). The largest R̂
over all 78 parameters was 1.005 and the lowest bulk ESS was 949. All nine
reported means were within 0.13 of a published posterior SD. For `sigy`, the
estimate was 28,493 (SD 8,543) versus the paper's 28,599 (SD 8,615).

`counts` runs five full sweeps, not a posterior fit. The Annex specifies Poisson
recruitment and binomial survival but not the integer initial-population priors;
this version uses independent discrete uniforms on 0–4,000 for the first two
years. `Gibbs` enumerates the 36 finite-support parameters. The 33 Poisson
recruits use integer random walks; the eight regression coefficients and log
observation precision use Normal random walks. The warmed sweeps took 32–35 s
and allocated about 23.5 GB per sweep on the test machine (cumulative, not peak).
For example, at initialization `Na[3]` has 1,401 candidates. Only its own
distribution and those of `y[3]`, `Na[4]` and `N1[4]` depend on the candidate.
The exact sampler's recursion instead visits a suffix of 381 nodes, including
all 35 ring-recovery rows, for each candidate. Normalizing just those four
factors gave the same conditional as normalizing the full JuliaBUGS log density
over all 1,401 values (total variation distance below 6e-12 at two test states).

`normal-gibbs` retains the Annex priors and groups each population trajectory into
blocks of up to eight years. It runs four chains from dispersed starts, discards
500 initial records and keeps 200 draws per chain at intervals of ten sweeps.
It prints posterior means and SDs beside Table 1 **Combined**, plus rank-normalized
split R̂ and bulk ESS. This configuration did **not** reproduce the posterior:
the productivity slope had R̂ 2.44 and bulk ESS 5, despite a pooled mean near
the published value. `sigy` is observation variance. Table 2 uses site 51 and
is not a reference for the national count model.

`counts-rwmh` tries joint random-walk Metropolis with integer increments on
counts, outside Gibbs. Four chains of 499,900 moves each completed, but the
worst R̂ across 78 parameters was 1.54 and the lowest bulk ESS was 37.
Even though the observation variance averaged 28,126 (near the Normal model's
28,599), these are not converged estimates of the count-model posterior.

For the **national Poisson/binomial fit**, run:

```sh
julia -t4 --project=examples examples/lapwing_counts.jl results
```

This uses AdvancedMH with correlated increments rounded only for counts. Only
the proposal uses Normal-model curvature. The original count target gave a
worst R̂ of 1.0018 and minimum bulk/tail ESS of 2,203/2,944 in four chains of
899,900 moves. The output directory contains the retained draws and diagnostics.

To fit the same target with HMC and MH inside `Gibbs`, run:

```sh
julia -t4 --project=examples examples/lapwing_counts.jl hybrid-results reblocked 64
```

HMC uses ForwardDiff to update reporting and census precision; 64 MH steps update the six demographic
coefficients and all 69 counts together. Four chains gave worst R̂ 1.0055, minimum
bulk ESS 1,490. The [count case study](../docs/src/inference/lapwing-counts.md)
compares this with `hybrid` (all nine reals in HMC), `windows` (five count blocks)
and `three-block` (a separate MH block for years 2–3). Use a new output directory
for each run.

`conditional-windows` keeps the same six blocks as `windows` but uses a custom
conditional integer proposal for each window. With ForwardDiff, four chains gave
worst R̂ 1.008 and minimum bulk ESS 629, but one chain had 148 retained HMC
numerical errors at zero adults. Mooncake passed a replay of that HMC conditional;
the case study distinguishes this check from the long-run mixing diagnostics.

`normal-nuts` fits the Annex Normal model with AdvancedHMC, ForwardDiff, and
dense metric adaptation. Each of four chains adapts for 700 iterations and
retains 600 draws. All 2,400 retained draws hit the configured maximum tree
depth of six. There were no divergences, but the largest R̂ was 1.98.

To study the Normal model's geometry, run the following from `JuliaBUGS/`.
Pass an output directory for the posterior draws and transition CSVs:

```sh
julia -t4 --project=examples examples/lapwing_geometry.jl results
julia -t4 --project=examples examples/lapwing_geometry.jl results innovation
julia -t2 --project=examples examples/lapwing_replay.jl results
```

These use stock multinomial NUTS, a fixed dense inverse mass based on mode
curvature, and step-size adaptation. In four chains of 400 retained draws,
the original coordinates had 70 divergences. Logging `Na[2]` and sampling
the year-two population sum instead of `N1[2]` removed adult support exits
but produced 381 finite-energy divergences. The recruitment SD still shrinks
with `sqrt(Na[2])`. Standardizing `N1[3]` by its conditional mean and SD
gave zero divergences in four chains of 800, but worst R̂ was 1.033 and
minimum bulk ESS was 123. The nine Table 1 means were within 0.16 published
SDs; do not infer good tail mixing from those means or from zero divergences.

`lapwing_event.jl` reads those CSVs and prints, for each chain, the share of
draws with `Na[2]` below a cutoff, the number of entries from above and the
longest stay. It also counts the divergent transitions that returned inside
the event and the transitions that evaluated a nonpositive `Na[2]` at any
position (`min_trial_a2`). It needs no packages:

```sh
julia examples/lapwing_event.jl results original 401.71
```

`lapwing_replay.jl` compares fixed-time leapfrog paths from the same RWMH
positions and coupled momenta at two step sizes. It oversamples the lowest
adult counts deliberately: the failure rates are **conditional stress tests**,
not posterior divergence rates. No prior or likelihood is changed, and the
code checks the coordinate maps and gradients against the original target.

## Sources

* SIR: https://github.com/TuringLang/Turing-Workshop/tree/main/2023-MRC-BSU-and-UKHSA/Part-2-More-Julia-and-some-Bayesian-inference
* GP: https://turinglang.org/docs/tutorials/gaussian-processes-introduction/
* BNN: https://turinglang.org/docs/tutorials/bayesian-neural-networks/
* Lapwing: S. P. Brooks, R. King & B. J. T. Morgan (2004), “A Bayesian approach to combining animal abundance and demographic data”, *Animal Biodiversity and Conservation* 27.1, Annex, pp. 526–529.
