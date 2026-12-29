# Example Gallery

These are the classic BUGS Volume 1 and Volume 2 examples, rewritten as runnable JuliaBUGS pages. Each page states the model, loads the data, fits it, and shows the results, so you can read the model and reproduce the numbers in one place. If you know these examples from WinBUGS, OpenBUGS, or JAGS, they should feel familiar; the original write-ups live at the MultiBUGS pages for [Volume 1](https://www.multibugs.org/examples/latest/VolumeI.html) and [Volume 2](https://www.multibugs.org/examples/latest/VolumeII.html).

Every example ships inside the package, and each page reads its model and data from there, so you do not need to retype anything. Each one is available as `JuliaBUGS.BUGSExamples.VOLUME_1.<key>` or `JuliaBUGS.BUGSExamples.VOLUME_2.<key>`, which bundles the model definition, the data, a set of initial values, and reference results you can compare against.

## Volume 1

| Example | Model |
|---|---|
| [Rats: Normal Hierarchical Model](rats.md) | Normal hierarchical (random-effects linear growth curve) model for the weekly weights of 30 young rats. |
| [Pumps: Conjugate Gamma-Poisson Hierarchical Model](pumps.md) | Conjugate gamma-Poisson hierarchical model for failure rates of ten power plant pumps |
| [Dogs: Loglinear Model for Binary Data](dogs.md) | Loglinear model for binary avoidance-learning data from the Solomon-Wynne dog experiment |
| [Seeds: Random Effect Logistic Regression](seeds.md) | Random-effects logistic regression for a 2×2 factorial seed-germination experiment across 21 plates. |
| [Surgical: Institutional Ranking](surgical.md) | Independent binomial and hierarchical logistic random-effects models for ranking 12 hospitals by cardiac surgery mortality. |
| [Magnesium: Sensitivity to Prior Distributions in Meta-Analysis](magnesium.md) | Random-effects meta-analysis of eight magnesium trials fit under six alternative priors on the between-study variance. |
| [Salm: Extra-Poisson Variation in Dose-Response Study](salm.md) | Log-linear Poisson regression with plate-level normal random effects for salmonella mutagenicity dose-response counts. |
| [Equiv: Bioequivalence in a Cross-Over Trial](equiv.md) | Normal hierarchical (linear mixed) model assessing bioequivalence of two drug formulations from a two-period cross-over trial. |
| [Dyes: Variance Components Model](dyes.md) | One-way random effects model separating between-batch and within-batch variation in dyestuff yield. |
| [Stacks: Robust Regression](stacks.md) | Robust linear regression with outlier detection on Brownlee's stack loss data |
| [Epilepsy: Repeated Measures on Poisson Counts](epil.md) | Poisson generalized linear mixed model for repeated seizure counts in a randomized epilepsy trial, with subject and subject-by-visit random effects. |
| [Blockers: Random Effects Meta-Analysis of Clinical Trials](blockers.md) | Random effects meta-analysis pooling 22 beta-blocker trials of mortality after myocardial infarction. |
| [Oxford: Smooth Fit to Log-Odds Ratios](oxford.md) | Hierarchical binomial logistic model smoothing the log-odds ratio of childhood cancer versus prenatal X-ray exposure over birth years. |
| [LSAT: Item Response](lsat.md) | Rasch item response model for 1000 students' answers to a 5-item LSAT section |
| [Bones: Latent Trait Model for Multiple Ordered Categorical Responses](bones.md) | Latent trait (graded-response item response) model that estimates children's skeletal ages from 34 ordered categorical maturity indicators. |
| [Mice: Weibull Regression](mice.md) | Weibull regression survival model for censored mouse photocarcinogenicity data across four treatment groups |
| [Kidney: Weibull Regression with Random Effects](kidney.md) | Weibull survival regression with patient-level random effects for censored kidney-infection recurrence times |
| [Leuk: Cox Regression](leuk.md) | Cox proportional-hazards survival model in counting-process form for censored leukemia remission times |
| [LeukFr: Cox Regression with Random Effects](leukfr.md) | Cox proportional-hazards survival model with a normal pair-level frailty (random effect) for the Freireich leukaemia remission data. |

## Volume 2

| Example | Model |
|---|---|
| [Dugongs: Nonlinear Growth Curve](dugongs.md) | Nonlinear regression with a finite upper limit for the lengths of 27 dugongs by age. |
| [Orange Trees: Nonlinear Growth Curve](orange_trees.md) | Logistic growth curves with independent random effects for the trunks of five orange trees. |
| [Orange Trees: Multivariate Random Effects](orange_trees_multivariate.md) | The same growth curves with a trivariate normal distribution for the random effects. |
| [Biopsies: Discrete Variable Latent Class Model](biopsies.md) | Latent class model for repeated, error-prone grades of heart transplant rejection. |
| [Eyes: Normal Mixture Model](eyes.md) | Two-component normal mixture for peak sensitivity wavelengths of a monkey's eyes. |
| [Hearts: Mixture Model for Count Data](hearts.md) | Binomial mixture separating cured patients from those whose heart contractions became less frequent. |
| [Air: Berkson Measurement Error](air.md) | Logistic regression of respiratory illness on NO2 exposure measured with error. |
| [Cervix: Case-Control Study with Errors in Covariates](cervix.md) | Logistic regression of cervical cancer on a virus exposure that is missing for most women. |
| [Jaws: Repeated Measures Analysis of Variance](jaws.md) | Multivariate normal linear growth model for the jaw bones of 20 boys. |
| [Birats: Bivariate Normal Hierarchical Model](birats.md) | The Rats growth model with correlated intercepts and slopes. |
| [Schools: Ranking School Examination Results](schools.md) | Multivariate hierarchical regression for the exam scores of 1978 pupils in 38 schools. |
| [Beetles: Choice of Link Function](beetles.md) | Binomial dose-response regression for beetles exposed to carbon disulphide. |
| [Alligators: Multinomial Logistic Regression](alligators.md) | Multinomial logistic regression, fitted as Poisson regressions, for the food choice of 219 alligators. |
| [Endo: Conditional Inference in Case-Control Studies](endo.md) | Conditional logistic model for a matched case-control study of endometrial cancer. |

New to the workflow these pages assume? See [Getting Started](../getting_started.md) for the model-to-samples walkthrough that every example page follows.
