# Biopsies: Discrete Variable Latent Class Model

Spiegelhalter and Stovin (1983) studied transplanted hearts that were biopsied more than once in a sitting. The data are 414 biopsies from 157 sessions, 57 with two biopsies and 100 with three. Every biopsy was graded on a four-point scale, from no rejection up to moderate or severe rejection. A biopsy samples only a small part of the heart, so two biopsies from the same session can disagree. The question is how the true rejection states are distributed, and how unreliable a single reading is.

The model treats the true state of each session as an unobserved discrete label, which makes this a latent class model. The biopsies of session $i$ are then a multinomial draw from the row of a misclassification matrix picked out by its true state. It is one of the examples in [Volume 2 of the classic BUGS examples](https://www.multibugs.org/examples/latest/VolumeII.html); see also the [OpenBUGS version of this example](https://chjackson.github.io/openbugsdoc/Examples/Biopsies.html).

## Model

```math
\begin{aligned}
\text{true}_i &\sim \text{Categorical}(p) \\
\text{biopsies}_{i,1:4} &\sim \text{Multinomial}\left(\text{error}_{\text{true}_i, 1:4},\ n_i\right)
\end{aligned}
```

The model assumes that a biopsy can understate the true state but never overstate it, so every entry of `error` above the diagonal is zero. The remaining entries of each row have a flat Dirichlet prior, and so does the class distribution $p$.

```@example biopsies
using JuliaBUGS

example = JuliaBUGS.BUGSExamples.VOLUME_2.biopsies
biopsies = JuliaBUGS.BUGSModelDef(example.model_def)
```

## Data

The data are supplied as a `NamedTuple` with the number of sessions `ns`, the 157-by-4 matrix `biopsies` of counts per grade, and the Dirichlet parameters `prior`. The matrix `error` holds the fixed entries as numbers and the unknown ones as `missing`.

```@example biopsies
data = example.data
```

Calling the model definition with the data and the example's initial values builds the model:

```@example biopsies
model = biopsies(data, example.inits)
```

The model, data and initial values come from `JuliaBUGS.BUGSExamples.VOLUME_2.biopsies`, which ships with the package.

## Sampling

The true states are discrete, so NUTS cannot update them. We sum them out with [auto-marginalization](../inference/auto_marginalization.md), and NUTS then samples only `p` and `error`. With so few parameters, ForwardDiff is much faster here than Mooncake.

```julia
using AbstractMCMC, AdvancedHMC, ADTypes, ForwardDiff, FlexiChains

model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseAutoMarginalization())
model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())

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

| Parameter    | Mean    | Std     |
|--------------|---------|---------|
| `error[2,1]` | 0.5875  | 0.06656 |
| `error[2,2]` | 0.4125  | 0.06656 |
| `error[3,1]` | 0.3416  | 0.0449  |
| `error[3,2]` | 0.03708 | 0.01763 |
| `error[3,3]` | 0.6213  | 0.04684 |
| `error[4,1]` | 0.0992  | 0.04295 |
| `error[4,2]` | 0.02187 | 0.02251 |
| `error[4,3]` | 0.2055  | 0.06041 |
| `error[4,4]` | 0.6734  | 0.07332 |
| `p[1]`       | 0.1527  | 0.04979 |
| `p[2]`       | 0.3116  | 0.05514 |
| `p[3]`       | 0.3886  | 0.04336 |
| `p[4]`       | 0.1471  | 0.02971 |

A correctly converged chain's `summarystats` should reproduce these values up to Monte Carlo error.

See also: the [example gallery overview](index.md) and the [getting-started tutorial](../getting_started.md).
