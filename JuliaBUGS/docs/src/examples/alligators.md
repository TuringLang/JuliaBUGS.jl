# Alligators: Multinomial Logistic Regression

The data, from Agresti (1990), are the stomach contents of 219 alligators, classified by lake (4 lakes), size (2 classes) and main food type (5 categories). The counts form a 4-by-2-by-5 array `X`. The question is whether what an alligator eats depends on where it lives and how big it is.

This is a multinomial logistic regression: within each lake and size, the five counts are a multinomial draw, and the log odds of each food against a baseline food are a lake effect plus a size effect. The program fits it as a set of Poisson regressions, which gives the same likelihood for those effects. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Aligators.html).

## Model

```math
\begin{aligned}
X_{ijk} &\sim \text{Poisson}(\mu_{ijk}) \\
\log \mu_{ijk} &= \lambda_{ij} + \alpha_k + \beta_{ik} + \gamma_{jk}
\end{aligned}
```

Each $\lambda_{ij}$ is a free parameter with a flat prior, `dflat()`, that absorbs the total count of its lake and size. The effects are measured against the first lake, the first size and the first food, so $\alpha_1$, the first row and column of $\beta$, and the first row and column of $\gamma$ are zero. The derived quantities `b` and `g` shift the lake and size effects to sum to zero, to compare them with Agresti's results.

```@example alligators
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.alligators
alligators = JuliaBUGS.BUGSModelDef(example.model_def)
```

The original BUGS program, with its comments:

```@example alligators
print(example.original_syntax_program)
```

## Data

The data are supplied as a `NamedTuple` with the number of lakes `I`, sizes `J` and foods `K`, and the array `X` of counts.

```@example alligators
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example alligators
model = alligators(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.alligators`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = alligators(data, example.inits; adtype=AutoMooncake(; config=nothing))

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

| Parameter | Mean    | Std    |
|-----------|---------|--------|
| `b[1,2]`  | -1.809  | 0.4705 |
| `b[1,3]`  | -0.337  | 0.614  |
| `b[1,4]`  | 0.5645  | 0.5681 |
| `b[1,5]`  | 0.2861  | 0.3644 |
| `b[2,2]`  | 0.8471  | 0.3415 |
| `b[2,3]`  | 0.9382  | 0.5172 |
| `b[2,4]`  | -1.279  | 1.01   |
| `b[2,5]`  | -0.6744 | 0.54   |
| `b[3,2]`  | 1.076   | 0.3502 |
| `b[3,3]`  | 1.451   | 0.5103 |
| `b[3,4]`  | 0.9416  | 0.5918 |
| `b[3,5]`  | 0.9967  | 0.3929 |
| `b[4,2]`  | -0.1136 | 0.2929 |
| `b[4,3]`  | -2.053  | 1.007  |
| `b[4,4]`  | -0.2273 | 0.6213 |
| `b[4,5]`  | -0.6084 | 0.4099 |
| `g[1,2]`  | 0.7646  | 0.2024 |
| `g[1,3]`  | -0.1807 | 0.3109 |
| `g[1,4]`  | -0.343  | 0.3391 |
| `g[1,5]`  | 0.1898  | 0.235  |
| `g[2,2]`  | -0.7646 | 0.2024 |
| `g[2,3]`  | 0.1807  | 0.3109 |
| `g[2,4]`  | 0.343   | 0.3391 |
| `g[2,5]`  | -0.1898 | 0.235  |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
