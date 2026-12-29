# Orange Trees: Nonlinear Growth Curve

This example uses the orange tree growth data of Draper and Smith (1981), later reanalysed by Lindstrom and Bates (1990). The trunk circumference of each of $K = 5$ trees was recorded on the same $n = 7$ occasions, between 118 and 1582 days. The measurements grow from around 30 at the first occasion to between 140 and 214 at the last. The trees follow similar S-shaped curves but differ in how large they get and how quickly, so the question is how to estimate a common growth pattern while letting each tree have its own curve.

The model is a logistic growth curve with random effects. Tree $i$ has three parameters: an asymptotic circumference $\phi_{i1}$, a term $\phi_{i2}$ setting the size at time zero, and a negative rate constant $\phi_{i3}$. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Otrees.html) and the [multivariate version](orange_trees_multivariate.md), which replaces the three independent normal priors with one multivariate normal.

## Model

```math
\begin{aligned}
Y_{ij} &\sim \text{Normal}(\eta_{ij}, \tau_C) \\
\eta_{ij} &= \frac{\phi_{i1}}{1 + \phi_{i2} \exp(\phi_{i3} x_j)} \\
\phi_{i1} &= \exp(\theta_{i1}), \quad \phi_{i2} = \exp(\theta_{i2}) - 1, \quad \phi_{i3} = -\exp(\theta_{i3}) \\
\theta_{ik} &\sim \text{Normal}(\mu_k, \tau_k), \qquad k = 1, 2, 3
\end{aligned}
```

where the second argument of a normal distribution is its precision (inverse variance), following the BUGS convention. Writing each $\phi$ as a function of an unconstrained $\theta$ keeps the asymptote positive and the rate constant negative. The population parameters $\mu_k$ and $\tau_k$ and the residual precision $\tau_C$ have vague priors, and the `sigma` quantities are the corresponding standard deviations.

```@example orange_trees
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.orange_trees
orange_trees = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the number of occasions `n`, the number of trees `K`, the measurement days `x`, and the 5-by-7 matrix `Y` of circumferences.

```@example orange_trees
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example orange_trees
model = orange_trees(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.orange_trees`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = orange_trees(data, example.inits; adtype=AutoMooncake(; config=nothing))

n_samples, n_adapts = 2000, 1000
chain = AbstractMCMC.sample(
    model, NUTS(0.8), n_samples;
    chain_type=VNChain, n_adapts=n_adapts, discard_initial=n_adapts,
)
summarystats(chain)
```

With only five trees the data say little about the spread between them, so a few divergent transitions are common when `sigma[2]` or `sigma[3]` gets close to zero. A second set of initial values, for another chain, is available as `example.inits_alternative`.

## Results

The published reference posterior summaries for this example are:

| Parameter  | Mean   | Std     |
|------------|--------|---------|
| `mu[1]`    | 5.257  | 0.1252  |
| `mu[2]`    | 2.198  | 0.1171  |
| `mu[3]`    | -5.874 | 0.09403 |
| `sigma[1]` | 0.2369 | 0.1258  |
| `sigma[2]` | 0.1346 | 0.1166  |
| `sigma[3]` | 0.1014 | 0.08572 |
| `sigma.C`  | 7.972  | 1.188   |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
