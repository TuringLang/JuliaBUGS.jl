# Dugongs: Nonlinear Growth Curve

This example is the nonconjugate analysis of Carlin and Gelfand (1991), using data collected by Ratkowsky (1983). It pairs an age with a length for each of 27 dugongs, or sea cows. The ages $x_i$ run from 1 to 31.5 years and the lengths $Y_i$ from 1.77 to 2.72. Length rises quickly over the first few years and then flattens out, so the question is how to describe a curve that slows down towards a maximum size.

The mean length approaches a ceiling $\alpha$ geometrically, with $\beta$ setting the total growth up to that ceiling and $\gamma$ controlling how fast the curve gets there. Because $\gamma$ enters the mean through an exponent, its full conditional distribution is neither conjugate nor log-concave, which makes this a standard test case for samplers. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Dugongs.html).

## Model

```math
\begin{aligned}
Y_i &\sim \text{Normal}(\mu_i, \tau), \qquad i = 1, \ldots, 27 \\
\mu_i &= \alpha - \beta \gamma^{x_i}, \qquad \alpha, \beta > 0, \; 0 < \gamma < 1
\end{aligned}
```

Here $\tau$ denotes the precision (inverse variance) of a normal distribution, following the BUGS convention, and `sigma` is $1/\sqrt{\tau}$. The prior on $\gamma$ is uniform on $(0.5, 1)$, $\alpha$ and $\beta$ are uniform on $(0, 100)$, and $\tau$ has a vague gamma prior. The model also records $U_3 = \operatorname{logit}(\gamma)$.

```@example dugongs
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.dugongs
dugongs = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the ages `x`, the lengths `Y`, and the number of animals `N`.

```@example dugongs
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example dugongs
model = dugongs(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.dugongs`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = dugongs(data, example.inits; adtype=AutoMooncake(; config=nothing))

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

| Parameter | Mean    | Std     |
|-----------|---------|---------|
| `U3`      | 1.866   | 0.2873  |
| `alpha`   | 2.655   | 0.07926 |
| `beta`    | 0.9751  | 0.07952 |
| `gamma`   | 0.8626  | 0.03457 |
| `sigma`   | 0.09917 | 0.01503 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
