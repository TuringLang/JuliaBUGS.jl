# Checking the lapwing model against its ring recoveries

The [lapwing case study](lapwing.md) asks whether a sampler reproduced a posterior. This note asks whether that posterior describes the data, using two discrepancies. Its main point is the difference between a cohort named in advance and the most extreme cohort found by looking.

The predictive checks below use the random-walk reference fit: 16,000 draws in four chains. The final section compares them with draws from a NUTS fit in which one chain was trapped. No model was refitted.

## Two discrepancies

A posterior predictive check computes a summary of misfit for the observed data at each posterior draw, and again for data simulated from that draw. We simulated new **observations** given each draw's latent populations and parameters, not new population histories.

| Data | Discrepancy | Observed, mean | Simulated, mean | Simulated ≥ observed |
|:--|:--|--:|--:|--:|
| 34 census indices | Largest absolute standardized residual | 2.70 | 2.37 | 28.7% |
| 35 ringing cohorts | Sum over cohorts of squared standardized residuals of first-interval (same-year) reports | 52.25 | 35.02 | 4.09% |

The largest census residual is not unusual under the model. That is all the first row tests; it says nothing about trend, autocorrelation, or any other feature of the census series. The first-interval reports are more variable around their expectation than most simulated datasets.

![Census indices and first-interval reports with predictive bands, for the random-walk reference and for the log adults and total fit. The bands are similar in both columns. The 1992 cohort's 18 reports lie above the band.](lapwing-observation-checks.png)

## A particular cohort, or the most extreme of 35

Of the birds ringed in 1992, 18 were reported dead in the first interval, where the model expects 8.6. That cohort supplies 10.4 of the 52.25.

| Question | Probability under the model |
|:--|--:|
| **A particular cohort.** Would the 1992 cohort produce 18 or more? | 0.41% |
| **Across cohorts.** Would the most extreme of 35 cohorts be at least this extreme? | 8.55% |

The first is a binomial upper tail for one cohort, averaged over posterior draws. The second checks both directions: does any cohort have an absolute standardized residual at least as large as the largest observed one? For each posterior draw, multiply the 35 probabilities of staying strictly inside that threshold and subtract the product from one. Simulating instead of integrating gives 0.47% and 8.77%.

The first number answers a question that was not posed before seeing the data. We looked at 35 cohorts and 1992 stood out, so the second number applies: about one dataset in twelve from this model would contain a cohort at least as extreme.

Two further calculations describe the excess. Neither explains it.

- **Leaving 1992 out of the statistic** gives a tail frequency of 17.96% instead of 4.09%. This is arithmetic on the discrepancy. The posterior was still fitted with 1992 included, so it tells us nothing about what a refit without that cohort would show, in either direction.
- **Reported at all, or reported in the first interval?** Comparing birds ever reported with birds never reported gives 7.97%. Comparing first-interval with later reports, among birds that were reported, gives 2.56%. In 1992, 25 birds were ever reported (16.9 expected), 18 of them in the first interval (12.7 expected). The misfit is more in the **timing of reports** than in their number. The data record when a dead bird was reported. Whether first-year mortality, reporting, or something else about that year lies behind the timing is not something this check can separate.

A tail frequency of this kind is not the probability that the model is wrong.

## These checks did not flag a trapped chain

The right column of the figure uses the fit in which chain 3 never left the low tail of year-two adults. The bands barely differ from the reference.

| Chain of the log adults + total fit | 1 | 2 | 3 | 4 |
|:--|--:|--:|--:|--:|
| Census check, simulated ≥ observed | 30.50% | 30.25% | 70.50% | 30.00% |
| Recovery check, simulated ≥ observed | 3.75% | 5.00% | 4.50% | 4.25% |

The recovery check did not distinguish chain 3. The census check moved toward a larger tail frequency: chain 3's census variance averaged 52,441 against about 28,000 in the others, and its observed discrepancy averaged 2.09 against about 2.7. A predictive check is not a convergence check. Examine the chains first.

## Where the numbers come from

These checks were computed outside the example scripts, from the draws of the `normal-rwmh` reference chains and the data in `examples/lapwing_data.jl`. Census residuals are standardized by the draw's observation standard deviation, `sqrt(sigy)`. First-interval residuals are standardized by the binomial standard deviation for the cohort's release total and first-interval probability. Ties count as simulated ≥ observed.
