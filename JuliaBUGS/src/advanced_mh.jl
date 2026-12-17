function gibbs_internal(
    rng::Random.AbstractRNG,
    model::Model.BUGSModelLike,
    sampler::AdvancedMH.MHSampler,
    state=nothing;
    steps=1,
)
    cond_model = Model.base_bugs_model(model)
    logdensitymodel = AbstractMCMC.LogDensityModel(model)
    transition, state = _step_gibbs_component_after_initialization(
        rng, logdensitymodel, sampler, state; initial_params=getparams(cond_model)
    )
    any_accepted = transition.accepted
    for _ in 2:steps
        transition, state = AbstractMCMC.step(rng, logdensitymodel, sampler, state)
        any_accepted |= transition.accepted
    end

    # Until the first acceptance, MH holds the Float64 vector from getparams, which
    # may have rounded integer counts. Later rejections retain the last accepted params.
    if !any_accepted
        env = Model.smart_copy_evaluation_env(
            cond_model.evaluation_env, cond_model.mutable_symbols
        )
        return env, state
    end

    params = transition.params isa AbstractArray ? transition.params : [transition.params]
    updated_model = initialize!(cond_model, params)
    return updated_model.evaluation_env, state
end

function gibbs_internal(
    rng::Random.AbstractRNG,
    cond_model::BUGSModel,
    (sampler, steps)::Tuple{AdvancedMH.MetropolisHastings,Integer},
    state=nothing,
)
    return gibbs_internal(rng, cond_model, sampler, state; steps)
end

function transition_params_and_stats(
    ::BUGSModel, ::AdvancedMH.MHSampler, transition::AdvancedMH.AbstractTransition
)
    return transition.params, (; lp=transition.lp, accepted=transition.accepted)
end

function validate_gibbs_component(
    ::BUGSModel, _variables, _node_types, ::AdvancedMH.Ensemble
)
    throw(
        ArgumentError(
            "AdvancedMH.Ensemble cannot update a Gibbs block; use an AdvancedMH " *
            "single-chain sampler.",
        ),
    )
end

function validate_gibbs_component(
    model::BUGSModel,
    variables,
    node_types,
    sampler_tuple::Union{
        Tuple{<:AdvancedMH.MHSampler,<:ADTypes.AbstractADType},
        Tuple{<:AdvancedMH.MetropolisHastings,<:Integer},
    },
)
    return validate_gibbs_component(model, variables, node_types, first(sampler_tuple))
end

# Value support of the proposal on each coordinate of the flat parameter vector, or
# `nothing` when the proposal does not say, as for a function.
_proposal_supports(proposal::AdvancedMH.Proposal) = _proposal_supports(proposal.proposal)
function _proposal_supports(proposal::Distributions.Distribution)
    return fill(Distributions.value_support(typeof(proposal)), length(proposal))
end
# A product of discrete and continuous components reports a continuous support.
function _proposal_supports(proposal::Distributions.ProductDistribution)
    return _proposal_supports(collect(proposal.dists))
end
function _proposal_supports(proposals::AbstractArray)
    supports = map(_proposal_supports, proposals)
    any(isnothing, supports) && return nothing
    return reduce(vcat, supports; init=Type[])
end
_proposal_supports(_proposal) = nothing

# A continuous proposal never lands on the support of a discrete variable, and a discrete
# one confines a continuous variable to a lattice. Every such proposal is rejected or
# leaves most of the support unreachable, so the block would not target its conditional.
function validate_gibbs_component(
    model::BUGSModel, variables, node_types, sampler::AdvancedMH.MetropolisHastings
)
    supports = _proposal_supports(sampler.proposal)
    supports === nothing && return nothing
    var_lengths =
        model.transformed ? model.transformed_var_lengths : model.untransformed_var_lengths
    block_types = Dict(zip(variables, node_types))
    # MH moves the flat vector of the conditioned model that the first Gibbs step builds,
    # whose parameter order can differ from the parent's, as in generated mode.
    block_order = if length(variables) == 1
        variables
    else
        condition_on = setdiff(Model.sampled_parameters(model), variables)
        Model.model_parameters(AbstractPPL.condition(model, condition_on))
    end
    coordinates = VarName[]
    for variable in block_order
        haskey(block_types, variable) || continue
        append!(coordinates, fill(variable, var_lengths[variable]))
    end
    # AdvancedMH does not check the length, and scores coordinates the model never reads.
    length(coordinates) == length(supports) || throw(
        ArgumentError(
            "The MetropolisHastings proposal has $(length(supports)) coordinates, but " *
            "the Gibbs block $(collect(block_order)) has $(length(coordinates)).",
        ),
    )
    for (variable, support) in zip(coordinates, supports)
        expected = if block_types[variable] === :continuous
            Distributions.Continuous
        else
            Distributions.Discrete
        end
        support in (Distributions.Continuous, Distributions.Discrete) || continue
        support === expected && continue
        kind(S) = S === Distributions.Continuous ? "continuous" : "discrete"
        throw(
            ArgumentError(
                "The MetropolisHastings proposal is $(kind(support)) on the " *
                "$(kind(expected)) variable $variable, which it could not sample. " *
                "Proposals follow the block's order $(collect(block_order)); give " *
                "$variable a $(kind(expected)) one.",
            ),
        )
    end
    return nothing
end

function AbstractMCMC.setparams!!(
    model::AbstractMCMC.LogDensityModel{<:Model.BUGSModelLike},
    state::AdvancedMH.RobustAdaptiveMetropolisState,
    params,
)
    state = AbstractMCMC.setparams!!(state, params)
    return Accessors.@set state.logprob = LogDensityProblems.logdensity(
        model.logdensity, params
    )
end
