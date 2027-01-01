# Model Evaluation Functions
#
# This module provides three core evaluation functions for BUGSModel. The key design insight
# is that parameter values can come from different sources, requiring different evaluation strategies:
#
# 1. **evaluate_with_rng!!** - Parameters sampled from distributions
#    - Use case: Forward simulation, ancestral sampling
#    - Parameter source: Random sampling using provided RNG
#    - Example: Generating prior/posterior samples
#
# 2. **evaluate_with_env!!** - Parameters from current environment
#    - Use case: Log density evaluation at current parameter values, stateful computations
#    - Parameter source: Values already stored in model.evaluation_env (or custom env)
#    - Example: Computing log density for MCMC acceptance, maintaining state across evaluations
#
# 3. **evaluate_with_values!!** - Parameters from provided vector
#    - Use case: Optimization, gradient computation, external parameter sets
#    - Parameter source: Flattened parameter vector (transformed or untransformed space)
#    - Example: LogDensityProblems.jl interface, HMC sampling
#
# All functions return:
# - Updated evaluation environment with computed values
# - NamedTuple of log densities: (logprior, loglikelihood, tempered_logjoint)
#
# Common parameters:
# - `temperature`: Likelihood tempering factor (tempered_logjoint = logprior + temperature * loglikelihood)
# - `transformed`: Whether to work in transformed (unconstrained) parameter space

"""
    evaluate_with_rng!!(
        rng::Random.AbstractRNG,
        model::BUGSModel;
        sample_observed=false,
        temperature=1.0,
        transformed=true,
    )

Evaluate model using ancestral sampling from the given RNG.

# Arguments
- `rng`: Random number generator for sampling
- `model`: The BUGSModel to evaluate
- `sample_observed`: If true, sample observed nodes; if false (default), keep observed data fixed at their data values. Latent variables are always sampled.
- `temperature`: Temperature for tempering the likelihood (default 1.0)
- `transformed`: Whether to compute log density in transformed space (default true)

# Returns
- `evaluation_env`: Updated evaluation environment
- `(logprior, loglikelihood, tempered_logjoint)`: NamedTuple of log densities
"""
function evaluate_with_rng!!(
    rng::Random.AbstractRNG,
    model::BUGSModel;
    sample_observed=false,
    temperature=1.0,
    transformed=true,
    include_generated_quantities=false,
)
    logprior = 0.0
    loglikelihood = 0.0
    evaluation_env = smart_copy_evaluation_env(model.evaluation_env, model.mutable_symbols)

    for (i, vn) in enumerate(model.graph_evaluation_data.sorted_nodes)
        is_stochastic = model.graph_evaluation_data.is_stochastic_vals[i]
        is_observed = model.graph_evaluation_data.is_observed_vals[i]
        node_function = model.graph_evaluation_data.node_function_vals[i]
        loop_vars = model.graph_evaluation_data.loop_vars_vals[i]
        variable_type = model.graph_evaluation_data.variable_types[i]
        if !is_stochastic
            value = node_function(evaluation_env, loop_vars)
            evaluation_env = setindex!!(evaluation_env, value, vn)
        elseif variable_type == FixedParameter
            value = AbstractPPL.getvalue(model.evaluation_env, vn)
            evaluation_env = setindex!!(evaluation_env, value, vn)
        else
            dist = node_function(evaluation_env, loop_vars)
            if is_observed
                if sample_observed
                    value = rand(rng, dist)
                else
                    value = AbstractPPL.getvalue(model.evaluation_env, vn)
                end
            else
                value = rand(rng, dist)
            end

            should_score =
                is_observed ||
                include_generated_quantities ||
                model.graph_evaluation_data.is_model_parameter_vals[i]
            if should_score
                logp = if transformed
                    value_transformed = Bijectors.transform(Bijectors.bijector(dist), value)
                    Distributions.logpdf(dist, value) + Bijectors.logabsdetjac(
                        Bijectors.inverse(Bijectors.bijector(dist)), value_transformed
                    )
                else
                    Distributions.logpdf(dist, value)
                end

                if is_observed
                    loglikelihood += logp
                else
                    logprior += logp
                end
            end

            evaluation_env = setindex!!(evaluation_env, value, vn)
        end
    end

    return evaluation_env,
    (
        logprior=logprior,
        loglikelihood=loglikelihood,
        tempered_logjoint=logprior + temperature * loglikelihood,
    )
end

"""
    function evaluate_with_env!!(
        model::BUGSModel,
        evaluation_env=smart_copy_evaluation_env(model.evaluation_env, model.mutable_symbols);
        temperature=1.0,
        transformed=true,
    )

Evaluate model using current values in the evaluation environment.

# Arguments
- `model`: The BUGSModel to evaluate
- `temperature`: Temperature for tempering the likelihood (default 1.0)
- `transformed`: Whether to compute log density in transformed space (default true)

# Returns
- `evaluation_env`: Updated evaluation environment
- `(logprior, loglikelihood, tempered_logjoint)`: NamedTuple of log densities
"""
function evaluate_with_env!!(
    model::BUGSModel,
    evaluation_env=smart_copy_evaluation_env(model.evaluation_env, model.mutable_symbols);
    temperature=1.0,
    transformed=true,
    include_generated_quantities=false,
)
    logprior = 0.0
    loglikelihood = 0.0

    for (i, vn) in enumerate(model.graph_evaluation_data.sorted_nodes)
        is_stochastic = model.graph_evaluation_data.is_stochastic_vals[i]
        is_observed = model.graph_evaluation_data.is_observed_vals[i]
        node_function = model.graph_evaluation_data.node_function_vals[i]
        loop_vars = model.graph_evaluation_data.loop_vars_vals[i]

        variable_type = model.graph_evaluation_data.variable_types[i]
        if variable_type == FixedParameter
            continue
        elseif variable_type == GeneratedQuantity && !include_generated_quantities
            continue
        elseif !is_stochastic
            value = node_function(evaluation_env, loop_vars)
            evaluation_env = setindex!!(evaluation_env, value, vn)
        else
            dist = node_function(evaluation_env, loop_vars)
            value = AbstractPPL.getvalue(evaluation_env, vn)

            if transformed
                # although the values stored in `evaluation_env` are in their original space, 
                # here we behave as accepting a vector of parameters in the transformed space
                # this is for consistency reasons
                value_transformed = Bijectors.transform(Bijectors.bijector(dist), value)
                logp =
                    Distributions.logpdf(dist, value) + Bijectors.logabsdetjac(
                        Bijectors.inverse(Bijectors.bijector(dist)), value_transformed
                    )
            else
                logp = Distributions.logpdf(dist, value)
            end

            if is_observed
                loglikelihood += logp
            elseif include_generated_quantities ||
                model.graph_evaluation_data.is_model_parameter_vals[i]
                logprior += logp
            end
        end
    end

    return evaluation_env,
    (
        logprior=logprior,
        loglikelihood=loglikelihood,
        tempered_logjoint=logprior + temperature * loglikelihood,
    )
end

"""
    evaluate_with_values!!(
        model::BUGSModel, 
        flattened_values::AbstractVector,
        base_env::NamedTuple=model.evaluation_env; 
        temperature=1.0,
        transformed=true
    )

Evaluate model with the given parameter values.

# Arguments
- `model`: The BUGSModel to evaluate
- `flattened_values`: Vector of parameter values (in transformed or untransformed space)
- `base_env`: Values of the other variables, which are copied before writing (default `model.evaluation_env`)
- `temperature`: Temperature for tempering the likelihood (default 1.0)
- `transformed`: Whether the input values are in transformed space (default true)

# Returns
- `evaluation_env`: Updated evaluation environment
- `(logprior, loglikelihood, tempered_logjoint)`: NamedTuple of log densities
"""
function evaluate_with_values!!(
    model::BUGSModel,
    flattened_values::AbstractVector,
    base_env::NamedTuple=model.evaluation_env;
    temperature=1.0,
    transformed=true,
)
    var_lengths = if transformed
        model.transformed_var_lengths
    else
        model.untransformed_var_lengths
    end

    evaluation_env = smart_copy_evaluation_env(base_env, model.mutable_symbols)
    current_idx = 1
    logprior, loglikelihood = 0.0, 0.0
    for (i, vn) in enumerate(model.graph_evaluation_data.sorted_nodes)
        is_stochastic = model.graph_evaluation_data.is_stochastic_vals[i]
        is_observed = model.graph_evaluation_data.is_observed_vals[i]
        node_function = model.graph_evaluation_data.node_function_vals[i]
        loop_vars = model.graph_evaluation_data.loop_vars_vals[i]
        variable_type = model.graph_evaluation_data.variable_types[i]
        if variable_type == GeneratedQuantity || variable_type == FixedParameter
            continue
        elseif !is_stochastic
            value = node_function(evaluation_env, loop_vars)
            evaluation_env = BangBang.setindex!!(evaluation_env, value, vn)
        elseif !is_observed && model.graph_evaluation_data.is_model_parameter_vals[i]
            dist = node_function(evaluation_env, loop_vars)
            l = var_lengths[vn]
            if transformed
                b = Bijectors.bijector(dist)
                b_inv = Bijectors.inverse(b)
                reconstructed_value = reconstruct(
                    b_inv, dist, view(flattened_values, current_idx:(current_idx + l - 1))
                )
                value, logjac = Bijectors.with_logabsdet_jacobian(
                    b_inv, reconstructed_value
                )
            else
                value = reconstruct(
                    dist, view(flattened_values, current_idx:(current_idx + l - 1))
                )
                logjac = 0.0
            end
            current_idx += l
            logprior += logpdf(dist, value) + logjac
            evaluation_env = BangBang.setindex!!(evaluation_env, value, vn)
        elseif !is_observed
            # Generated quantity: not part of the MCMC parameter vector. Leave its
            # current env value untouched here; it is forward-sampled separately.
        else
            dist = node_function(evaluation_env, loop_vars)
            loglikelihood += logpdf(dist, AbstractPPL.getvalue(evaluation_env, vn))
        end
    end
    return evaluation_env,
    (
        logprior=logprior,
        loglikelihood=loglikelihood,
        tempered_logjoint=logprior + temperature * loglikelihood,
    )
end

function _evaluate_continuous_model_parameters_with_values!!(
    model::BUGSModel, flattened_values::AbstractVector; transformed=true
)
    var_lengths = if transformed
        model.transformed_var_lengths
    else
        model.untransformed_var_lengths
    end

    evaluation_env = smart_copy_evaluation_env(model.evaluation_env, model.mutable_symbols)
    continuous_model_parameters = Set(
        model.marginalization_cache.continuous_model_parameters
    )
    current_idx = 1

    gd = model.graph_evaluation_data
    for (i, vn) in enumerate(gd.sorted_nodes)
        node_function = gd.node_function_vals[i]
        loop_vars = gd.loop_vars_vals[i]

        if gd.variable_types[i] == GeneratedQuantity ||
            gd.variable_types[i] == FixedParameter
            continue
        elseif !gd.is_stochastic_vals[i]
            value = node_function(evaluation_env, loop_vars)
            evaluation_env = BangBang.setindex!!(evaluation_env, value, vn)
        elseif !gd.is_observed_vals[i] && vn in continuous_model_parameters
            dist = node_function(evaluation_env, loop_vars)
            l = var_lengths[vn]
            value = if transformed
                b_inv = Bijectors.inverse(Bijectors.bijector(dist))
                reconstructed_value = reconstruct(
                    b_inv,
                    dist,
                    view(flattened_values, current_idx:(current_idx + l - 1)),
                )
                first(Bijectors.with_logabsdet_jacobian(b_inv, reconstructed_value))
            else
                reconstruct(dist, view(flattened_values, current_idx:(current_idx + l - 1)))
            end
            current_idx += l
            evaluation_env = BangBang.setindex!!(evaluation_env, value, vn)
        end
    end

    return evaluation_env
end

"""
    forward_sample_generated_quantities!!(
        rng::Random.AbstractRNG,
        model::BUGSModel,
        evaluation_env=smart_copy_evaluation_env(model.evaluation_env, model.mutable_symbols),
    )

Forward-sample the generated quantities of `model` given an environment that already holds
the model parameters, observations, and transformed parameters.

Generated quantities are the nodes outside the log-density target dependency closure.
Stochastic ones are drawn from their conditional distribution given their (already-set)
parents (`rand`); deterministic ones are recomputed. Model parameters, observations, and
transformed parameters are left untouched. Nodes are visited in topological order, so chains
of generated quantities are sampled with their parents already in place.

If `model` is in `UseAutoMarginalization` mode its discrete latents were summed out of the
log density and have no value in `evaluation_env`. A generated quantity may depend on such a
latent (directly or indirectly), so before forward-sampling, the marginalized discrete
latents are first recovered by sampling from their conditional posterior
`p(z | θ, y)` (see `_sample_discrete_latents!!`). Generated quantities with no
marginalized-discrete ancestor are unaffected by this step.

This is the post-processing step that turns a posterior draw of the model parameters into a
joint posterior(-predictive) draw that also includes the generated quantities.

# Returns
- `evaluation_env`: The environment with generated-quantity values filled in.
"""
function forward_sample_generated_quantities!!(
    rng::Random.AbstractRNG,
    model::BUGSModel,
    evaluation_env=smart_copy_evaluation_env(model.evaluation_env, model.mutable_symbols),
)
    # Under marginalization the discrete latents were summed out and carry no value, so
    # recover them from their conditional posterior before any generated quantity that
    # depends on them is forward-sampled.
    if model.evaluation_mode isa UseAutoMarginalization
        evaluation_env = _sample_discrete_latents!!(rng, model, evaluation_env)
    end
    gd = model.graph_evaluation_data
    for (i, vn) in enumerate(gd.sorted_nodes)
        gd.variable_types[i] == GeneratedQuantity || continue
        node_function = gd.node_function_vals[i]
        loop_vars = gd.loop_vars_vals[i]
        value = if gd.is_stochastic_vals[i]
            rand(rng, node_function(evaluation_env, loop_vars))
        else
            node_function(evaluation_env, loop_vars)
        end
        evaluation_env = BangBang.setindex!!(evaluation_env, value, vn)
    end
    return evaluation_env
end

"""
    _sample_discrete_latents!!(rng, model, evaluation_env)

Recover the marginalized discrete latents of an `UseAutoMarginalization` model by sampling
them from their conditional posterior `p(z | θ, y)`, given an environment that already holds
the continuous parameters and observations.

The latents are drawn in the marginalization order: each discrete latent `z_i` is sampled
from the weights `p(z_i = v | pa) · p(y, z_{>i} | z_i = v, …)`, where the second factor is
the marginalized joint of everything downstream (computed by [`_marginalize_recursive`](@ref)
with `z_i` fixed to `v` and the not-yet-sampled latents summed out). Normalizing over `v`
gives exactly `p(z_i = v | z_{<i}, θ, y)`, so sampling the latents sequentially in
topological order yields a draw from the joint posterior `p(z | θ, y)`. Continuous parameters
are taken from `evaluation_env`; generated quantities are skipped (they are forward-sampled
separately).
"""
function _sample_discrete_latents!!(
    rng::Random.AbstractRNG, model::BUGSModel, evaluation_env
)
    mc = model.marginalization_cache
    (mc === nothing || mc.n_discrete_finite == 0) && return evaluation_env
    # Continuous parameters in the order/offsets expected by `_marginalize_recursive`.
    param_values = getparams(model, evaluation_env)
    # A memo key holds the values of every earlier latent the rest of the graph depends on,
    # so one memo serves all the latents of a draw, as it serves every branch of a log
    # density evaluation.
    memo = Dict{Tuple{Int,Tuple},Tuple{Float64,Float64}}()
    return _backward_sample_recursive!!(
        rng,
        model,
        evaluation_env,
        mc.marginalization_order,
        param_values,
        mc.param_offsets,
        mc.param_lengths,
        mc.minimal_cache_keys,
        memo,
    )
end

function _backward_sample_recursive!!(
    rng::Random.AbstractRNG,
    model::BUGSModel,
    env::NamedTuple,
    remaining_indices::AbstractVector{Int},
    param_values::AbstractVector,
    param_offsets::Dict{<:VarName,Int},
    var_lengths::Dict{<:VarName,Int},
    minimal_keys::Dict{Int,Vector{Int}},
    memo::Dict{Tuple{Int,Tuple},Tuple{Float64,Float64}},
)
    gd = model.graph_evaluation_data
    mc = model.marginalization_cache

    for (pos, current_idx) in enumerate(remaining_indices)
        current_vn = gd.sorted_nodes[current_idx]
        node_function = gd.node_function_vals[current_idx]
        loop_vars = gd.loop_vars_vals[current_idx]

        if gd.variable_types[current_idx] == GeneratedQuantity ||
            gd.variable_types[current_idx] == FixedParameter
            continue
        elseif !gd.is_stochastic_vals[current_idx]
            env = BangBang.setindex!!(env, node_function(env, loop_vars), current_vn)
        elseif gd.is_observed_vals[current_idx]
            continue
        elseif mc.node_types[current_idx] == :discrete_finite
            # Sample this latent from p(z_i = v | z_{<i}, θ, y), with z_{>i} marginalized.
            dist = node_function(env, loop_vars)
            possible_values = collect(_enumerate_discrete_values(dist))
            log_weights = Vector{Float64}(undef, length(possible_values))
            for (k, val) in enumerate(possible_values)
                branch_env = BangBang.setindex!!(env, val, current_vn)
                branch_prior, branch_lik = _marginalize_recursive(
                    model,
                    branch_env,
                    @view(remaining_indices[(pos + 1):end]),
                    param_values,
                    param_offsets,
                    var_lengths,
                    memo,
                    minimal_keys,
                )
                log_weights[k] = logpdf(dist, val) + branch_prior + branch_lik
            end
            weights = exp.(log_weights .- LogExpFunctions.logsumexp(log_weights))
            sampled = possible_values[rand(rng, Distributions.Categorical(weights))]
            env = BangBang.setindex!!(env, sampled, current_vn)
        else
            dist = node_function(env, loop_vars)
            b_inv = Bijectors.inverse(Bijectors.bijector(dist))
            len = var_lengths[current_vn]
            start_idx = param_offsets[current_vn]
            param_slice = view(param_values, start_idx:(start_idx + len - 1))
            value, _ = Bijectors.with_logabsdet_jacobian(
                b_inv, reconstruct(b_inv, dist, param_slice)
            )
            env = BangBang.setindex!!(env, value, current_vn)
        end
    end
    return env
end

# ======================
# Marginalization Support
# ======================

"""
    _is_discrete_finite_distribution(dist)

Check if a distribution is discrete with finite support.
"""
function _is_discrete_finite_distribution(dist)
    # Whitelist of known finite discrete distributions
    return dist isa Union{
        Distributions.Bernoulli,
        Distributions.Binomial,
        Distributions.Categorical,
        Distributions.DiscreteUniform,
        Distributions.BetaBinomial,
        Distributions.Hypergeometric,
        Distributions.Multinomial,
    }
end

"""
    _enumerate_discrete_values(dist)

Return the possible values of an enumerable discrete distribution.
"""
_enumerate_discrete_values(dist::Distributions.DiscreteUnivariateDistribution) =
    Distributions.support(dist)

function _enumerate_discrete_values(dist::Distributions.Multinomial)
    # As for any enumerated discrete distribution, large supports are slow:
    # n trials in K categories give binomial(n + K - 1, K - 1) count vectors.
    n, k = Distributions.ntrials(dist), length(dist)
    counts = zeros(Int, k)
    counts[1] = n
    states = Vector{Vector{Int}}(undef, binomial(n + k - 1, k - 1))
    states[1] = copy(counts)
    for i in 2:length(states)
        # Advance the first occupied category; restart its remaining trials in category 1.
        j = findfirst(!iszero, counts)::Int
        remaining = counts[j] - 1
        counts[j] = 0
        counts[1] = remaining
        counts[j + 1] += 1
        states[i] = copy(counts)
    end
    return states
end

"""
    _classify_node_type(dist)

Classify a distribution into node types for marginalization.
Returns `:discrete_finite`, `:discrete_infinite`, `:discrete_multivariate`, or `:continuous`.
"""
function _classify_node_type(dist)
    if _is_discrete_finite_distribution(dist)
        return :discrete_finite
    elseif dist isa Distributions.DiscreteUnivariateDistribution
        return :discrete_infinite
    elseif dist isa Distributions.DiscreteMultivariateDistribution
        return :discrete_multivariate
    else
        return :continuous
    end
end

"""
    _compute_node_types(model::BUGSModel)

Compute node type classification for all nodes in the model.
Returns `:deterministic` for deterministic nodes and uses `_classify_node_type` for stochastic nodes.
"""
function _compute_node_types(model::BUGSModel)
    gd = model.graph_evaluation_data
    n = length(gd.sorted_nodes)
    node_types = Vector{Symbol}(undef, n)

    for i in eachindex(gd.sorted_nodes)
        if !gd.is_stochastic_vals[i]
            node_types[i] = :deterministic
        else
            dist = gd.node_function_vals[i](model.evaluation_env, gd.loop_vars_vals[i])
            node_types[i] = _classify_node_type(dist)
        end
    end

    return node_types
end

"""
    _get_stochastic_parents_indices(model::BUGSModel)

Get the stochastic parents (through deterministic nodes) for each node in the model.
Returns a vector of index vectors aligned with sorted_nodes.
"""
function _get_stochastic_parents_indices(model::BUGSModel)
    order = model.graph_evaluation_data.sorted_nodes
    name_to_pos = Dict(order[i] => i for i in 1:length(order))
    is_stochastic = model.graph_evaluation_data.is_stochastic_vals
    parents_idx = [Int[] for _ in 1:length(order)]

    for i in eachindex(order)
        if is_stochastic[i]
            # Use existing function to find stochastic parents through deterministic nodes
            stochastic_parents, _ = JuliaBUGS.dfs_find_stochastic_boundary_and_deterministic_variables_en_route(
                model.g, order[i], MetaGraphsNext.inneighbor_labels
            )
            # Convert VarNames to indices
            for parent_vn in stochastic_parents
                if haskey(name_to_pos, parent_vn)
                    push!(parents_idx[i], name_to_pos[parent_vn])
                end
            end
            sort!(parents_idx[i])  # Keep sorted for stability
        end
    end

    return parents_idx
end

"""
    _precompute_minimal_cache_keys(model, order, node_types, stochastic_parents)

Precompute minimal cache keys for memoization during marginalization.

For each node, the frontier includes discrete finite variables that:
1. Were processed earlier in the evaluation order
2. Have dependents still to be processed (i.e., are still "live")
"""
function _precompute_minimal_cache_keys(
    model::BUGSModel,
    order::Vector{Int},
    node_types::Vector{Symbol},
    stochastic_parents::Vector{Vector{Int}},
)
    gd = model.graph_evaluation_data
    n = length(order)
    is_observed = gd.is_observed_vals

    # Map: node label → position in evaluation order
    label_to_pos = Vector{Int}(undef, n)
    @inbounds for pos in 1:n
        label_to_pos[order[pos]] = pos
    end

    # Compute last-use position for each unobserved discrete finite variable.
    # A variable is "live" until all stochastic nodes depending on it are processed.
    last_use_pos = Dict{Int,Int}()
    for node_label in 1:n
        if gd.is_stochastic_vals[node_label]
            node_pos = label_to_pos[node_label]
            for parent_label in stochastic_parents[node_label]
                if node_types[parent_label] == :discrete_finite &&
                    !is_observed[parent_label] &&
                    gd.variable_types[parent_label] == ModelParameter
                    last_use_pos[parent_label] = max(
                        get(last_use_pos, parent_label, label_to_pos[parent_label]),
                        node_pos,
                    )
                end
            end
        end
    end

    # Map: position → discrete finite variables that start at that position
    starts_at_pos = Dict{Int,Vector{Int}}()
    for label in 1:n
        if node_types[label] == :discrete_finite &&
            !is_observed[label] &&
            gd.variable_types[label] == ModelParameter
            pos = label_to_pos[label]
            push!(get!(starts_at_pos, pos, Int[]), label)
        end
    end

    # Build frontier incrementally: at position k, include variables from positions < k
    # that are still live (last_use_pos >= k)
    minimal_keys = Dict{Int,Vector{Int}}()
    active = Int[]

    for pos in 1:n
        # Add variables processed at previous position (so they count as "earlier")
        if haskey(starts_at_pos, pos - 1)
            append!(active, starts_at_pos[pos - 1])
        end
        # Remove expired variables
        filter!(label -> get(last_use_pos, label, 0) >= pos, active)
        # Sort for stable memo keys
        sort!(active)
        minimal_keys[order[pos]] = copy(active)
    end

    return minimal_keys
end

"""
    _compute_marginalization_order(model, node_types, stochastic_parents)

Compute a topologically-valid evaluation order that keeps the frontier small.

This is `_observation_driven_order`, unless its frontier grows wider than the discrete
parents of any single node and `_smallest_frontier_order` visits fewer combinations of
latent values. Finding the best order is NP-hard in general.
"""
function _compute_marginalization_order(
    model::BUGSModel, node_types::Vector{Symbol}, stochastic_parents::Vector{Vector{Int}}
)
    gd = model.graph_evaluation_data
    order = _observation_driven_order(model, node_types, stochastic_parents)

    is_latent = map(eachindex(gd.sorted_nodes)) do i
        node_types[i] == :discrete_finite &&
            !gd.is_observed_vals[i] &&
            gd.variable_types[i] == ModelParameter
    end
    latent_parents = [filter(p -> is_latent[p], parents) for parents in stochastic_parents]
    frontiers(order) =
        values(_precompute_minimal_cache_keys(model, order, node_types, stochastic_parents))
    widest = maximum(length, frontiers(order); init=0)
    widest <= maximum(length, latent_parents; init=0) && return order

    support_sizes = zeros(length(is_latent))
    for i in findall(is_latent)
        dist = gd.node_function_vals[i](model.evaluation_env, gd.loop_vars_vals[i])
        support_sizes[i] = length(_enumerate_discrete_values(dist))
    end
    n_visited(order) = sum(f -> prod(support_sizes[f]), frontiers(order))

    candidate = _smallest_frontier_order(model, is_latent, latent_parents, support_sizes)
    return n_visited(candidate) < n_visited(order) ? candidate : order
end

"""
    _smallest_frontier_order(model, is_latent, latent_parents, support_sizes)

Compute a topologically-valid evaluation order by repeatedly placing the latent that leaves
the fewest combinations of values in the frontier, followed by every other node whose
parents are all placed.

Only latents that share a node with the frontier are compared. When there are none, the
first available latent starts a new, independent part of the model.
"""
function _smallest_frontier_order(
    model::BUGSModel,
    is_latent::AbstractVector{Bool},
    latent_parents::Vector{Vector{Int}},
    support_sizes::Vector{Float64},
)
    gd = model.graph_evaluation_data
    sorted_nodes = gd.sorted_nodes
    n = length(sorted_nodes)
    vn_to_idx = Dict(sorted_nodes[i] => i for i in 1:n)
    children = [
        [vn_to_idx[c] for c in MetaGraphsNext.outneighbor_labels(model.g, vn)] for
        vn in sorted_nodes
    ]
    n_waiting = [
        count(Returns(true), MetaGraphsNext.inneighbor_labels(model.g, vn)) for
        vn in sorted_nodes
    ]

    # The latents each stochastic node's density reads, and the nodes that read each latent.
    scopes = [is_latent[i] ? [latent_parents[i]; i] : latent_parents[i] for i in 1:n]
    readers = [Int[] for _ in 1:n]
    for i in 1:n, latent in scopes[i]
        push!(readers[latent], i)
    end
    n_unplaced = length.(scopes)
    n_unread = length.(readers)

    order = Int[]
    frontier = Int[]
    roots = findall(==(0), n_waiting)
    available = BitSet(filter(i -> is_latent[i], roots))
    free = BitSet(filter(i -> !is_latent[i], roots))

    function place!(i)
        push!(order, i)
        if is_latent[i]
            push!(frontier, i)
            foreach(reader -> n_unplaced[reader] -= 1, readers[i])
        end
        for latent in scopes[i]
            n_unread[latent] -= 1
            n_unread[latent] == 0 && filter!(!=(latent), frontier)
        end
        for child in children[i]
            n_waiting[child] -= 1
            n_waiting[child] == 0 && push!(is_latent[child] ? available : free, child)
        end
    end

    # The factor by which placing `latent` multiplies the combinations in the frontier.
    function growth(latent)
        n_read = Dict{Int,Int}()
        for reader in readers[latent]
            n_unplaced[reader] == 1 || continue
            for l in scopes[reader]
                n_read[l] = get(n_read, l, 0) + 1
            end
        end
        leaving = (support_sizes[l] for (l, n) in n_read if n == n_unread[l])
        return support_sizes[latent] / prod(leaving; init=1.0)
    end

    while true
        while !isempty(free)
            place!(popfirst!(free))
        end
        isempty(available) && return order
        # Oldest first, so that a tie goes to the latent that helps the oldest one leave.
        linked = unique(
            l for member in frontier for reader in readers[member] for
            l in scopes[reader] if l in available
        )
        next = isempty(linked) ? first(available) : argmin(growth, linked)
        place!(pop!(available, next))
    end
end

"""
    _observation_driven_order(model, node_types, stochastic_parents)

Compute a topologically-valid evaluation order by iterating over the observed nodes and
placing each node's discrete finite parents immediately before it.

The frontier stays small when the observed nodes come in an order that suits the latents.
"""
function _observation_driven_order(
    model::BUGSModel, node_types::Vector{Symbol}, stochastic_parents::Vector{Vector{Int}}
)
    gd = model.graph_evaluation_data
    sorted_nodes = gd.sorted_nodes
    n = length(sorted_nodes)

    vn_to_idx = Dict(sorted_nodes[i] => i for i in 1:n)
    placed = fill(false, n)
    result = Int[]

    # Recursive placer: ensures all graph parents are placed before this node
    function place_with_deps(vn::VarName)
        idx = vn_to_idx[vn]
        placed[idx] && return nothing
        for parent_vn in MetaGraphsNext.inneighbor_labels(model.g, vn)
            place_with_deps(parent_vn)
        end
        push!(result, idx)
        placed[idx] = true
    end

    # For each observed node, place its discrete-finite parents immediately before it
    for (idx, vn) in enumerate(sorted_nodes)
        if gd.is_stochastic_vals[idx] && gd.is_observed_vals[idx]
            for parent_idx in stochastic_parents[idx]
                if node_types[parent_idx] == :discrete_finite &&
                    !gd.is_observed_vals[parent_idx] &&
                    gd.variable_types[parent_idx] == ModelParameter
                    place_with_deps(sorted_nodes[parent_idx])
                end
            end
            place_with_deps(vn)
        end
    end

    # Place any remaining nodes
    for vn in sorted_nodes
        place_with_deps(vn)
    end

    return result
end

# A walk of `_marginalize_recursive` waiting at a discrete finite node while the remaining
# nodes are walked for each of the node's values.
mutable struct MarginalizationBranch
    const memo_key::Tuple{Int,Tuple}
    const env::NamedTuple
    const vn::VarName
    const dist::Any
    const values::Any
    const next_pos::Int
    # Pending nodes that belong to this walk or to one waiting further out.
    const waiting::Int
    i::Int
    log_priors::Any
    log_liks::Any
end

"""
    _marginalize_recursive(model, env, remaining_indices, parameter_values,
                           param_offsets, var_lengths, memo, minimal_keys)

Compute log probability by marginalizing over discrete finite variables.

Returns `(log_prior, log_lik)` where the total log joint is `log_prior + log_lik`.
This separation allows for likelihood tempering.

Nodes are walked in a loop. A discrete finite node starts one walk of the remaining nodes
for each of its values, and the walk it interrupts waits in a list, so the call stack does
not grow with the model.
"""
function _marginalize_recursive(
    model::BUGSModel,
    env::NamedTuple,
    remaining_indices::AbstractVector{Int},
    parameter_values::AbstractVector{T},
    param_offsets::Dict{VarName,Int},
    var_lengths::Dict{VarName,Int},
    memo::Dict{Tuple{Int,Tuple},Tuple{T,T}},
    minimal_keys::Dict{Int,Vector{Int}},
) where {T}
    gd = model.graph_evaluation_data
    mc = model.marginalization_cache

    # Walked nodes whose results wait for the rest of their walk. A node adds nothing (0),
    # to the log prior (1) or to the log likelihood (2).
    keys = Tuple{Int,Tuple}[]
    kinds = Int8[]
    terms = T[]
    branches = MarginalizationBranch[]
    pos = 1

    while true
        rest = (zero(T), zero(T))
        branched = false
        while pos <= length(remaining_indices)
            current_idx = remaining_indices[pos]
            current_vn = gd.sorted_nodes[current_idx]

            frontier_indices = get(minimal_keys, current_idx, Int[])
            frontier_values = if isempty(frontier_indices)
                ()
            else
                Tuple(
                    AbstractPPL.getvalue(env, gd.sorted_nodes[idx]) for
                    idx in frontier_indices
                )
            end
            memo_key = (current_idx, frontier_values)

            if haskey(memo, memo_key)
                rest = memo[memo_key]
                break
            end

            node_function = gd.node_function_vals[current_idx]
            loop_vars = gd.loop_vars_vals[current_idx]

            if gd.variable_types[current_idx] == GeneratedQuantity ||
                gd.variable_types[current_idx] == FixedParameter
                # Generated quantities sum to one and factor out of p(θ, y).
                push!(keys, memo_key)
                push!(kinds, 0)
                push!(terms, zero(T))

            elseif !gd.is_stochastic_vals[current_idx]
                value = node_function(env, loop_vars)
                env = BangBang.setindex!!(env, value, current_vn)
                push!(keys, memo_key)
                push!(kinds, 0)
                push!(terms, zero(T))

            elseif gd.is_observed_vals[current_idx]
                dist = node_function(env, loop_vars)
                obs_value = AbstractPPL.getvalue(env, current_vn)
                obs_logp = logpdf(dist, obs_value)
                obs_logp = isnan(obs_logp) ? -Inf : obs_logp
                push!(keys, memo_key)
                push!(kinds, 2)
                push!(terms, obs_logp)

            elseif mc.node_types[current_idx] == :discrete_finite
                dist = node_function(env, loop_vars)
                possible_values = _enumerate_discrete_values(dist)
                push!(
                    branches,
                    MarginalizationBranch(
                        memo_key,
                        env,
                        current_vn,
                        dist,
                        possible_values,
                        pos + 1,
                        length(keys),
                        1,
                        nothing,
                        nothing,
                    ),
                )
                env = BangBang.setindex!!(env, first(possible_values), current_vn)
                pos += 1
                branched = true
                break

            else
                dist = node_function(env, loop_vars)
                bijector = Bijectors.bijector(dist)

                len = var_lengths[current_vn]
                start_idx = param_offsets[current_vn]
                param_slice = view(parameter_values, start_idx:(start_idx + len - 1))

                b_inv = Bijectors.inverse(bijector)
                reconstructed = reconstruct(b_inv, dist, param_slice)
                value, logjac = Bijectors.with_logabsdet_jacobian(b_inv, reconstructed)

                env = BangBang.setindex!!(env, value, current_vn)

                dist_logp = logpdf(dist, value)
                dist_logp = isnan(dist_logp) ? -Inf : dist_logp + logjac
                push!(keys, memo_key)
                push!(kinds, 1)
                push!(terms, dist_logp)
            end
            pos += 1
        end
        branched && continue

        # The walk ended. Store its nodes' results, then hand the last to the waiting walk.
        while true
            waiting = isempty(branches) ? 0 : last(branches).waiting
            while length(keys) > waiting
                key, kind, term = pop!(keys), pop!(kinds), pop!(terms)
                if kind == 1
                    rest = (term + rest[1], rest[2])
                elseif kind == 2
                    rest = (rest[1], term + rest[2])
                end
                memo[key] = rest
            end
            isempty(branches) && return rest

            branch = last(branches)
            val_logp = logpdf(branch.dist, branch.values[branch.i])
            val_logp = isnan(val_logp) ? -Inf : val_logp
            total_prior = val_logp + rest[1]
            # Lazy allocation for type stability with AD
            if branch.log_priors === nothing
                n_values = length(branch.values)
                branch.log_priors = Vector{typeof(total_prior)}(undef, n_values)
                branch.log_liks = Vector{typeof(rest[2])}(undef, n_values)
            end
            branch.log_priors[branch.i] = total_prior
            branch.log_liks[branch.i] = rest[2]

            if branch.i < length(branch.values)
                branch.i += 1
                env = BangBang.setindex!!(branch.env, branch.values[branch.i], branch.vn)
                pos = branch.next_pos
                break
            end
            pop!(branches)

            log_prior_marg = LogExpFunctions.logsumexp(branch.log_priors)
            log_joint_marg = LogExpFunctions.logsumexp(branch.log_priors .+ branch.log_liks)
            log_lik_marg =
                isfinite(log_prior_marg) ? log_joint_marg - log_prior_marg : log_joint_marg
            rest = convert(Tuple{T,T}, (log_prior_marg, log_lik_marg))
            memo[branch.memo_key] = rest
        end
    end
end

"""
    evaluate_with_marginalization_values!!(model, flattened_values; temperature=1.0)

Evaluate model with marginalization over discrete finite variables.

This is the main entry point for auto-marginalization. Discrete finite variables are
summed out, while continuous parameters are read from `flattened_values` (which must
be in transformed/unconstrained space).
"""
function evaluate_with_marginalization_values!!(
    model::BUGSModel, flattened_values::AbstractVector; temperature=1.0
)
    mc = model.marginalization_cache
    if isnothing(mc)
        error(
            "Auto marginalization cache missing. " *
            "Call set_evaluation_mode(model, UseAutoMarginalization()) first.",
        )
    end

    # Use element type of parameter vector for AD compatibility (Float64 or Dual)
    T = eltype(flattened_values)
    memo = Dict{Tuple{Int,Tuple},Tuple{T,T}}()

    evaluation_env = _evaluate_continuous_model_parameters_with_values!!(
        model, flattened_values; transformed=model.transformed
    )

    log_prior, log_likelihood = _marginalize_recursive(
        model,
        evaluation_env,
        mc.marginalization_order,
        flattened_values,
        mc.param_offsets,
        mc.param_lengths,
        memo,
        mc.minimal_cache_keys,
    )

    return evaluation_env,
    (
        logprior=log_prior,
        loglikelihood=log_likelihood,
        tempered_logjoint=log_prior + temperature * log_likelihood,
    )
end
