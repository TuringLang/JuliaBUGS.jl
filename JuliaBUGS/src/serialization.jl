using Serialization

# Serialize BUGSModel by writing minimal reconstruction state only.
function Serialization.serialize(s::Serialization.AbstractSerializer, model::BUGSModel)
    if !isnothing(model.base_model)
        throw(ArgumentError("Conditioned model can't be serialized."))
    end

    Serialization.writetag(s.io, Serialization.OBJECT_TAG)
    # Write unparameterized type to avoid embedding typeOf(model)
    Serialization.serialize(s, BUGSModel)

    # A plan can inherit a different topological order from source generation.
    # Keep that layout across reloads without serializing any executable code.
    mode = model.evaluation_mode
    plan_order = nothing
    if mode isa UseGraphPlan
        mode = UseGraphPlan()
        nodes = model.graph_evaluation_data.sorted_nodes
        if nodes != [label_for(model.g, i) for i in topological_sort(model.g)]
            plan_order = nodes
        end
    end

    # Serialize minimal state; skip generated functions and caches
    Serialization.serialize(
        s,
        (
            transformed=model.transformed,
            model_def=model.model_def,
            data=model.data,
            evaluation_env=model.evaluation_env,
            evaluation_mode=mode,
            fixed_parameters=fixed_parameters(model),
            plan_order=plan_order,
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
    # compile takes observations from data. The saved environment may also
    # include updates made later with set_observed_values!.
    model = BUGSModel(
        model; transformed=state.transformed, evaluation_env=state.evaluation_env
    )
    fixed = get(state, :fixed_parameters, VarName[])
    if !isempty(fixed)
        model = AbstractPPL.fix(model, fixed)
    end

    if !isnothing(get(state, :plan_order, nothing))
        gd = Model.GraphEvaluationData(
            model.g, state.plan_order; fixed_parameters=Set(fixed)
        )
        model = BUGSModel(model; graph_evaluation_data=gd)
    end

    # Restore the original evaluation mode.
    try
        model = JuliaBUGS.Model.set_evaluation_mode(model, state.evaluation_mode)
    catch err
        @warn "Failed to restore evaluation mode" exception = (err, catch_backtrace())
    end

    return model
end
