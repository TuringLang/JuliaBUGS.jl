# Orange Trees: Multivariate Random Effects

This is the multivariate normal version of the [Orange Trees example](orange_trees.md), and it uses the same data: the trunk circumference of $K = 5$ orange trees, each measured on the same $n = 7$ occasions between 118 and 1582 days. The likelihood is unchanged, a normal distribution about a logistic growth curve with tree-specific parameters.

What changes is the prior on those parameters. Instead of three independent normals, the vector $\theta_{i,1:3}$ is drawn from a single trivariate normal, so the model can learn that a tree with a large asymptote also tends to have a particular growth rate. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/OtreesMVN.html).

## Model

```math
\begin{aligned}
Y_{ij} &\sim \text{Normal}(\eta_{ij}, \tau_C) \\
\eta_{ij} &= \frac{\phi_{i1}}{1 + \phi_{i2} \exp(\phi_{i3} x_j)} \\
\phi_{i1} &= \exp(\theta_{i1}), \quad \phi_{i2} = \exp(\theta_{i2}) - 1, \quad \phi_{i3} = -\exp(\theta_{i3}) \\
\theta_{i,1:3} &\sim \text{MVNormal}(\mu, \tau) \\
\tau &\sim \text{Wishart}(R, 3)
\end{aligned}
```

Following the BUGS convention, `dmnorm` takes a precision matrix, so the 3-by-3 matrix `tau` is the inverse covariance of the random effects. Its Wishart prior has $R = 0.1 I$ and 3 degrees of freedom, the smallest value allowed for a 3-by-3 matrix. The mean vector $\mu$ has a multivariate normal prior with zero mean and precision $10^{-6} I$, and the residual precision $\tau_C$ a vague gamma prior. The covariance `sigma2` is the inverse of `tau`, and `sigma[i]` is the square root of its $i$th diagonal element.

```@example orange_trees_multivariate
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.orange_trees_multivariate
orange_trees_multivariate = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple`. `n`, `K`, `x` and `Y` are the same as in the univariate version, `mean` and `prec` give the prior on $\mu$, and `R` is the Wishart scale matrix.

```@example orange_trees_multivariate
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example orange_trees_multivariate
model = orange_trees_multivariate(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.orange_trees_multivariate`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = orange_trees_multivariate(
    data, example.inits; adtype=AutoMooncake(; config=nothing)
)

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

| Parameter  | Mean   | Std    |
|------------|--------|--------|
| `mu[1]`    | 5.266  | 0.1363 |
| `mu[2]`    | 2.196  | 0.1629 |
| `mu[3]`    | -5.885 | 0.1421 |
| `sigma[1]` | 0.2587 | 0.1145 |
| `sigma[2]` | 0.2636 | 0.1282 |
| `sigma[3]` | 0.2302 | 0.1073 |
| `sigmaC`   | 7.902  | 1.207  |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
