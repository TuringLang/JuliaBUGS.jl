# Hearts: Mixture Model for Count Data

This example uses data reported by Berry (1987) on 12 patients treated with a drug for frequent premature ventricular contractions (PVCs) of the heart. For each patient the data give the PVC count before the drug, `x`, and after it, `y`. Seven of the twelve patients had no PVCs at all after treatment. The question is how much the drug reduces the PVC rate, and whether it stops the contractions completely in some patients.

Following Farewell and Sprott (1988), the model has two kinds of patient: those cured by the drug, and those whose rate it only reduced. A zero count fits both, so the group a patient belongs to has to be inferred. Conditioning on the total $t_i = x_i + y_i$ removes the patient-specific Poisson rates and leaves a binomial likelihood. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Hearts.html).

## Model

```math
\begin{aligned}
y_i &\sim \text{Binomial}(P_{s_i + 1},\ t_i), \qquad t_i = x_i + y_i \\
s_i &\sim \text{Bernoulli}(\theta) \\
P_1 &= p, \qquad P_2 = 0 \\
\text{logit}(p) &= \alpha, \qquad \text{logit}(\theta) = \delta
\end{aligned}
```

The indicator $s_i$, called `state[i]` in the program, is 1 for a cured patient. Both $\alpha$ and $\delta$ have a $\text{Normal}(0, 10^{-4})$ prior, where the second argument is a precision (inverse variance), following the BUGS convention. The quantity $\beta = \exp(\alpha)$ is the ratio of the PVC rate after the drug to the rate before it among patients who were not cured, and $\theta$ is the probability of a cure.

```@example hearts
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.hearts
hearts = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the counts `x` and `y` before and after the drug, and the number of patients `N`.

```@example hearts
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example hearts
model = hearts(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.hearts`, which ships with the package.

## Sampling

The indicators `state` are discrete, so NUTS cannot update them. We sum them out with [auto-marginalization](../inference/auto_marginalization.md), and NUTS then samples only `alpha` and `delta`.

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

| Parameter | Mean    | Std    |
|-----------|---------|--------|
| `alpha`   | -0.4786 | 0.2764 |
| `beta`    | 0.6434  | 0.1777 |
| `delta`   | 0.3172  | 0.6269 |
| `theta`   | 0.5721  | 0.141  |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error. The chain has no column for `theta`, because the likelihood depends on it. Compute it from `delta` as `logistic(delta)`.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
