# Endo: Conditional Inference in Case-Control Studies

This example analyses a matched case-control study of endometrial cancer, with data from Breslow and Day (1980). There are 183 pairs, each a case matched with one control, and the exposure of interest is estrogen use. In 43 pairs only the case was exposed, in 7 only the control, in 12 both, and in the remaining 121 neither.

The quantity of interest is the log odds ratio `beta` of the exposure. Conditioning on exactly one member of each pair being a case removes the baseline risk of the pair, so `beta` can be estimated without 183 extra intercepts. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Endo.html).

## Model

The conditional likelihood is a multinomial with one trial over the two members of a pair:

```math
\begin{aligned}
Y_{i,1:2} &\sim \text{Multinomial}(p_{i,1:2},\ 1) \\
p_{ij} &= \frac{\exp(\beta\, \text{est}_{ij})}{\exp(\beta\, \text{est}_{i1}) + \exp(\beta\, \text{est}_{i2})}
\end{aligned}
```

When both members of a pair have the same exposure the two probabilities are one half whatever $\beta$ is, so only the 50 other pairs carry information about it. The prior on $\beta$ is normal with precision $10^{-6}$.

```@example endo
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.endo
endo = JuliaBUGS.BUGSModelDef(example.model_def)
```

The original BUGS program has two other ways to write the same model as comments, a logistic regression on the difference in exposure and a set of Poisson regressions:

```@example endo
print(example.original_syntax_program)
```

## Data

The data are supplied as a `NamedTuple` with the counts of pairs `n10` (only the case exposed), `n01` (only the control) and `n11` (both), the number of pairs `I`, and the size of a pair `J`. The first loops of the program expand these counts into the exposures `est` and the outcomes `Y`.

```@example endo
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example endo
model = endo(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.endo`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC, rebuilding the model with gradient support first. The chain starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = endo(data, example.inits; adtype=AutoMooncake(; config=nothing))

n_samples, n_adapts = 2000, 1000
chain = AbstractMCMC.sample(
    model, NUTS(0.8), n_samples;
    chain_type=VNChain, n_adapts=n_adapts, discard_initial=n_adapts,
)
summarystats(chain)
```

A second set of initial values, for another chain, is available as `example.inits_alternative`.

## Results

The published reference posterior summary for this example is:

| Parameter | Mean  | Std    |
|-----------|-------|--------|
| `beta`    | 1.873 | 0.4177 |

A correctly converged chain's `summarystats` should reproduce this value up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
