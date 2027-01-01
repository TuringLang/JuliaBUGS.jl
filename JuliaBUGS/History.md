# JuliaBUGS Changelog

## 0.18.7

### Bug Fixes

- `@bugs` strings no longer drop the rest of an expression after a comment. With `x <- a # note` followed by `+ b`, `x` was set to `a`, without an error. Models written this way now give different results (#613).
- `@bugs` strings now accept `a[i -b]`, `a[1 :n]`, `x<--1` with another statement after it, line breaks before `,`, `)`, `<-` and `~`, another statement on the same line after `T(...)`, `C(...)` or a loop, and names such as `x.true` and `end.a` (#613).
- `@bugs` blocks that other macros build without line numbers keep every statement. Every second statement was skipped (#613).

## 0.18.6

### Improvements

- A `BUGSModelDef` now displays as the `@bugs begin ... end` block that defines it, and that block parses back to the same model. It used to display as `BUGSModelDef:` followed by a `quote` block (#597).
- JuliaBUGS now works with AdvancedHMC 0.9, AdvancedMH 0.9 and MCMCChains 8.2 (#601).

### Bug Fixes

- `sample` with `NUTS` or `HMC` now starts from the values given to `compile` or `initialize!`. Unless `initial_params` was passed, it ignored them and started from standard normal draws. Parameters without a given value start from a uniform draw on (-2, 2) in unconstrained space, redrawn until the log density and its gradient are finite. Draws for a fixed seed change as a result (#602, closes #551).
- ForwardDiff now differentiates models where `dmnorm`, `dmt` or `dwish` gets a matrix that depends on the parameters, such as Jaws, on Julia 1.11 and 1.12. These often threw a `PosDefException` (#610, closes #609).
- Mooncake now differentiates the `logpdf` of a `to_distribution` model, which used to throw (#604, closes #603).
- `BUGSExamples.VOLUME_2.biopsies` now has its own initial values, not those of the multivariate Orange Trees example. The reference results of `orange_trees` and `jaws` now match the published ones (#611).

## 0.18.5

### Bug Fixes

- Auto-marginalization no longer overflows the stack on large models. A log density, its gradient, and latent recovery made one nested call for every node, so Cervix, with 10114 nodes, needed `ulimit -s` raised far above the default (#584, closes #558).
- `initialize!` now accepts `Bool` values, so a draw from `rand(model)` can be used to initialize a model with `dbern`. It threw a `MethodError` (closes #593).
- `dhyper(n₁, n₂, m₁)` now uses the documented default `ψ = 1`. The docstrings for `dbetabin`, `dt`, and `dgeom` now give the correct formulas (#590).

## 0.18.4

### Bug Fixes

- `step(x)` now returns 1 at `x = 0`, as BUGS and JAGS define it. It returned 0, so a count tested with `step(n - 1)` missed every `n = 1`. Models whose `step` argument can be exactly zero give different results (#572).
- `rank(v, i)` now returns the number of elements of `v` that are less than or equal to `v[i]`, as BUGS defines it. It returned the `i`-th smallest value, which is what `ranked` does (#581).
- `rank` and `logdet` now work in `@bugs` models. LinearAlgebra exports both names too, so a model that called either one failed to compile (#586).
- `logfact(x)` now accepts non-integer arguments and arguments above 20, which threw (#581).
- `dgev` no longer rejects valid parameters. A check unrelated to the support made the log density `-Inf` for some locations, such as every `μ` in `[0, 0.2]` for `dgev(μ, 1, -0.2)` (#583, closes #582).
- `dgev` with a scale `σ ≤ 0` now gives a log density of `-Inf`, like other invalid parameters, instead of an error that stopped sampling (#586).
- Generated log density no longer changes stored model values or shares its work arrays across calls. Indexed writes preserve floating-point, dual, and `BigFloat` values (#579, closes #560).
- `Gibbs` now throws an `ArgumentError` for a `MetropolisHastings` proposal that is continuous on a discrete variable or discrete on a continuous one, or whose number of coordinates differs from the block's. Such a block was accepted and then never moved the variable, as with `RWMH([Normal(0, 1)])` on a Poisson count (#580).

### Improvements

- A `Gibbs` block that mixes finite discrete variables with other parameters can use `AdvancedMH.MetropolisHastings`; it had to be split so the discrete part could be enumerated. `(mh_sampler, n)` in a sampler map takes `n` Metropolis transitions on a block per sweep (#580).
- `Gibbs` with `AutoMooncake` in `UseGraph` mode prepares each block's gradient once per chain instead of twice per sweep (#580).
- When `Gibbs` rejects a Metropolis-Hastings proposal, it preserves the last accepted count and its integer type. Previously, converting the count to `Float64` could round values above `2^53` (#580).
- Auto-marginalized log densities no longer reserve room for a million cached entries on every evaluation, which cost about 50 MiB a call and hundreds of MiB a ForwardDiff gradient (#571).
- Recovering the marginalized discrete latents of a draw, and each `EnumeratedSampler` step, now sums out the rest of the model once instead of again for every latent. A draw takes milliseconds where it took seconds for the 101 latents of Eye Tracking and up to minutes for the 1929 of Cervix (#573).

## 0.18.3

### Bug Fixes

- `dlogis(μ, τ)` and `ddexp(μ, τ)` now use scale `1 / τ`, and `dpar(a, b)` takes shape `a` then scale `b`, as BUGS defines them. The first two used scale `1 / √τ`, and `dpar` passed its arguments to `Pareto` in the wrong order (#578, closes #575).

## 0.18.2

### Bug Fixes

- Auto-marginalization falls back to `UseGraph()` for multivariate discrete latents such as multinomial counts. Gibbs rejects these variables in blocks that require continuous samplers (#574).

## 0.18.1

### Bug Fixes

- `AutoEnzyme` gives the right gradient in generated mode (#555, closes #549).
  The evaluation environment that the generated log density writes into goes to AbstractPPL as `scratch`, which needs AbstractPPL 0.15.6.
- Initial values with missing entries now draw from the prior, and integer initial values of continuous nodes no longer fail during generated evaluation.
- Generated log density reused values from a previous call when a loop read values written in a later iteration.

## 0.18.0

### Highlights

- Use OpaqueClosures for world-age-safe model evaluation, including models compiled and evaluated in the same function, late AD loading, and package restoration (#541). Mooncake differentiates the ordinary source functions.

### Breaking Changes

- Cached model specializations can retain earlier helper definitions. After redefining a helper or custom primitive, recompile the model and prepare its gradients again; continued evaluation of the old model is unsupported.
- Preparing `BUGSModelWithGradient` during package precompilation now throws an `ArgumentError`. Store the base model and prepare gradients after package loading.
- The serialized representation of `BUGSModelWithGradient` has changed. Recreate gradient wrappers saved by earlier versions rather than loading them directly.
- In a `@bugs` program, `censored` has the BUGS `C()` meaning instead of that of `Distributions.censored`. An observed value exactly on a censoring bound contributes the density there, as in BUGS, rather than the probability mass `Distributions.censored` puts on the bound. `@model` code, and code outside a model, keep the `censored` their module has.

### Bug Fixes

- A censored BUGS observation with a missing value now carries its censored likelihood. `dweib(r, mu)C(c, )` lowers to `censored(dweib(r, mu), c, nothing)`, which was `Distributions.censored` and put a point mass at `c`. A missing value started there about half the time, which is minus infinity in unconstrained space, so the sampler froze. It also counted as a generated quantity, because nothing observed depends on it, and was left out of the log density altogether. `censored` in a `@bugs` program now keeps the density of the distribution inside the bounds and zero outside, with no mass on the bounds, for continuous and discrete distributions alike, and a censored node always counts toward the log density. Mice's posterior medians now match JAGS.
- `dmnorm`, `dmt`, and `dwish` symmetrize their matrix argument before factorizing it. A precision matrix computed from parameters, such as the inverse of one under ForwardDiff, can come out a rounding error from symmetric, and was rejected as not Hermitian although it is positive definite. Jaws and the multivariate Orange Trees now sample.
- A point whose precision or scale matrix is not positive definite has log density `-Inf` instead of raising `PosDefException`, as a point outside the support already did, so a sampler rejects it and moves on. The gradient rejects such a point only where the density is not finite too, so a failure that only differentiation produces is still reported. Birats, whose NUTS step-size search overflowed into such a point, now converges.

## 0.17.1

### Bug Fixes

- `chain_type = VNChain` works with DynamicPPL loaded (#536). The generic `bundle_samples` is the more specific in the model argument and FlexiChains's DynamicPPL extension is the more specific in `chain_type`, so with both loaded neither won and sampling any model into a `FlexiChain` raised an ambiguous-method error. Every sampler was affected, and so was every session using JuliaBUGS alongside Turing, which loads DynamicPPL. The tests now load DynamicPPL, which is the condition that triggers it.

## 0.17.0

### Highlights

- **`sample` takes the compiled model directly** (#529). `sample(rng, model, sampler, N; adtype=AutoMooncake())` builds the gradient wrapper internally, and gradient-free samplers work on the bare model without it. The manual `BUGSModelWithGradient(model, adtype)` path still works, and ensemble sampling (`MCMCSerial`, `MCMCThreads`) takes the same keyword.

- **Models compiled and sampled inside one function work** (#529). `compile` creates node functions at runtime, so sampling now runs in one latest-world call and no longer hits world-age errors when a model is built and sampled in the same function.

- **Gibbs blocks target their full conditionals** (#532). Every block update sees the latest values of all other blocks, and AdvancedMH, AdvancedHMC, and SliceSampling kernels are retargeted after each block update.

- **`EnumeratedSampler`** (#532) draws finite discrete Gibbs blocks exactly from their enumerated full conditional. The README walks through a three-component Gaussian mixture, `EnumeratedSampler` for the allocations and a random-walk kernel for the component parameters, in both `@model` and WinBUGS syntax.

- **One output-conversion path for all samplers** (#532). MCMCChains and FlexiChains outputs are built through the shared conversion, and sampler-owned formats keep their raw transitions.

### Breaking Changes

- `IndependentMH` has been removed (#532). It used an incomplete independence-proposal acceptance ratio and mixed constrained proposals with transformed target densities. Use `AdvancedMH.RWMH` or `AdvancedMH.StaticMH` instead. AdvancedMH is now a direct dependency, available as `JuliaBUGS.AdvancedMH`.

## 0.16.1

### Bug Fixes

- BUGS programs using truncation or censoring, `x ~ dnorm(0, 1)T(0, )` or `C(, c)`, compile out of the box. The string parser rewrites these to `truncated(...)` / `censored(...)`, which were missing from the default function allowlist, so `compile` rejected them unless the user registered both with `@bugs_primitive` first.
- `dweib(a, b)` follows the BUGS parameterization, density `a b x^(a-1) exp(-b x^a)`, i.e. `Weibull(a, b^(-1/a))`. It previously built `Weibull(a, 1/b)`, which agrees only when `a = 1`. Posteriors of models with a Weibull likelihood and shape other than one (Mice, Kidney) change accordingly.
- `x ~ dt(μ, τ, ν)` with a non-standard location or scale compiles without initial values: `TDistShiftedScaled` now implements `rand`, `minimum`, and `maximum`, which model construction and the unconstraining transform need.

## 0.16.0

### Highlights

- **`ParamsWithStats` is the default output.** `sample` without a `chain_type` returns one [`AbstractMCMC.ParamsWithStats`](https://turinglang.org/AbstractMCMC.jl/stable/callbacks/#ParamsWithStats) per draw instead of raw sampler transitions, one vector per chain with the parallel samplers. Params are keyed by `VarName`, so array variables stay whole and values keep their types (an `Int`-valued discrete latent stays an `Int`). Stats are what the sampler reported. Convert with `AbstractMCMC.from_samples(Chains, reshape(draws, :, 1))` or the same with `VNChain`. See the *Sampling Output Formats* page.

- **`rand([rng,] model)`** draws from the prior and returns the evaluation environment, an instance of `of(model)`. Observed variables keep their data values. Each draw owns all of its arrays, and a `BUGSModelWithGradient` draws from the model it wraps.

- **One method per sampler.** `JuliaBUGS.transition_params_and_stats(model, sampler, transition)` unpacks one transition into a `(params, stats)` pair, and all output formats plus the callback view are built from it.

- **Callbacks name variables for every sampler.** With HMC, MH and slice they used to give unnamed `θ[i]` in unconstrained space. Samplers JuliaBUGS has no method for keep AbstractMCMC's generic extraction.

- **Gibbs and IndependentMH chains carry `lp`.** `internals` was empty before.

- **MALA columns are named after the model** instead of `param_1`.

### Improvements

- Reconstructed generated quantities and marginalized latents are reproducible from the sampling seed, with an independent stream per chain.
- AdvancedMH draws report `accepted` alongside `lp`.

### Breaking Changes

- Sampling without a `chain_type` returns `Vector{ParamsWithStats}` instead of raw sampler transitions. Samplers without a `transition_params_and_stats` method still return their raw transitions.
- Callback params are keyed by `VarName` in an `OrderedDict`, not a `Symbol`-keyed `NamedTuple`. `pws.params.mu` becomes `pws.params[@varname(mu)]`. Array values are copied.
- A statistic a draw did not report is absent, not padded. In `VNChain` it is `missing` instead of `NaN`, keeping the sampler's element type. `Chains` still fills `NaN`.
- Gibbs and IndependentMH chains have one extra column, `lp`.
- `gen_chains` takes one `NamedTuple` per draw: `gen_chains(chain_type, model, samples, draw_stats)`.
- A sampler package with its own `Chains` `bundle_samples` but no `transition_params_and_stats` now errors, naming the method to implement.
- `JuliaBUGSAdvancedHMCExt` and `JuliaBUGSAdvancedMHExt` are triggered by their sampler package alone. `gibbs_internal` for HMC and MH no longer needs `MCMCChains` loaded.

## 0.15.0

### Highlights

- **Generated quantities (#501).** Every node now carries an explicit `VariableType`: `Observation`, `ModelParameter`, `TransformedParameter`, `GeneratedQuantity`, or `FixedParameter`. A *generated quantity* is an unobserved node (stochastic or deterministic) with no observed descendants, so it lies outside the log-density target. Generated quantities are excluded from the log density in all three evaluation modes (`UseGraph`, `UseGeneratedLogDensityFunction`, `UseAutoMarginalization`) and recovered after sampling by forward simulation instead of being sampled by MCMC. Under auto-marginalization, a generated quantity that depends on a marginalized discrete latent first recovers that latent from its conditional posterior `p(z | θ, y)`. `gen_chains` applies this automatically, so reported generated quantities are genuine posterior(-predictive) draws.

- **AbstractPPL `fix`/`unfix`.** `BUGSModel` now implements `AbstractPPL.fix` and `AbstractPPL.unfix`. Fixed stochastic variables are interventions: descendants see the fixed value, but the fixed variable's distribution is not scored and the variable is removed from the parameter vector. This is supported in graph, generated log-density, and auto-marginalized evaluation modes.

- **New functions**, exported from the `JuliaBUGS.Model` submodule (like the existing `parameters`), so reachable as `JuliaBUGS.model_parameters` rather than via `using JuliaBUGS`: `model_parameters`, `generated_quantities`, `fixed_parameters`, `variable_type`, and the `VariableType` enum with its instances. `forward_sample_generated_quantities!!` is unexported, available as `JuliaBUGS.Model.forward_sample_generated_quantities!!`.

- **FlexiChains support** (#483): Sampling can now collect results into a [`FlexiChains.FlexiChain{VarName}`](https://github.com/penelopeysm/FlexiChains.jl) by passing `chain_type=VNChain` (after `using FlexiChains`). Chains are keyed by `VarName`, so array-valued variables are stored whole instead of being flattened into scalar columns, and sampler statistics are stored as `FlexiChains.Extra` entries. This is the chain format the rest of the TuringLang ecosystem is moving to (Turing 0.45 uses it by default); the docs now use it in examples. `MCMCChains` remains fully supported via `chain_type=MCMCChains.Chains`, and a `FlexiChain` can be converted with `MCMCChains.Chains(chain)`.

- **Slice sampling** ([SliceSampling.jl](https://github.com/TuringLang/SliceSampling.jl)): slice samplers can now sample `BUGSModel`s once `using SliceSampling`. They work standalone — pass a sampler such as `SliceSteppingOut` directly to `AbstractMCMC.sample` — and as component samplers inside `JuliaBUGS.Gibbs` (in the `sampler_map`), where each single-site conditional is univariate. Being derivative-free, they need no AD backend. Both `MCMCChains` (`chain_type=Chains`) and `FlexiChains` (`chain_type=VNChain`) outputs are supported, with sampler statistics (`lp`, `num_proposals`) recorded. Shipped as three package extensions mirroring the existing HMC/MH split. See the *Slice Sampling* page in the docs.

- **Callable `@bugs` (#383).** `@bugs` and `@bugs"..."` now return a callable `BUGSModelDef` instead of a bare `Expr`, so a model builds in one step — `model = (@bugs begin … end)(data)` — mirroring `@model`. This is primarily a **syntax/ergonomics change**: `compile` still accepts the wrapper (and raw `Expr`s), so existing `compile(@bugs(...), data)` code, serialization, and source generation keep working unchanged, and the underlying AST stays available via the `.model_def` field. It makes `compile` an implementation detail rather than a required step. The callable also takes an optional second positional argument of initial parameter values — `model_def(data, inits)`, mirroring `compile(model_def, data, initial_params)` — so supplying starting values (for instance when random draws from vague priors would be out of support) needs no `compile` call either.

### Breaking Changes

- Unobserved stochastic nodes with **no observed descendants** (e.g. posterior-predictive draws, or priors unused by any likelihood) are now generated quantities: excluded from `model_parameters`, the parameter vector, and `LogDensityProblems.dimension`, and forward-sampled in post-processing instead of sampled by MCMC/Gibbs. The joint distribution is unchanged.
- `parameters(model)` (all unobserved stochastic nodes) and `model_parameters(model)` (the MCMC target) can now differ, and `dimension` follows `model_parameters`. Use `LogDensityProblems.dimension(model)` (or `length(model_parameters(model))`) where you previously relied on `length(parameters(model))` as the parameter-vector length.
- `Gibbs` sampler maps that reference a reclassified variable now error, since it is no longer in `model_parameters`.
- The return type of `@bugs` / `@bugs"..."` changed from `Expr` to `BUGSModelDef` (#383). This is a low-impact, largely syntactic change (see the *Callable `@bugs`* highlight): the usual `compile(@bugs(...), data)` path, serialization, and source generation are unaffected. Only code that introspected the macro result *as* an `Expr` (e.g. `(@bugs ...).args`) must switch to the `.model_def` field.

## 0.14.1

### Highlights

- **`to_distribution(model::BUGSModel)`** (#459, closes #27): Wrap a compiled BUGS model as a `Distributions.Distribution` with variate type `NamedTupleVariate{names}`, where `names` are the unique parameter symbols. `rand` performs ancestral sampling and returns a `NamedTuple`; `logpdf` evaluates the joint log density in the original (constrained) parameter space at the supplied `NamedTuple`. This makes BUGS models composable inside other PPLs that consume `Distribution` objects.

- **`of` type system moved to AbstractPPL.** The `of`/`@of` type-specification system now lives in [AbstractPPL](https://github.com/TuringLang/AbstractPPL.jl/pull/168) and is re-exported from JuliaBUGS. The public API is unchanged — `of`, `@of`, and the `of(::BUGSModel)` convenience method continue to work as before — so this is a non-breaking change. JuliaBUGS now requires `AbstractPPL ≥ 0.15.3`.

### Improvements

- Widened dependency compat bounds (#471): `Distributions = "0.25.117"`, `LogExpFunctions = "0.3, 1.0"`, and `OrderedCollections = "1, 2.0"`.

### Internal

- Replaced CompatHelper with Dependabot for dependency updates (#463) and bumped CI GitHub Actions versions.

## 0.14.0

### Highlights

- **Native AbstractPPL evaluator API for gradients** (#454, closes #449): `BUGSModelWithGradient` now prepares and computes gradients through `AbstractPPL.prepare` and `AbstractPPL.value_and_gradient!!` instead of calling `DifferentiationInterface` directly. This lets JuliaBUGS use AbstractPPL's native Mooncake extension.

- **Mooncake-first.** `AutoMooncake()` is now the recommended AD backend and works with all three evaluation modes: `UseGraph()`, `UseGeneratedLogDensityFunction()`, and `UseAutoMarginalization()`. Docs and the main tutorial default to it.

### Breaking Changes

- **`DifferentiationInterface` is no longer a JuliaBUGS dependency.** Users of DI-backed backends like `AutoReverseDiff` and `AutoForwardDiff` must now load `DifferentiationInterface` themselves alongside the concrete AD package, for example `using ADTypes, DifferentiationInterface, ReverseDiff`. For Mooncake, just `using ADTypes, Mooncake` is enough. For distributed sampling, the same packages must be loaded on every worker.

- **AbstractPPL compat bumped to `0.15`** for the new evaluator API.

- **`BUGSModelWithGradient.prep` field type changed** from a DifferentiationInterface prep object to an `AbstractPPL.Evaluators.Prepared`. Code that reaches into `.prep` directly needs to be updated.

### Improvements

- `smart_copy_evaluation_env` now preserves the `NamedTuple` type of `evaluation_env` and only deep-copies mutable fields, which fixes Mooncake reverse mode on the graph evaluator.
- `AutoMooncakeForward()` is auto-routed to `UseGeneratedLogDensityFunction()` mode when source generation is possible; a clear `ArgumentError` is raised otherwise.
- `Bijectors 0.16` is now allowed in compat.

## 0.13.0

### Breaking Changes

- Bumped AbstractPPL compat to `0.14` (#422).

## 0.12.3

- Fix serialization for `BUGSModel` and add round-trip tests (#435)
- `MetaGraphsNext` 0.8 is now allowed in compat (#425)

## 0.12.2

- Catch `DomainError` in `LogDensityProblems.logdensity` to prevent HMC crashes from leapfrog integration (#434)
- Fix math and inline LaTeX rendering on docs pages (#430)

## 0.12.1

- Added support for `AbstractMCMC.mcmc_callbacks`, including `TensorBoardLogger.jl` (#423). See the [callbacks docs](https://turinglang.org/AbstractMCMC.jl/stable/callbacks/#TensorBoard-Logging).

## 0.12.0

### Highlights

- **DifferentiationInterface.jl integration** (#397): Use `adtype` parameter in `compile()` to enable gradient-based inference via [ADTypes.jl](https://github.com/SciML/ADTypes.jl).
  - Example: `model = compile(model_def, data; adtype=AutoReverseDiff())`
  - Supports `AutoReverseDiff`, `AutoForwardDiff`, `AutoMooncake`

- **Auto-marginalization for discrete parameters** (#385): Automatically marginalize discrete latent variables to enable gradient-based inference on models with discrete parameters.
  - Example: `model = set_evaluation_mode(settrans(compile(model_def, data), true), UseAutoMarginalization())`
  - Supports models where discrete parameters have finite support (e.g., `Categorical`, `Bernoulli`)

- **On-demand log density function generation** (#416): Log density functions are now generated on-demand when `set_evaluation_mode(model, UseGeneratedLogDensityFunction())` is called, rather than at compile time. All models start with `UseGraph()` mode.

### Breaking Changes

- `LogDensityProblemsAD.ADgradient` is no longer supported. Use `compile(...; adtype=...)` or `BUGSModelWithGradient(model, adtype)` instead.
- The `skip_source_generation` parameter has been removed from `compile()` and `BUGSModel()`.

### Improvements

- Expanded support for generated log density functions via dependence vectors (#390)
- Julia 1.12 compatibility improvements (#404)

## 0.11.0

### Breaking Changes

- **Simplified sampling API** (#406): Replaced `sample_all` and `respect_observed` kwargs with `sample_observed` in `AbstractPPL.evaluate!!`.
  - Default behavior unchanged (samples latents, keeps observed fixed)
  - `sample_all=true, respect_observed=false` → `sample_observed=true`
  - Other uses → remove (now default)

## 0.10.5

- Add `respect_observed` kwarg to `evaluate_with_rng!!` to control whether observed values are resampled (#405)

## 0.10.4

- Add `skip_source_generation` option to `compile()` for serialization compatibility (#403)

## 0.10.2

- Fast conditioning API (#394): Add `regenerate_log_density=false` option to `condition()` for hot loops
  - New `set_observed_values!` for in-place value updates
  - New `regenerate_log_density_function` for explicit regeneration
- R interface via `rjuliabugs` package (#389)

## 0.10.1

Expose docs for changes in [v0.10.0](https://github.com/TuringLang/JuliaBUGS.jl/releases/tag/JuliaBUGS-v0.10.0)

## 0.10

This is a major overhaul since v0.9.0. It introduces a faster evaluation mode, a refactored Gibbs sampler API, a new conditioning workflow, and a Turing-like modeling macro along with an ergonomic type system for model parameters.

### Highlights

- New evaluation mode: generated log-density function
  - Add `UseGeneratedLogDensityFunction()` and `UseGraph()` evaluation modes; switch with `set_evaluation_mode(model, mode)`. Falls back to graph traversal when generation isn’t available.
  - Works in transformed (unconstrained) space only; call `settrans(model, true)` before enabling. If the model is untransformed, enabling the generated mode throws a helpful error.
  - Supported AD backends: Mooncake and Enzyme only, because the generated function mutates; other AD backends are not compatible with this mode for now.
  - Brings significant speedups on supported models; fixes cover conditioned models and discrete evaluation paths.
  - Related: #278, #276, #289, #279, #315, #318, #314.

- Refactored Gibbs sampler and samplers API
  - New `Gibbs` API supports mapping variable groups to samplers via `OrderedDict`, with automatic expansion of subsuming variables (e.g., `@varname(x)` covers `x[i]`).
  - Gradient-based samplers now require an explicit AD backend passed as a tuple `(sampler, ad_backend)` (from ADTypes); the previous default wrapper approach was removed.
  - `MHFromPrior` was renamed/replaced by a clearer `IndependentMH` single-site sampler; supports standalone use and within Gibbs via `gibbs_internal`.
  - Uses `AbstractMCMC.setparams!!` to keep stateful samplers in sync during Gibbs updates; includes multi-threaded sampling tests.
  - Related: #320, #329, #330, #332.

- Conditioning API overhaul (no subgraph creation)
  - `condition(model, ...)` now marks variables as observed in the same graph instead of creating a subgraph, and updates parameter sets accordingly. New `decondition` restores parameters and observation status.
  - Accepts `Dict{VarName,Any}`, `Vector{VarName}` (uses current values), or a `NamedTuple` for simple names; handles subsumption (e.g., `x` covers all `x[i]`) with diagnostics.
  - Related: #309, #314, #318, #313.

- New modeling APIs: `@model` macro and `of` types
  - `@model` macro creates a model-generating function from a function definition. The first argument destructures stochastic parameters `(; ...)` and may carry an `of` type annotation to validate structure and shapes.
  - `of` and `@of` define type-level parameter specs with bounds, symbolic dimensions, and constants (e.g., `@of(n=of(Int; constant=true), data=of(Array, n, 2))`). These integrate with `@model` and provide helpers like `zero(T)` and instance construction `T(; kwargs...)`.
  - Related: #291, #331.

### Breaking changes

- Gradient samplers must specify AD backend explicitly
  - Pass `(HMC(...), AutoForwardDiff())`, `(NUTS(...), AutoReverseDiff())`, or another `ADTypes` backend in the Gibbs map. The old default AD wrapper pattern was removed. (#330)

- Renamed/updated MH sampler
  - Replace `MHFromPrior()` with `IndependentMH()`. Update Gibbs sampler maps accordingly. (#329)

- Conditioning semantics and API
  - `condition` no longer constructs a subgraph; it mutates observation flags within a copy of the graph and returns a new `BUGSModel`. Use `decondition(model)` (or with specific variables) to restore. (#309, #314, #318)

- Primitive registration macro rename
  - The macro to register custom callables for `@bugs` is now `@bugs_primitive` (replacing the old name in code). Adjust any usage accordingly.

### New features

- Generated evaluation mode: `UseGeneratedLogDensityFunction()` with `set_evaluation_mode(model, ...)` and `settrans(model, ...)` guards. (#278, #315, #318)
- Turing-like `@model` macro that builds a compiled `BUGSModel` function; supports `of` type annotations on the destructured parameter arg. (#291)
- `of`/`@of` type system for parameter specs with constants, bounds, symbolic dims, and convenient constructors/utilities. (#331)
- `IndependentMH` sampler usable standalone or within Gibbs. (#329)
- `decondition(model[, vars])` to reverse conditioning. (#314)

### Improvements and fixes

- Model and evaluation
  - Fix and refine generated log-density for conditioned models; recursive handling of discrete computations; parameter sorting now includes only true model parameters. (#292, #289, #315, #318)
  - Refactor model internals into a `Model` module and move `logdensityproblems` integration there. (#306, #313)
  - Light refactors to `BUGSModel` and evaluation utilities. (#310, #314)

- Graphs and utilities
  - Improve `graphs.jl`; remove legacy graph code; clarify imports and macro names. (#304, #323, #354)

- Examples and docs
  - Add BUGSExamples Volume 3; update several example models and inter-op examples; README updates; clarify `dmnorm` usage notes. (#284, #277, #249, #369, #280)

- Test, CI, and infra
  - Restructure tests; enable experimental tests; add `test_args` support; improve coverage and docs workflows; new folder layout. (#317, #365, #348, #295, #372, #373, #368)

- Compatibility
  - Bump compat: AbstractPPL 0.11; AdvancedHMC [weakdeps] 0.7; JuliaSyntax 1; assorted package compat and Project.toml updates. (#282, #283, #287, #366, #367)

Usage notes and migration tips

- Enabling the generated evaluation mode
  ```julia
  model = compile(@bugs begin
      # ...
  end, data)
  model = settrans(model, true)  # generated mode requires transformed space
  model = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
  # falls back to UseGraph() automatically if generation isn’t supported
  ```

- Gibbs with explicit AD backends for gradient samplers
  ```julia
  using ADTypes: AutoForwardDiff, AutoReverseDiff
  sampler_map = OrderedDict(
      @varname(μ) => (HMC(0.01, 10), AutoReverseDiff()),
      @varname(σ) => (NUTS(0.65), AutoForwardDiff()),
      @varname(k) => IndependentMH(),  # discrete or non-gradient
  )
  gibbs = Gibbs(model, sampler_map)
  ```

- Conditioning and deconditioning
  ```julia
  using JuliaBUGS.Model: condition, decondition
  m1 = condition(model, Dict(@varname(x[1]) => 1.0, @varname(x[2]) => 2.0))
  m2 = decondition(m1)  # restore to the unconditioned parameterization
  ```

- Defining models with `@model` and `of`
  ```julia
  RegressionParams = @of(
      y     = of(Array, 100),         # observed
      beta  = of(Array, 3),           # parameter
      sigma = of(Real, 0, nothing),   # parameter with lower bound
  )

  @model function regression((; y, beta, sigma)::RegressionParams, X, N)
      for i in 1:N
          mu[i] = X[i, :] ⋅ beta
          y[i] ~ dnorm(mu[i], sigma)
      end
      beta ~ dnorm(0, 0.001)
      sigma ~ dgamma(0.001, 0.001)
  end

  model = regression((; y = y_obs), X, N)
  ```

### Additional notes

- DoodleBUGS project (not part of this release): Substantial progress (Phase 1, code generation, data input, nested plates, exports, state persistence) and workflow isolation landed in this repo. These changes are present but out of scope for 0.10 and will be kept under a dedicated subfolder. See #339, #347, #357, #340, #341.

Thanks to everyone who contributed issues, PRs, reviews, and ideas across this cycle!
