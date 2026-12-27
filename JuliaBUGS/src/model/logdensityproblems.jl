using LogDensityProblems

function _eval_logdensity(model, ::UseGeneratedLogDensityFunction, x)
    return model.log_density_computation_function(model.evaluation_env, x)
end

function _eval_logdensity(model, ::UseGraph, x)
    _, logp = AbstractPPL.evaluate!!(model, x)
    return logp
end

function _eval_logdensity(model, ::UseAutoMarginalization, x)
    _, log_densities = evaluate_with_marginalization_values!!(model, x)
    return log_densities.tempered_logjoint
end

# A point outside the support, or one whose covariance matrix is not positive
# definite, has zero density, and a sampler must be able to reject it rather than stop.
is_impossible_point(e) = e isa DomainError || e isa LinearAlgebra.PosDefException

function LogDensityProblems.logdensity(model::BUGSModel, x::AbstractArray)
    try
        return _eval_logdensity(model, model.evaluation_mode, x)
    catch e
        T = float(eltype(x))
        is_impossible_point(e) && return T(-Inf)
        rethrow(e)
    end
end

function LogDensityProblems.dimension(model::BUGSModel)
    # Auto-marginalization needs the continuous-only filter; other modes can use the
    # precomputed parameter lengths (already accumulated over `model_parameters`).
    if model.evaluation_mode isa UseAutoMarginalization
        param_vars = model.marginalization_cache.continuous_model_parameters
        dim = 0
        if model.transformed
            for vn in param_vars
                dim += model.transformed_var_lengths[vn]
            end
        else
            for vn in param_vars
                dim += model.untransformed_var_lengths[vn]
            end
        end
        return dim
    end
    return if model.transformed
        model.transformed_param_length
    else
        model.untransformed_param_length
    end
end

function LogDensityProblems.capabilities(::AbstractBUGSModel)
    return LogDensityProblems.LogDensityOrder{0}()
end

"""
    BUGSModelWithGradient{AD,P,M}

Wrap a `BUGSModel` with AD capabilities for gradient-based inference.

Implements `LogDensityProblems.logdensity` and `LogDensityProblems.logdensity_and_gradient`.

# Fields
- `adtype::AD`: AD backend (e.g., `AutoMooncake()`)
- `prep::P`: Prepared AD evaluator from AbstractPPL
- `base_model::M`: The underlying `BUGSModel`

See also [`compile`](@ref).
"""
struct BUGSModelWithGradient{AD<:ADTypes.AbstractADType,P,M<:BUGSModel}
    adtype::AD
    prep::P
    base_model::M
end

"""
    BUGSModelWithGradient(model::BUGSModel, adtype::ADTypes.AbstractADType)

Construct a gradient-enabled model wrapper from a BUGSModel and an AD backend.
For Mooncake-backed AD, load `Mooncake` before constructing the wrapper. For
DifferentiationInterface-backed AD backends like `AutoReverseDiff()` and
`AutoForwardDiff()`, load `DifferentiationInterface` and the concrete backend
package before constructing the wrapper.

# AD Backend Compatibility

Different AD backends have different compatibility with evaluation modes:

- **`UseGeneratedLogDensityFunction`**: Only compatible with mutation-supporting backends
  like `AutoMooncake`, `AutoMooncakeForward`, and `AutoEnzyme`. The generated functions
  mutate arrays in-place.
- **`UseGraph`**: Compatible with `AutoMooncake`, `AutoReverseDiff`,
  `AutoForwardDiff`, and other backends that can handle the graph evaluator.
  `AutoMooncakeForward` is routed to `UseGeneratedLogDensityFunction`.
- **`UseGraphPlan`**: Supports `AutoMooncake` and `AutoMooncakeForward`.
  Other backends use the ordinary graph evaluator.
- **`UseAutoMarginalization`**: Compatible with graph-capable AD backends like
  `AutoMooncake`, `AutoReverseDiff`, and `AutoForwardDiff`. `AutoMooncakeForward`
  is not supported for this graph-based mode.

If an incompatible combination is detected, JuliaBUGS switches to a compatible
evaluation mode when possible.

# Example
```julia
model = compile(model_def, data)

using ADTypes, Mooncake
grad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoMooncake(; config=nothing))
```
"""
function BUGSModelWithGradient(model::BUGSModel, adtype::ADTypes.AbstractADType)
    if ccall(:jl_generating_output, Cint, ()) == 1
        throw(
            ArgumentError(
                "Prepare BUGSModelWithGradient after package loading; AD caches cannot be stored in a package image. " *
                "Store the base BUGSModel during precompilation instead.",
            ),
        )
    end
    x = getparams(model)
    _require_ad_integration(adtype, x)

    # Check AD backend compatibility with evaluation mode
    model = _check_ad_compatibility(model, adtype)

    prep = JuliaBUGS._prepare_opaque_gradient(adtype, model, x)
    return BUGSModelWithGradient(adtype, prep, model)
end

function _require_ad_integration(adtype::ADTypes.AbstractADType, x::AbstractVector)
    applicable(AbstractPPL.prepare, adtype, _logdensity_for_gradient, x) && return nothing
    if _is_mooncake(adtype)
        requirement = "Mooncake"
    else
        requirement = "DifferentiationInterface and the package implementing the backend"
    end
    throw(
        ArgumentError(
            "No gradient implementation is loaded for $(typeof(adtype)). " *
            "Load $requirement before constructing a `BUGSModelWithGradient`.",
        ),
    )
end

function _is_mooncake(adtype::ADTypes.AbstractADType)
    return adtype isa Union{ADTypes.AutoMooncake,ADTypes.AutoMooncakeForward}
end

function _is_mooncake_forward(adtype::ADTypes.AbstractADType)
    return adtype isa ADTypes.AutoMooncakeForward
end

# Whether the AD backend can differentiate through code that mutates arrays
# in-place, which is what `UseGeneratedLogDensityFunction` requires.
function _supports_mutation(adtype::ADTypes.AbstractADType)
    return _is_mooncake(adtype) || adtype isa ADTypes.AutoEnzyme
end

function _check_ad_compatibility(model::BUGSModel, adtype::ADTypes.AbstractADType)
    if model.evaluation_mode isa UseGraphPlan && !_is_mooncake(adtype)
        @warn "UseGraphPlan supports Mooncake for AD. Switching to UseGraph for $(typeof(adtype))." maxlog =
            1
        return set_evaluation_mode(model, UseGraph())
    elseif model.evaluation_mode isa UseGeneratedLogDensityFunction &&
        !_supports_mutation(adtype)
        @warn "AD backend $(typeof(adtype)) does not support mutation required by " *
            "UseGeneratedLogDensityFunction mode. Switching to UseGraph mode." maxlog = 1
        return set_evaluation_mode(model, UseGraph())
    elseif model.evaluation_mode isa UseGraph && _is_mooncake_forward(adtype)
        model = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
        if !(model.evaluation_mode isa UseGeneratedLogDensityFunction)
            throw(
                ArgumentError(
                    "JuliaBUGS could not generate a log-density function for $(typeof(adtype)) " *
                    "on this model. Try selecting UseGraphPlan() before preparing the gradient.",
                ),
            )
        end
    elseif model.evaluation_mode isa UseAutoMarginalization && _is_mooncake_forward(adtype)
        throw(
            ArgumentError(
                "AD backend $(typeof(adtype)) does not support UseAutoMarginalization mode. " *
                "Use AutoMooncake/AutoForwardDiff/AutoReverseDiff for auto-marginalized " *
                "models, or switch to UseGeneratedLogDensityFunction mode if marginalization " *
                "is not required.",
            ),
        )
    end
    return model
end

# Forward base BUGSModel interface
function LogDensityProblems.logdensity(model::BUGSModelWithGradient, x::AbstractVector)
    return LogDensityProblems.logdensity(model.base_model, x)
end

Base.rand(rng::Random.AbstractRNG, model::BUGSModelWithGradient) =
    rand(rng, model.base_model)
Base.rand(model::BUGSModelWithGradient) = rand(model.base_model)
function Base.rand(rng::Random.AbstractRNG, model::BUGSModelWithGradient, n::Integer)
    return rand(rng, model.base_model, n)
end
Base.rand(model::BUGSModelWithGradient, n::Integer) = rand(model.base_model, n)

function LogDensityProblems.dimension(model::BUGSModelWithGradient)
    return LogDensityProblems.dimension(model.base_model)
end

function LogDensityProblems.capabilities(::Type{<:BUGSModelWithGradient})
    return LogDensityProblems.LogDensityOrder{1}()  # Gradient available
end

"""
    _logdensity_for_gradient(x, model)

Target function for gradient computation via AbstractPPL's prepared AD evaluator API.
The parameter vector `x` comes first (the argument to differentiate w.r.t.),
and the model is passed as a constant context (not differentiated).
"""
function _logdensity_for_gradient(x::AbstractVector, model::BUGSModel)
    return _eval_logdensity(model, model.evaluation_mode, x)
end

# The generated function reads the evaluation environment and owns its work arrays.
struct _GeneratedLogDensity{F}
    f::F
end

(g::_GeneratedLogDensity)(x, env) = g.f(env, x)

# Whether a preparation reads `evaluation_env` at each call instead of capturing it, so
# that it stays valid for a model whose environment holds new values of the same types.
# Preparing, calling, and reusing a preparation must all agree on this.
function _prep_takes_evaluation_env(adtype::ADTypes.AbstractADType, model::BUGSModel)
    return adtype isa ADTypes.AutoMooncake && model.evaluation_mode isa UseGraph
end

function _prepare_logdensity_gradient(
    adtype::ADTypes.AbstractADType, model::BUGSModel, x::AbstractVector
)
    if model.evaluation_mode isa UseGraphPlan
        return _prepare_plan_gradient(adtype, model, model.evaluation_mode.plan, x)
    elseif model.evaluation_mode isa UseGeneratedLogDensityFunction
        problem = _GeneratedLogDensity(model.log_density_computation_function)
        return AbstractPPL.prepare(adtype, problem, x; context=(model.evaluation_env,))
    elseif _prep_takes_evaluation_env(adtype, model)
        # The graph stays fixed in a Gibbs block, but the other blocks change its inputs.
        # Passing them straight to evaluation keeps the model's constructor out of AD.
        problem = function (q, env)
            _, log_densities = evaluate_with_values!!(
                model, q, env; transformed=model.transformed
            )
            return log_densities.tempered_logjoint
        end
        return AbstractPPL.prepare(adtype, problem, x; context=(model.evaluation_env,))
    elseif adtype isa ADTypes.AutoMooncake
        # Mooncake's forward-mode path currently treats AbstractPPL context
        # arguments as AD inputs, but reverse mode can capture the model here so
        # only `x` is differentiated.
        return AbstractPPL.prepare(adtype, x -> _logdensity_for_gradient(x, model), x)
    end
    return AbstractPPL.prepare(adtype, _logdensity_for_gradient, x; context=(model,))
end

"""
    LogDensityProblems.logdensity_and_gradient(model::BUGSModelWithGradient, x)

Compute log density and its gradient using AbstractPPL's prepared AD evaluator API.
The gradient is copied out of the `value_and_gradient!!` cache before returning.
"""
function LogDensityProblems.logdensity_and_gradient(
    model::BUGSModelWithGradient, x::AbstractVector
)
    try
        base = model.base_model
        logp, grad = if _prep_takes_evaluation_env(model.adtype, base)
            AbstractPPL.value_and_gradient!!(model.prep, x; context=(base.evaluation_env,))
        else
            AbstractPPL.value_and_gradient!!(model.prep, x)
        end
        return (logp, copy(grad))
    catch e
        T = float(eltype(x))
        e isa DomainError && return (T(-Inf), fill(T(NaN), length(x)))
        # Differentiating can leave a matrix a rounding error from symmetric where the
        # value itself is fine, so a failed factorization rejects the point only if the
        # density there is not finite either, and is otherwise reported.
        if e isa LinearAlgebra.PosDefException &&
            !isfinite(LogDensityProblems.logdensity(model.base_model, x))
            return (T(-Inf), fill(T(NaN), length(x)))
        end
        rethrow(e)
    end
end
