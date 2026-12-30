# Eyes: Normal Mixture Model

This example uses peak sensitivity wavelengths from microspectrophotometric records of a monkey's eyes, from the study of Bowmaker et al. (1985). There are $N = 48$ measurements between 529.0 and 553.2 nanometres. Their histogram has two peaks, which is what one would expect if the records came from two types of photoreceptor. The question is where the two peaks sit and in what proportion the records are split between them.

The model is a mixture of two normal distributions with a common precision. Each observation belongs to an unobserved group $T_i$, and is normal about the mean of that group. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Eyes.html).

## Model

```math
\begin{aligned}
y_i &\sim \text{Normal}(\lambda_{T_i}, \tau) \\
T_i &\sim \text{Categorical}(P), \qquad P \sim \text{Dirichlet}(1, 1) \\
\lambda_2 &= \lambda_1 + \theta, \qquad \theta \sim \text{Uniform}(0, 1000)
\end{aligned}
```

Here $\tau$ denotes the precision (inverse variance) of a normal distribution, following the BUGS convention, and `sigma` is $1/\sqrt{\tau}$. A mixture is identified only up to relabelling its groups, and a sampler can also put every observation into one group. Two parts of the model prevent this: $\theta$ is positive, so the second group always has the larger mean, and the data fix the smallest observation to group 1 and the largest to group 2.

```@example eyes
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.eyes
eyes = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the wavelengths `y`, the number of measurements `N`, the Dirichlet parameters `alpha`, and the group labels `T`, which are `missing` except for the first and the last.

```@example eyes
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example eyes
model = eyes(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.eyes`, which ships with the package.

## Sampling

The group labels are discrete, so NUTS cannot update them. We sum them out with [auto-marginalization](../inference/auto_marginalization.md), and NUTS then samples only the continuous parameters.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseAutoMarginalization())
model = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))

n_samples, n_adapts = 2000, 1000
chain = AbstractMCMC.sample(
    model, NUTS(0.8), n_samples;
    chain_type=VNChain, n_adapts=n_adapts, discard_initial=n_adapts,
)
summarystats(chain)
```

The chain starts from the initial values given to the model. A second set, for another chain, is available as `example.inits_alternative`.

## Results

The published reference posterior summaries for this example are:

| Parameter   | Mean   | Std     |
|-------------|--------|---------|
| `P[1]`      | 0.5982 | 0.09059 |
| `P[2]`      | 0.4018 | 0.09059 |
| `lambda[1]` | 536.8  | 0.9863  |
| `lambda[2]` | 548.8  | 1.403   |
| `sigma`     | 3.829  | 0.7176  |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error. The chain has no column for `lambda[2]`, because the likelihood depends on it. Compute it as `lambda[1] + theta`.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
