using Serialization

# Serialize BUGSModel by writing minimal reconstruction state only.
function Serialization.serialize(s::Serialization.AbstractSerializer, model::BUGSModel)
    if !isnothing(model.base_model)
        throw(ArgumentError("Conditioned model can't be serialized."))
    end

    Serialization.writetag(s.io, Serialization.OBJECT_TAG)
    # Write unparameterized type to avoid embedding typeOf(model)
    Serialization.serialize(s, BUGSModel)

    # Serialize minimal state; skip generated functions and caches
    Serialization.serialize(
        s,
        (
            transformed=model.transformed,
            model_def=model.model_def,
            data=model.data,
            evaluation_env=model.evaluation_env,
            given_params=model.given_params,
            evaluation_mode=model.evaluation_mode,
            compile_options=model.compile_options,
        ),
    )
    return nothing
end

# Serialize BUGSModelWithGradient by storing the AD type and base model.
function Serialization.serialize(
    s::Serialization.AbstractSerializer, gw::JuliaBUGS.Model.BUGSModelWithGradient
)
    Serialization.writetag(s.io, Serialization.OBJECT_TAG)
    Serialization.serialize(s, JuliaBUGS.Model.BUGSModelWithGradient)
    # Write separately: a NamedTuple would retain the base model's concrete
    # callable type, which changes when its executable code is reconstructed.
    Serialization.serialize(s, gw.adtype)
    Serialization.serialize(s, gw.base_model)
    return nothing
end

# Deserialize `BUGSModelWithGradient` and rebuild the gradient wrapper locally.
function Serialization.deserialize(
    s::Serialization.AbstractSerializer, ::Type{<:JuliaBUGS.Model.BUGSModelWithGradient}
)
    adtype = Serialization.deserialize(s)
    base_model = Serialization.deserialize(s)
    try
        return JuliaBUGS.Model.BUGSModelWithGradient(base_model, adtype)
    catch err
        @warn "Failed to reconstruct BUGSModelWithGradient" exception = (
            err, catch_backtrace()
        )
        rethrow(err)
    end
end

# Deserialize BUGSModel and regenerate node functions.
function Serialization.deserialize(s::Serialization.AbstractSerializer, ::Type{<:BUGSModel})
    state = Serialization.deserialize(s)

    # Reconstruct the model; compile regenerates process-local node functions.
    options = state.compile_options
    model = compile(
        state.model_def,
        state.data,
        state.evaluation_env;
        skip_validation=options.skip_validation,
        eval_module=options.eval_module,
    )
    # `compile` counts every value in `evaluation_env` as given, which is kept for models
    # saved before `given_params` was recorded.
    model = BUGSModel(model; given_params=get(state, :given_params, model.given_params))
    model = settrans(model, state.transformed)

    # Restore the original evaluation mode.
    try
        model = JuliaBUGS.Model.set_evaluation_mode(model, state.evaluation_mode)
    catch err
        @warn "Failed to restore evaluation mode" exception = (err, catch_backtrace())
    end

    return model
end
