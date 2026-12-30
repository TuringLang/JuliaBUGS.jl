# Schools: Ranking School Examination Results

This example concerns the examination results of 1978 pupils from 38 schools. For each pupil the data record an exam score `Y`, a London Reading Test score `LRT` taken at intake, a verbal reasoning band `VR`, and the pupil's `Gender`. Two more variables describe the school: `School.gender` for all-girls, all-boys or mixed schools, and `School.denom` for its denomination. The question is how to rank the schools once differences between the pupils they admit are taken into account, which a table of raw averages does not do.

The model is a multivariate hierarchical regression. Each school has its own intercept and its own slopes on `LRT` and on the first verbal reasoning indicator, drawn together from a trivariate normal distribution. The other eight effects are common to all schools. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Schools.html).

## Model

Writing $s(p)$ for the school of pupil $p$, the model is

```math
\begin{aligned}
Y_p &\sim \text{Normal}(\mu_p,\ \tau_p) \\
\mu_p &= \alpha_{s(p),1} + \alpha_{s(p),2}\, \text{LRT}_p + \alpha_{s(p),3}\, \text{VR}_{p,1} + \beta_1 \text{LRT}_p^2 + \beta_2 \text{VR}_{p,2} + \beta_3 \text{Gender}_p + \cdots \\
\log \tau_p &= \theta + \phi \, \text{LRT}_p \\
\alpha_{j,1:3} &\sim \text{MVNormal}(\gamma,\ T), \qquad j = 1, \ldots, 38
\end{aligned}
```

The second argument of a normal is its precision, following the BUGS convention. The residual precision $\tau_p$ depends on the intake score, so pupils with low reading scores can vary more than pupils with high ones. `min.var` and `max.var` give the residual variance at the lowest and the highest `LRT` score. The mean $\gamma$ has a multivariate normal prior, the precision matrix $T$ a Wishart prior with 3 degrees of freedom, and the common effects vague normal priors.

```@example schools
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.schools
schools = JuliaBUGS.BUGSModelDef(example.model_def)
```

The original BUGS program, with its comments:

```@example schools
print(example.original_syntax_program)
```

## Data

The data are supplied as a `NamedTuple` with the number of pupils `N` and schools `M`, the school of each pupil `school`, the variables above, and the prior parameters `mn`, `prec` and `R`. The categorical variables are indicator columns with one level left out, so `VR` and `School.gender` have two columns and `School.denom` has three.

```@example schools
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example schools
model = schools(data, example.inits)
nothing # hide
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.schools`, which ships with the package.

## Sampling

We draw posterior samples with the NUTS sampler from AdvancedHMC. This model is large, so we switch to the [generated log density](../inference/evaluation_modes.md), whose gradient is more than 100 times faster here than in the default graph mode. One chain still takes about 15 minutes. It starts from the initial values given to the model.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, Mooncake, FlexiChains

model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseGeneratedLogDensityFunction())
model = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))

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

| Parameter  | Mean      | Std     |
|------------|-----------|---------|
| `beta[1]`  | 0.0002589 | 9.8e-5  |
| `beta[2]`  | 0.4143    | 0.0597  |
| `beta[3]`  | 0.1698    | 0.04795 |
| `beta[4]`  | 0.1119    | 0.132   |
| `beta[5]`  | 0.05174   | 0.1048  |
| `beta[6]`  | -0.2844   | 0.1853  |
| `beta[7]`  | 0.1433    | 0.1049  |
| `beta[8]`  | -0.1671   | 0.1792  |
| `gamma[1]` | -0.662    | 0.09236 |
| `gamma[2]` | 0.03141   | 0.01023 |
| `gamma[3]` | 0.9507    | 0.08317 |
| `phi`      | -0.002685 | 0.00283 |
| `theta`    | 0.5801    | 0.03232 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
