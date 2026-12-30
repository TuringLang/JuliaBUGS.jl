# Beetles: Choice of Link Function

This is a dose-response experiment on beetles, reported by Bliss (1935) and analysed by Dobson (1983). Eight groups of between 56 and 63 beetles, 481 in total, were exposed to carbon disulphide for five hours at eight increasing concentrations, recorded on a log scale from 1.6907 to 1.8839. The data give the number killed in each group, from 6 of 59 at the lowest dose to 60 of 60 at the highest.

The counts are binomial, and the question is which link function between the death probability and the dose fits best. The model here uses the logistic link. The two alternatives, probit and complementary log-log, are in the program as comments. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Beetles.html).

## Model

```math
\begin{aligned}
r_i &\sim \text{Binomial}(p_i,\ n_i) \\
\text{logit}(p_i) &= \alpha^{*} + \beta \, (x_i - \bar{x})
\end{aligned}
```

The doses are centred at their mean to reduce the dependence between the intercept and the slope. The intercept on the original scale is $\alpha = \alpha^{*} - \beta \bar{x}$. Both $\alpha^{*}$ and $\beta$ have normal priors with precision 0.001, and `rhat[i]` is the expected number killed in group $i$, to compare with the observed `r[i]`.

```@example beetles
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.beetles
beetles = JuliaBUGS.BUGSModelDef(example.model_def)
```

The original BUGS program, with its comments:

```@example beetles
print(example.original_syntax_program)
```

In Julia syntax a link function moves to the right as its inverse, so `logit(p[i]) <- ...` becomes `p[i] = logistic(...)`. For the other two links use `phi` (probit) and `cexpexp` (complementary log-log).

## Data

The data are supplied as a `NamedTuple` with the doses `x`, the group sizes `n`, the numbers killed `r`, and the number of groups `N`.

```@example beetles
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example beetles
model = beetles(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.beetles`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = beetles(data, example.inits; adtype=AutoMooncake(; config=nothing))

n_samples, n_adapts = 2000, 1000
chain = AbstractMCMC.sample(
    model, NUTS(0.8), n_samples;
    chain_type=VNChain, n_adapts=n_adapts, discard_initial=n_adapts,
)
summarystats(chain)
```

A second set of initial values, for another chain, is available as `example.inits_alternative`.

## Results

The published reference posterior summaries for the logistic link are:

| Parameter | Mean   | Std    |
|-----------|--------|--------|
| `alpha`   | -60.78 | 5.168  |
| `beta`    | 34.3   | 2.904  |
| `rhat[1]` | 3.571  | 0.957  |
| `rhat[2]` | 9.955  | 1.691  |
| `rhat[3]` | 22.51  | 2.115  |
| `rhat[4]` | 33.9   | 1.768  |
| `rhat[5]` | 50.04  | 1.655  |
| `rhat[6]` | 53.21  | 1.108  |
| `rhat[7]` | 59.14  | 0.7393 |
| `rhat[8]` | 58.68  | 0.4284 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
