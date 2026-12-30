# Birats: Bivariate Normal Hierarchical Model

This example returns to the [Rats](rats.md) data, 30 young rats weighed at ages $x_j = 8, 15, 22, 29, 36$ days, and gives the growth-curve coefficients a joint population distribution. In the Rats example each rat's intercept and slope come from two separate normal distributions, so they are independent a priori. Here the pair comes from a bivariate normal, so the model can express a correlation between them, for example that heavier rats also grow faster. This is the model Gelfand et al. (1990) used for these data.

Unlike in the Rats example, the ages are not centred, so $\beta_{i1}$ is the rat's weight at age zero. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/BiRats.html).

## Model

```math
\begin{aligned}
Y_{ij} &\sim \text{Normal}(\beta_{i1} + \beta_{i2} x_j,\ \tau_C) \\
\beta_{i,1:2} &\sim \text{MVNormal}(\mu_\beta,\ R) \\
R &\sim \text{Wishart}(\Omega,\ 2)
\end{aligned}
```

The second argument of every normal is a precision, or a precision matrix, following the BUGS convention. The population mean $\mu_\beta$ has a bivariate normal prior with zero mean and precision $10^{-6} I$. The Wishart prior on `R` has 2 degrees of freedom, the smallest value allowed for a 2-by-2 matrix, and scale matrix $\Omega = \text{diag}(200, 0.2)$. The measurement precision $\tau_C$ has a vague gamma prior, and `sigma` is $1/\sqrt{\tau_C}$.

```@example birats
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.birats
birats = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the ages `x`, the number of rats `N`, the number of measurements per rat `T`, the 30-by-5 matrix `Y` of weights, the prior parameters `mean` and `prec` of $\mu_\beta$, and the Wishart scale matrix `Omega`.

```@example birats
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example birats
model = birats(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.birats`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC. The [generated log density](../inference/evaluation_modes.md) makes this fit much faster than the default graph mode. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseGeneratedLogDensityFunction())
model = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))

n_samples, n_adapts = 2000, 1000
chain = AbstractMCMC.sample(
    model, NUTS(0.8), n_samples;
    chain_type=VNChain, n_adapts=n_adapts, discard_initial=n_adapts,
)
summarystats(chain)
```

A second set of initial values, for another chain, is available as `example.inits_alternative`.

## Results

The published reference posterior summaries for this example are:

| Parameter    | Mean  | Std    |
|--------------|-------|--------|
| `mu.beta[1]` | 106.6 | 2.361  |
| `mu.beta[2]` | 6.185 | 0.1063 |
| `sigma`      | 6.149 | 0.4789 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
