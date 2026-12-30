# Air: Berkson Measurement Error

Whittemore and Keller (1988) asked whether children who breathe more nitrogen dioxide (NO2) at home report more respiratory illness, and Stephens and Dellaportas (1992) later analysed the same data by Bayesian methods. The 103 children are split into three groups by the NO2 concentration measured in their bedroom. The groups have `n` = 48, 34 and 21 children, of whom `y` = 21, 20 and 15 reported illness. The covariate `Z` is the midpoint of each group's range, 10, 30 and 50.

The bedroom reading only stands in for the exposure that matters, the true average NO2 level $X_j$ of the children in group $j$. The model writes the true exposure as a function of the recorded one, which makes this a Berkson measurement-error model. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Air.html).

## Model

```math
\begin{aligned}
y_j &\sim \text{Binomial}(p_j,\ n_j), \qquad j = 1, 2, 3 \\
\text{logit}(p_j) &= \theta_1 + \theta_2 X_j \\
X_j &\sim \text{Normal}(\alpha + \beta Z_j,\ \tau)
\end{aligned}
```

The second argument of the normal is a precision (inverse variance), following the BUGS convention. The calibration $\alpha = 4.48$, $\beta = 0.76$ and $\tau = 0.01234$ is treated as known. Only the coefficients $\theta_1$ and $\theta_2$, with vague normal priors, and the three exposures $X_j$ are estimated.

```@example air
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.air
air = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the number of groups `J`, the counts `y` and `n`, the recorded concentrations `Z`, and the calibration constants `tau`, `alpha` and `beta`.

```@example air
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example air
model = air(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.air`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = air(data, example.inits; adtype=AutoMooncake(; config=nothing))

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

| Parameter  | Mean   | Std     |
|------------|--------|---------|
| `X[1]`     | 13.48  | 8.403   |
| `X[2]`     | 27.35  | 7.462   |
| `X[3]`     | 40.73  | 8.798   |
| `theta[1]` | -1.061 | 2.42    |
| `theta[2]` | 0.0519 | 0.09807 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error. Three binomial counts say little about the slope, so `theta[1]` and `theta[2]` have long tails and their standard deviations vary noticeably from one run to the next.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
