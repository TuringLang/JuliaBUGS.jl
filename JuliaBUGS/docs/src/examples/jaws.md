# Jaws: Repeated Measures Analysis of Variance

Elston and Grizzle (1962) measured the height of the ramus bone, part of the jaw, in 20 boys at ages 8, 8.5, 9 and 9.5 years. The question is how the bone grows in the population, not in any one boy.

The four measurements of a boy are not independent, so they are modelled together. Each row of `Y` is a draw from a multivariate normal with a common mean and a common, unstructured precision matrix. The original write-up fits a constant, a linear and a quadratic curve to the mean. The version here is the linear one. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Jaws.html).

## Model

```math
\begin{aligned}
Y_{i,1:4} &\sim \text{MVNormal}(\mu,\ \Omega), \qquad i = 1, \ldots, 20 \\
\mu_j &= \beta_0 + \beta_1\, \text{age}_j \\
\Omega &\sim \text{Wishart}(R,\ 4)
\end{aligned}
```

BUGS parameterises the multivariate normal by its precision matrix $\Omega$, and the model records the covariance as `Sigma`, the inverse of $\Omega$. The Wishart prior has 4 degrees of freedom, the smallest value allowed for a 4-by-4 matrix, and an identity scale matrix `R`. The coefficients $\beta_0$ and $\beta_1$ have independent normal priors with precision 0.001.

```@example jaws
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.jaws
jaws = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the number of measurements per boy `M`, the number of boys `N`, the 20-by-4 matrix `Y` of bone heights, the ages `age`, and the Wishart scale matrix `R`.

```@example jaws
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example jaws
model = jaws(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.jaws`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model, and `Omega`, which has none, starts from a random draw.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = jaws(data, example.inits; adtype=AutoMooncake(; config=nothing))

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

| Parameter | Mean  | Std    |
|-----------|-------|--------|
| `beta0`   | 33.52 | 1.936  |
| `beta1`   | 1.889 | 0.2203 |
| `mu[1]`   | 48.63 | 0.5504 |
| `mu[2]`   | 49.58 | 0.5421 |
| `mu[3]`   | 50.52 | 0.556  |
| `mu[4]`   | 51.47 | 0.5904 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error. The chain has no columns for `mu`, because the likelihood depends on it. Compute it as `mu[j] = beta0 + beta1 * age[j]`.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
