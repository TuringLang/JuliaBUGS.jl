# Cervix: Case-Control Study with Errors in Covariates

Carroll, Gail and Lubin (1993) studied how an estimated odds ratio changes when the exposure behind it is measured with error, using data on herpes simplex virus (HSV) and invasive cervical cancer. The 2044 women in the data are 732 cases (`d = 1`) and 1312 controls (`d = 0`). Every one of them has a western blot reading `w`, which is often wrong. Only 115 also have `x`, a reading from a more accurate method. For the other 1929 women `x` is `missing` and has to be inferred.

The model combines a logistic regression of disease on true exposure with a measurement model for the inaccurate test. The chance that `w` is positive may depend on both the true exposure and the disease status, so the test can be wrong more often for controls than for cases. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Cervix.html).

## Model

```math
\begin{aligned}
x_i &\sim \text{Bernoulli}(q) \\
d_i &\sim \text{Bernoulli}(p_i), \qquad \text{logit}(p_i) = \beta_{0C} + \beta x_i \\
w_i &\sim \text{Bernoulli}(\phi_{x_i + 1,\ d_i + 1})
\end{aligned}
```

Here $\beta$ is the log odds ratio of disease, the quantity of interest. It and $\beta_{0C}$ have normal priors with precision $10^{-5}$, and `q` and the four entries of $\phi$ are uniform on the unit interval. The derived quantities `gamma1` and `gamma2` are the exposure probabilities among controls and cases, $P(x = 1 \mid d = 0)$ and $P(x = 1 \mid d = 1)$.

```@example cervix
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.cervix
cervix = JuliaBUGS.BUGSModelDef(example.model_def)
```

The original BUGS program, with its comments:

```@example cervix
print(example.original_syntax_program)
```

## Data

The data are supplied as a `NamedTuple` with the number of women `N`, the disease status `d`, the western blot reading `w`, and the accurate reading `x`, which is `missing` for most of them.

```@example cervix
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example cervix
model = cervix(data, example.inits)
nothing # hide
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.cervix`, which ships with the package.

## Sampling

The missing `x[i]` are discrete, so NUTS cannot update them. We sum them out with [auto-marginalization](../inference/auto_marginalization.md), and NUTS then samples only the seven continuous parameters. With so few parameters, ForwardDiff is much faster here than Mooncake.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, ForwardDiff, FlexiChains

model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseAutoMarginalization())
model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())

n_samples, n_adapts = 2000, 1000
chain = AbstractMCMC.sample(
    model, NUTS(0.8), n_samples;
    chain_type=VNChain, n_adapts=n_adapts, discard_initial=n_adapts,
)
summarystats(chain)
```

This fit is slow. One chain takes about 40 minutes.

The chain starts from the initial values given to the model. A second set, for another chain, is available as `example.inits_alternative`.

## Results

The published reference posterior summaries for this example are:

| Parameter  | Mean   | Std     |
|------------|--------|---------|
| `beta`     | 0.6156 | 0.3406  |
| `beta0C`   | -0.902 | 0.1892  |
| `gamma1`   | 0.4376 | 0.05305 |
| `gamma2`   | 0.588  | 0.06298 |
| `phi[1,1]` | 0.3159 | 0.05324 |
| `phi[1,2]` | 0.2167 | 0.08086 |
| `phi[2,1]` | 0.5716 | 0.06357 |
| `phi[2,2]` | 0.7688 | 0.0639  |
| `q`        | 0.4915 | 0.04115 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
