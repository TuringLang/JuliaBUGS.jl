# For more background and descriptions, see /docs/src/source_gen.md
# the external facing function in this file is `_generate_lowered_model_def`, so start their first
# the utils section have couple of helper functions that might be useful for debugging

function _build_stmt_to_stmt_id(
    block_expr, stmt_to_stmt_id=IdDict{Expr,Int}(), next_id=Ref(1)
)
    @assert Meta.isexpr(block_expr, :block)
    for statement in block_expr.args
        if Meta.isexpr(statement, (:(=), :call))
            stmt_to_stmt_id[statement] = next_id[]
            next_id[] += 1
        elseif Meta.isexpr(statement, :for)
            stmt_to_stmt_id = _build_stmt_to_stmt_id(
                statement.args[2], stmt_to_stmt_id, next_id
            )
        end
    end
    return stmt_to_stmt_id
end

# like deepcopy, but stop at :(=) and :call level (:call in :for don't matter)
function _copy_model_def(model_def, new_model_def=Expr(:block))
    @assert Meta.isexpr(model_def, :block)
    for statement in model_def.args
        if Meta.isexpr(statement, (:(=), :call))
            push!(new_model_def.args, statement)
        elseif Meta.isexpr(statement, :for)
            # Recursively copy the inner block of the for-loop.
            new_body = _copy_model_def(statement.args[2], Expr(:block))
            new_for = Expr(:for, statement.args[1], new_body)
            push!(new_model_def.args, new_for)
        else
            # For any other kind of expression, simply include it as is.
            push!(new_model_def.args, statement)
        end
    end
    return new_model_def
end

function _build_stmt_id_to_stmt(stmt_to_stmt_id::IdDict{Expr,Int})
    stmt_id_to_stmt = IdDict{Int,Expr}()
    for (stmt, stmt_id) in stmt_to_stmt_id
        stmt_id_to_stmt[stmt_id] = stmt
    end
    return stmt_id_to_stmt
end

struct StatementIdAttributePass{ET} <: CompilerPass
    all_variables_in_graph::Set{<:VarName}
    stmt_ids::IdDict{Expr,Int}
    env::ET

    var_to_stmt_id::Dict{VarName,Int}
end

function analyze_statement(
    pass::StatementIdAttributePass, expr::Expr, loop_variables::NamedTuple
)
    lhs_expression = is_deterministic(expr) ? expr.args[1] : expr.args[2]
    merged_env = merge(pass.env, loop_variables)
    simplified_lhs = simplify_lhs(merged_env, lhs_expression)
    varname = if simplified_lhs isa Symbol
        VarName{simplified_lhs}()
    else
        symbol, indices... = simplified_lhs
        VarName{symbol}(AbstractPPL.Index((indices...,), (;)))
    end

    if varname in pass.all_variables_in_graph
        if haskey(pass.var_to_stmt_id, varname)
            if JuliaBUGS.is_stochastic(expr)
                # could be transformed data, so the variable should be associated with the stochastic statement
                pass.var_to_stmt_id[varname] = pass.stmt_ids[expr]
            end
        else
            pass.var_to_stmt_id[varname] = pass.stmt_ids[expr]
        end
    end
    return nothing
end

function _build_var_to_stmt_id(
    model_def::Expr,
    g::JuliaBUGS.BUGSGraph,
    evaluation_env::NamedTuple,
    stmt_ids::IdDict{Expr,Int},
)
    pass = StatementIdAttributePass(
        Set{VarName}(labels(g)), stmt_ids, evaluation_env, Dict{VarName,Int}()
    )
    analyze_block(pass, model_def)
    return pass.var_to_stmt_id
end

function _build_stmt_id_to_var(var_to_stmt_id::Dict{VarName,Int})
    stmt_id_to_var = Dict{Int,Vector{<:VarName}}()
    for var in keys(var_to_stmt_id)
        stmt_id = var_to_stmt_id[var]
        if !haskey(stmt_id_to_var, stmt_id)
            stmt_id_to_var[stmt_id] = [var]
        else
            push!(stmt_id_to_var[stmt_id], var)
        end
    end
    return stmt_id_to_var
end

# coarse graph may contains nodes whose degrees are 0, these are transformed data
function _build_coarse_dep_graph(
    g::JuliaBUGS.BUGSGraph,
    stmt_to_stmt_id::IdDict{Expr,Int},
    var_to_stmt_id::Dict{VarName,Int},
)
    # there is a node in the coarse graph for each statement in the model
    coarse_graph = Graphs.SimpleDiGraph(length(stmt_to_stmt_id))

    # this is the same as merging the nodes in the original graph
    for edge in Graphs.edges(g.graph)
        src_varname = label_for(g, src(edge))
        dst_varname = label_for(g, dst(edge))
        src_stmt_id = var_to_stmt_id[src_varname]
        dst_stmt_id = var_to_stmt_id[dst_varname]
        add_edge!(coarse_graph, src_stmt_id, dst_stmt_id)
    end
    return coarse_graph
end

# the purpose of removing nodes with degree 0 is to remove transformed data
function _copy_and_remove_stmt_with_degree_0(
    model_def, stmt_to_stmt_id, coarse_graph, new_model_def=Expr(:block)
)
    @assert Meta.isexpr(model_def, :block)
    for statement in model_def.args
        if Meta.isexpr(statement, :(=))
            # this is to remove transformed data statements
            if degree(coarse_graph, stmt_to_stmt_id[statement]) != 0
                push!(new_model_def.args, statement)
            end
        elseif Meta.isexpr(statement, (:(=), :call))
            # even if a stochastic statement has degree 0, it should be included
            # because it is part of the model
            push!(new_model_def.args, statement)
        elseif Meta.isexpr(statement, :for)
            # Recursively copy the inner block of the for-loop.
            new_body = _copy_and_remove_stmt_with_degree_0(
                statement.args[2], stmt_to_stmt_id, coarse_graph, Expr(:block)
            )
            new_for = Expr(:for, statement.args[1], new_body)
            push!(new_model_def.args, new_for)
        else
            # For any other kind of expression, simply include it as is.
            push!(new_model_def.args, statement)
        end
    end
    return new_model_def
end

# represent loop variables as (loop_var, lower_bound, upper_bound)
function _fully_fission_loop(
    expr, stmt_to_stmt_id, evaluation_env, current_loop=(), fissioned_stmts=[]
)
    for stmt in expr.args
        if Meta.isexpr(stmt, (:(=), :call)) # :call is for ~
            push!(fissioned_stmts, (current_loop, [stmt]))
        elseif Meta.isexpr(stmt, :for)
            MacroTools.@capture(stmt.args[1], loop_var_ = l_:h_)
            _fully_fission_loop(
                stmt.args[2],
                stmt_to_stmt_id,
                evaluation_env,
                (current_loop..., (loop_var, l, h)),
                fissioned_stmts,
            )
        end
    end
    return fissioned_stmts
end

function _sort_fissioned_stmts(stmt_dep_graph, fissioned_stmts, stmt_ids)
    sorted_stmts = Graphs.topological_sort(stmt_dep_graph)
    sorted_fissioned_stmts = []
    for stmt_id in sorted_stmts
        for (loops, stmt) in fissioned_stmts
            if stmt_ids[first(stmt)] == stmt_id
                push!(sorted_fissioned_stmts, (loops, stmt))
            end
        end
    end
    return sorted_fissioned_stmts
end

function _append_fissioned_group!(args, loops, stmts)
    if loops == ()
        append!(args, stmts)
    else
        push!(args, __gen_loop_expr(loops, stmts))
    end
    return nothing
end

function _reconstruct_model_def_from_stmt_units(stmt_units, stmt_ids, unfusable)
    args = Any[]
    group_stmts = Any[]
    group_ids = Int[]
    group_loops = ()
    for unit in stmt_units
        loops = first(unit)[1]
        unit_ids = [stmt_ids[first(stmts)] for (_, stmts) in unit]
        if any(item -> item[1] != loops, unit) ||
            any((u, v) in unfusable for u in unit_ids for v in unit_ids)
            return nothing
        end
        if !isempty(group_ids) && (
            loops != group_loops || any(
                (u, v) in unfusable || (v, u) in unfusable for u in group_ids for
                v in unit_ids
            )
        )
            _append_fissioned_group!(args, group_loops, group_stmts)
            empty!(group_stmts)
            empty!(group_ids)
        end
        group_loops = loops
        for (_, stmts) in unit
            append!(group_stmts, stmts)
        end
        append!(group_ids, unit_ids)
    end
    isempty(group_ids) || _append_fissioned_group!(args, group_loops, group_stmts)
    return Expr(:block, args...)
end

function _generated_graph_nodes_in_order(
    model_def, g, evaluation_env, stmt_to_stmt_id, var_to_stmt_id, stmt_id_to_stmt
)
    pass = CollectSortedNodes(evaluation_env)
    analyze_block(pass, model_def)
    graph_nodes = Set{VarName}(labels(g))
    positions = Dict{VarName,Int}()
    sorted_nodes = VarName[]
    for (node, stmt) in zip(pass.sorted_nodes, pass.sorted_stmts)
        node in graph_nodes || continue
        owner = var_to_stmt_id[node]
        if stmt_to_stmt_id[stmt] != owner &&
            is_deterministic(stmt) &&
            is_stochastic(stmt_id_to_stmt[owner]) &&
            g[node].is_observed
            continue
        end
        haskey(positions, node) && return nothing
        push!(sorted_nodes, node)
        positions[node] = length(sorted_nodes)
    end
    for edge in Graphs.edges(g.graph)
        src_node = label_for(g, Graphs.src(edge))
        dst_node = label_for(g, Graphs.dst(edge))
        src_pos = get(positions, src_node, 0)
        dst_pos = get(positions, dst_node, 0)
        (src_pos == 0 || dst_pos == 0 || src_pos >= dst_pos) && return nothing
    end
    return sorted_nodes
end

# Overload to generate nested loops around a block of statements
function __gen_loop_expr(loop_vars, stmts::Vector)
    loop_var, l, h = loop_vars[1]
    if length(loop_vars) == 1
        return MacroTools.@q for $(loop_var) in ($(l)):($(h))
            $(Expr(:block, stmts...))
        end
    else
        return MacroTools.@q for $(loop_var) in ($(l)):($(h))
            $(__gen_loop_expr(loop_vars[2:end], stmts))
        end
    end
end

# Backward-compatible helper to handle single statement
function __gen_loop_expr(loop_vars, stmt)
    return __gen_loop_expr(loop_vars, Any[stmt])
end

# add if statement in the lowered model def
function _lower_model_def_to_represent_observe_stmts(
    reconstructed_model_def,
    stmt_to_stmt_id,
    var_types,
    evaluation_env,
    lowered_model_def=Expr(:block),
)
    for statement in reconstructed_model_def.args
        if Meta.isexpr(statement, (:(=), :call))
            stmt_id = stmt_to_stmt_id[statement]
            (observed_loop_vars, model_parameter_loop_vars, generated_quantity_loop_vars, deterministic_loop_vars, fixed_parameter_loop_vars) = var_types[stmt_id]

            _contains_observed = !isempty(observed_loop_vars)
            _contains_model_parameter = !isempty(model_parameter_loop_vars)
            _contains_generated_quantity = !isempty(generated_quantity_loop_vars)
            _contains_fixed_parameter = !isempty(fixed_parameter_loop_vars)

            if _contains_generated_quantity || _contains_fixed_parameter
                # Generated quantities and fixed parameters are outside the target
                # closure. Lower only iterations that contribute to, or are needed by,
                # the log density.
                new_stmt = __lower_stmt_with_omitted_target_vars(
                    statement,
                    observed_loop_vars,
                    model_parameter_loop_vars,
                    generated_quantity_loop_vars,
                    deterministic_loop_vars,
                    fixed_parameter_loop_vars,
                )
                isnothing(new_stmt) || push!(lowered_model_def.args, new_stmt)
            elseif _contains_observed
                if _contains_model_parameter
                    MacroTools.@capture(statement, lhs_ ~ rhs_)
                    tilde_stmt = MacroTools.@q $(lhs) ~ $(rhs)
                    observe_stmt = MacroTools.@q $(lhs) ≂ $(rhs)
                    # Use the shorter condition; the complementary iterations take the
                    # else branch while loop order preserves parameter consumption.
                    if length(observed_loop_vars) < length(model_parameter_loop_vars)
                        new_stmt = Expr(
                            :if,
                            __generate_model_parameter_condition_expr(observed_loop_vars),
                            Expr(:block, observe_stmt),
                            Expr(:block, tilde_stmt),
                        )
                    else
                        new_stmt = Expr(
                            :if,
                            __generate_model_parameter_condition_expr(
                                model_parameter_loop_vars
                            ),
                            Expr(:block, tilde_stmt),
                            Expr(:block, observe_stmt),
                        )
                    end
                    push!(lowered_model_def.args, new_stmt)
                else
                    MacroTools.@capture(statement, lhs_ ~ rhs_)
                    new_stmt = MacroTools.@q $(lhs) ≂ $(rhs)
                    push!(lowered_model_def.args, new_stmt)
                end
            else
                push!(lowered_model_def.args, statement)
            end
        elseif Meta.isexpr(statement, :for)
            # Recursively copy the inner block of the for-loop.
            new_body = _lower_model_def_to_represent_observe_stmts(
                statement.args[2], stmt_to_stmt_id, var_types, evaluation_env, Expr(:block)
            )
            new_for = Expr(:for, statement.args[1], new_body)
            push!(lowered_model_def.args, new_for)
        elseif Meta.isexpr(statement, :block)
            # Recursively process nested blocks introduced by program reconstruction
            new_block = _lower_model_def_to_represent_observe_stmts(
                statement, stmt_to_stmt_id, var_types, evaluation_env, Expr(:block)
            )
            push!(lowered_model_def.args, new_block)
        else
            # For any other kind of expression, simply include it as is.
            push!(lowered_model_def.args, statement)
        end
    end
    return lowered_model_def
end

function __generate_model_parameter_condition_expr(model_param_nt_vec)
    guard_exprs = []
    for nt in model_param_nt_vec
        condition_parts = []
        for (field, val) in pairs(nt)
            push!(condition_parts, MacroTools.@q($(field) == $(val)))
        end
        if length(condition_parts) > 1
            condition = Expr(:&&, condition_parts...)
        elseif length(condition_parts) == 1
            condition = condition_parts[1]
        else
            continue
        end

        push!(guard_exprs, condition)
    end

    if isempty(guard_exprs)
        return false
    elseif length(guard_exprs) == 1
        return guard_exprs[1]
    else
        # Need to nest the || expressions to match the expected AST structure
        result = guard_exprs[end]
        for i in (length(guard_exprs) - 1):-1:1
            result = Expr(:||, guard_exprs[i], result)
        end
        return result
    end
end

# Build a guard for `keep` iterations while keeping the emitted boolean expression short.
# If the dropped set is smaller, guard on it and negate the condition.
function __select_keep_condition(keep_loop_vars, drop_loop_vars)
    if !isempty(drop_loop_vars) && length(drop_loop_vars) < length(keep_loop_vars)
        return Expr(:call, :!, __generate_model_parameter_condition_expr(drop_loop_vars))
    else
        return __generate_model_parameter_condition_expr(keep_loop_vars)
    end
end

# Lower a statement with iterations omitted from the target. Generated quantities
# and fixed stochastic nodes are omitted; remaining iterations are guarded by loop
# index as needed.
function __lower_stmt_with_omitted_target_vars(
    statement,
    observed_loop_vars,
    model_parameter_loop_vars,
    generated_quantity_loop_vars,
    deterministic_loop_vars,
    fixed_parameter_loop_vars,
)
    if Meta.isexpr(statement, :call)
        # Stochastic `~` statement: keep model-parameter (`~`) and observed (`≂`) iterations.
        MacroTools.@capture(statement, lhs_ ~ rhs_)
        has_model_parameter = !isempty(model_parameter_loop_vars)
        has_observed = !isempty(observed_loop_vars)
        omitted_loop_vars = vcat(generated_quantity_loop_vars, fixed_parameter_loop_vars)
        tilde_stmt = MacroTools.@q $(lhs) ~ $(rhs)
        observe_stmt = MacroTools.@q $(lhs) ≂ $(rhs)
        if has_model_parameter && has_observed
            # Omit generated/fixed iterations by leaving no final else branch.
            return Expr(
                :if,
                __generate_model_parameter_condition_expr(model_parameter_loop_vars),
                Expr(:block, tilde_stmt),
                Expr(
                    :elseif,
                    __generate_model_parameter_condition_expr(observed_loop_vars),
                    Expr(:block, observe_stmt),
                ),
            )
        elseif has_model_parameter
            # Keep `~` only where the variable remains a model parameter.
            return Expr(
                :if,
                __select_keep_condition(model_parameter_loop_vars, omitted_loop_vars),
                Expr(:block, tilde_stmt),
            )
        elseif has_observed
            # Keep `≂` only where the variable is observed.
            return Expr(
                :if,
                __select_keep_condition(observed_loop_vars, omitted_loop_vars),
                Expr(:block, observe_stmt),
            )
        else
            return nothing
        end
    else
        # Deterministic generated quantities may be recomputed here because their values
        # do not affect the target. Avoid the branch when dropped iterations are few;
        # otherwise guard the kept deterministic iterations.
        if isempty(deterministic_loop_vars)
            return nothing
        elseif length(generated_quantity_loop_vars) <= length(deterministic_loop_vars)
            return statement
        else
            return Expr(
                :if,
                __select_keep_condition(
                    deterministic_loop_vars, generated_quantity_loop_vars
                ),
                Expr(:block, statement),
            )
        end
    end
end

function __check_for_reserved_names(model_def::Expr)
    variable_names_and_numdims = JuliaBUGS.extract_variable_names_and_numdims(model_def)
    variable_names = keys(variable_names_and_numdims)
    bad_variable_names = filter(
        variable_name ->
            startswith(string(variable_name), "__") &&
                endswith(string(variable_name), "__"),
        variable_names,
    )
    if !isempty(bad_variable_names)
        error(
            "Variable names starting and ending with double underscores (like `__logp__`) are reserved for internal use. " *
            "Found the following reserved variable names in your model:\n" *
            "`$(join(bad_variable_names, "`, `"))`\n" *
            "Please rename these variables to avoid conflicts with internal functionality.",
        )
    end
    return nothing
end

function _generate_lowered_model_def(
    model_def::Expr,
    g::JuliaBUGS.BUGSGraph,
    evaluation_env::NamedTuple;
    diagnostics::Vector{String}=String[],
    generated_quantities::Union{Nothing,Set{<:VarName}}=nothing,
    fixed_parameters::Set{<:VarName}=Set{VarName}(),
    eval_module::Module=JuliaBUGS,
    sorted_nodes_out::Union{Nothing,Vector{VarName}}=nothing,
)
    __check_for_reserved_names(model_def)
    stmt_to_stmt_id = _build_stmt_to_stmt_id(model_def)
    stmt_id_to_stmt = _build_stmt_id_to_stmt(stmt_to_stmt_id)
    var_to_stmt_id = _build_var_to_stmt_id(model_def, g, evaluation_env, stmt_to_stmt_id)
    stmt_id_to_var = _build_stmt_id_to_var(var_to_stmt_id)
    coarse_graph = _build_coarse_dep_graph(g, stmt_to_stmt_id, var_to_stmt_id)
    # Remove transformed data before fissioning
    model_def_removed_transformed_data = _copy_and_remove_stmt_with_degree_0(
        model_def, stmt_to_stmt_id, coarse_graph
    )
    # Fully fission now so we can reason about each statement's loop nest
    fissioned_stmts = _fully_fission_loop(
        model_def_removed_transformed_data, stmt_to_stmt_id, evaluation_env
    )
    # If there are cycles at the coarse statement level, try to resolve them
    # by analyzing fine-grained dependence vectors. If all cycles are
    # loop-carried with lexicographically non-negative distances within
    # the same loop nest, they are sequentially valid and we can either
    # drop those edges (self or cross-statement) or fuse statements into
    # a single loop with per-iteration ordering.
    ordering_graph, all_deps_valid, unfusable = _build_ordering_graph_via_dependence_vectors(
        g, coarse_graph, var_to_stmt_id; diagnostics=diagnostics
    )
    # If dependence analysis found a negative dependence, abort immediately.
    # Negative dependences mean the model cannot be executed sequentially.
    if !all_deps_valid
        if !isempty(diagnostics)
            @warn "Source generation aborted due to unsafe/corner-case dependencies\n - $(join(diagnostics, "\n - "))"
        end
        return nothing, nothing
    end
    sorted_stmt_units = nothing
    if Graphs.is_cyclic(ordering_graph)
        # Try to resolve remaining cycles by loop fusion within identical loop nests.
        stmt_units = _attempt_resolve_cycles_via_loop_fusion(
            g,
            ordering_graph,
            var_to_stmt_id,
            fissioned_stmts,
            stmt_to_stmt_id;
            diagnostics=diagnostics,
        )
        if stmt_units === nothing
            if !isempty(diagnostics)
                @warn "Source generation aborted due to unsafe/corner-case dependencies\n - $(join(diagnostics, "\n - "))"
            end
            return nothing, nothing
        end
        sorted_stmt_units = _sort_fissioned_stmts_by_stmt_units(
            stmt_units, fissioned_stmts, stmt_to_stmt_id
        )
    else
        # Use the filtered ordering graph (with loop-carried non-negative
        # dependences removed) to sort fissioned statements.
        sorted_stmt_units = [
            [stmt] for
            stmt in _sort_fissioned_stmts(ordering_graph, fissioned_stmts, stmt_to_stmt_id)
        ]
    end
    reconstructed_model_def = _reconstruct_model_def_from_stmt_units(
        sorted_stmt_units, stmt_to_stmt_id, unfusable
    )
    sorted_nodes = if reconstructed_model_def === nothing
        nothing
    else
        _generated_graph_nodes_in_order(
            reconstructed_model_def,
            g,
            evaluation_env,
            stmt_to_stmt_id,
            var_to_stmt_id,
            stmt_id_to_stmt,
        )
    end
    if isnothing(sorted_nodes)
        push!(diagnostics, "Generated statement order violates the node graph")
        return nothing, nothing
    end
    isnothing(sorted_nodes_out) || append!(sorted_nodes_out, sorted_nodes)
    induction_variable_values = _var_to_loop_vars(model_def, evaluation_env)
    fixed_parameter_vars = Set{VarName}(fixed_parameters)
    generated_quantity_vars = if generated_quantities === nothing
        Set(
            Model.GraphEvaluationData(
                g; fixed_parameters=fixed_parameter_vars
            ).generated_quantities,
        )
    else
        generated_quantities
    end
    var_types = __determine_var_types(
        g,
        stmt_id_to_var,
        stmt_id_to_stmt,
        induction_variable_values,
        generated_quantity_vars,
        fixed_parameter_vars,
    )
    lowered_model_def = _lower_model_def_to_represent_observe_stmts(
        reconstructed_model_def, stmt_to_stmt_id, var_types, evaluation_env
    )
    return __cast_array_indices_to_Int(__pin_model_calls(lowered_model_def, eval_module)),
    reconstructed_model_def
end

# Generated bookkeeping resolves in JuliaBUGS. Model calls, including the root of a
# qualified name, must instead resolve where the graph's node functions run. Loop ranges
# and `if` guards are JuliaBUGS scaffolding, so only loop bounds and branches are pinned.
function __pin_model_calls(expr, eval_module::Module)
    pin(x) = __pin_model_calls(x, eval_module)
    expr isa Expr || return expr
    if Meta.isexpr(expr, :for) # `for i = l:h`, as written by `__gen_loop_expr`
        loop_var, range = expr.args[1].args
        range = Expr(:call, range.args[1], map(pin, range.args[2:end])...)
        return Expr(:for, Expr(:(=), loop_var, range), pin(expr.args[2]))
    elseif Meta.isexpr(expr, (:if, :elseif))
        return Expr(expr.head, expr.args[1], map(pin, expr.args[2:end])...)
    end
    args = Any[pin(arg) for arg in expr.args]
    # `~` and `≂` still mark parameter and observation statements.
    if Meta.isexpr(expr, (:call, :.)) && args[1] isa Symbol && args[1] ∉ (:~, :≂)
        args[1] = GlobalRef(eval_module, args[1])
    end
    return Expr(expr.head, args...)
end

function __cast_array_indices_to_Int(expr)
    return MacroTools.postwalk(expr) do sub_expr
        if @capture(sub_expr, v_[indices__])
            new_indices = Any[]
            for index in indices
                if index isa Int
                    push!(new_indices, index)
                elseif index isa Symbol || Meta.isexpr(index, :ref) # cast to Int if it's a variable
                    push!(new_indices, Expr(:call, :Int, index))
                else # function and range are not casted
                    push!(new_indices, index)
                end
            end
            return Expr(:ref, v, new_indices...)
        end
        return sub_expr
    end
end

struct CollectLoopInductionVariableValues{ET} <: CompilerPass
    env::ET
    induction_variable_values::Dict{VarName,NamedTuple}
end

function CollectLoopInductionVariableValues(env::NamedTuple)
    return CollectLoopInductionVariableValues(env, Dict{VarName,NamedTuple}())
end

function analyze_statement(
    pass::CollectLoopInductionVariableValues, expr::Expr, loop_variables::NamedTuple
)
    lhs_expression = is_deterministic(expr) ? expr.args[1] : expr.args[2]
    merged_env = merge(pass.env, loop_variables)
    simplified_lhs = simplify_lhs(merged_env, lhs_expression)
    varname = if simplified_lhs isa Symbol
        VarName{simplified_lhs}()
    else
        symbol, indices... = simplified_lhs
        VarName{symbol}(AbstractPPL.Index((indices...,), (;)))
    end
    return pass.induction_variable_values[varname] = loop_variables
end

function _var_to_loop_vars(model_def, evaluation_env)
    pass = CollectLoopInductionVariableValues(evaluation_env)
    analyze_block(pass, model_def)
    return pass.induction_variable_values
end

function __determine_var_types(
    g::JuliaBUGS.BUGSGraph,
    stmt_id_to_var,
    stmt_id_to_stmt,
    induction_variable_values,
    generated_quantities,
    fixed_parameters,
)
    # For each statement, collect the loop-variable values of each variable category:
    # (observed, model_parameter, generated_quantity, deterministic, fixed_parameter).
    var_types = [([], [], [], [], []) for _ in 1:length(stmt_id_to_stmt)]
    for stmt_id in keys(stmt_id_to_stmt)
        if !haskey(stmt_id_to_var, stmt_id)
            continue
        end
        vars = stmt_id_to_var[stmt_id]
        for var in vars
            var_type = __variable_type(g, var, generated_quantities, fixed_parameters)
            if var_type == :observed
                push!(var_types[stmt_id][1], induction_variable_values[var])
            elseif var_type == :model_parameter
                push!(var_types[stmt_id][2], induction_variable_values[var])
            elseif var_type == :generated_quantity
                push!(var_types[stmt_id][3], induction_variable_values[var])
            elseif var_type == :fixed_parameter
                push!(var_types[stmt_id][5], induction_variable_values[var])
            else
                push!(var_types[stmt_id][4], induction_variable_values[var])
            end
        end
    end
    return var_types
end

function __variable_type(
    g::JuliaBUGS.BUGSGraph, var, generated_quantities, fixed_parameters
)
    if g[var].is_stochastic && g[var].is_observed
        return :observed
    elseif var in fixed_parameters
        return :fixed_parameter
    elseif var in generated_quantities
        # Outside the target closure: stochastic ones are forward-sampled and
        # deterministic ones are recomputed in post-processing, so neither belongs in
        # the log density.
        return :generated_quantity
    elseif g[var].is_stochastic
        return :model_parameter
    else
        return :deterministic
    end
end

## transform AST to log density computation code

function _gen_log_density_computation_function_expr(model_def, evaluation_env)
    indexed_writes = Set{Symbol}()
    body = __gen_logp_density_function_body_exprs(model_def.args, indexed_writes)
    # Explicit property names survive hygienic local-variable renaming.
    unpacking_exprs = map(keys(evaluation_env)) do var
        value = :(__evaluation_env__.$var)
        # Indexed writes need a call-local buffer. Keep any observed or fixed elements
        # of that array; arrays that are only read can stay shared with the model.
        if var in indexed_writes
            value = :($(GlobalRef(Base, :copy))($value))
        end
        return :($var = $value)
    end
    return MacroTools.@q function (__evaluation_env__, __flattened_values__)
        $(unpacking_exprs...)
        __logp__ = 0.0
        __current_idx__ = 1
        $(body...)

        @assert __current_idx__ == length(__flattened_values__) + 1
        return __logp__
    end
end

function __gen_logp_density_function_body_exprs(stmts::Vector, indexed_writes)
    exprs = Expr[]
    for stmt in stmts
        if Meta.isexpr(stmt, :(=))
            push!(exprs, __gen_assignment(stmt.args..., indexed_writes))
        elseif Meta.isexpr(stmt, :call)
            if stmt.args[1] == :~
                push!(exprs, __gen_model_parameter_exprs(stmt, indexed_writes).args...)
            else
                push!(exprs, __gen_observe_exprs(stmt))
            end
        elseif Meta.isexpr(stmt, :for)
            new_body = __gen_logp_density_function_body_exprs(
                stmt.args[2].args, indexed_writes
            )
            new_for = Expr(:for, stmt.args[1], Expr(:block, new_body...))
            push!(exprs, new_for)
        elseif Meta.isexpr(stmt, :if)
            new_if = _handle_if_expr(stmt, indexed_writes)
            push!(exprs, new_if)
        elseif Meta.isexpr(stmt, :block)
            # Flatten nested blocks (e.g., grouped statements inside loop bodies)
            new_inner = __gen_logp_density_function_body_exprs(stmt.args, indexed_writes)
            append!(exprs, new_inner)
        else
            error("Unsupported statement: $stmt")
        end
    end
    return exprs
end

function _handle_if_expr(stmt, indexed_writes)
    cond_expr = stmt.args[1]
    then_expr = stmt.args[2]
    elseif_or_else_expr = length(stmt.args) == 3 ? stmt.args[3] : nothing

    new_then_body = __gen_logp_density_function_body_exprs(then_expr.args, indexed_writes)
    new_then_block = Expr(:block, new_then_body...)
    new_else_block = _handle_else_expr(elseif_or_else_expr, indexed_writes)
    return Expr(:if, cond_expr, new_then_block, new_else_block)
end

function _handle_else_expr(expr, indexed_writes)
    if expr === nothing # no else clause 
        return nothing
    elseif Meta.isexpr(expr, :elseif)
        return _handle_if_expr(expr, indexed_writes)
    elseif Meta.isexpr(expr, :block) # else
        new_else_body = __gen_logp_density_function_body_exprs(expr.args, indexed_writes)
        return Expr(:block, new_else_body...)
    else
        return expr
    end
end

function __gen_observe_exprs(stmt)
    MacroTools.@capture(stmt, lhs_ ≂ rhs_)
    return MacroTools.@q __logp__ += logpdf($(rhs), $(lhs))
end

function __gen_assignment(lhs, rhs, indexed_writes)
    if Meta.isexpr(lhs, :ref)
        array, indices... = lhs.args
        push!(indexed_writes, array)
        # Match graph mode: widen from the value actually assigned.
        return :($array = $(GlobalRef(BangBang, :setindex!!))($array, $rhs, $(indices...)))
    end
    return :($lhs = $rhs)
end

function __gen_model_parameter_exprs(stmt, indexed_writes)
    MacroTools.@capture(stmt, lhs_ ~ rhs_)
    store = __gen_assignment(lhs, :__value__, indexed_writes)
    return MacroTools.@q begin
        __dist__ = $rhs
        __b__ = Bijectors.bijector(__dist__)
        __b_inv__ = Bijectors.inverse(__b__)
        __transformed_length__ = if __b__ === identity
            length(__dist__)
        else
            length(Bijectors.transformed(__dist__, __b__))
        end
        __reconstructed_value__ = JuliaBUGS.Model.reconstruct(
            __b_inv__,
            __dist__,
            view(
                __flattened_values__,
                (__current_idx__):(__current_idx__ + __transformed_length__ - 1),
            ),
        )
        __current_idx__ += __transformed_length__
        (__value__, __logjac__) = Bijectors.with_logabsdet_jacobian(
            __b_inv__, __reconstructed_value__
        )
        __logprior__ = Distributions.logpdf(__dist__, __value__) + __logjac__
        __logp__ = __logp__ + __logprior__
        $store
    end
end

## Utilities

function show_coarse_graph(
    stmt_id_to_stmt::IdDict{Int,Expr}, coarse_graph::Graphs.SimpleDiGraph
)
    for edge in Graphs.edges(coarse_graph)
        src_stmt = stmt_id_to_stmt[src(edge)]
        dst_stmt = stmt_id_to_stmt[dst(edge)]
        println("$src_stmt -> $dst_stmt")
    end
end

# first call `Graphs.simplecycles(coarse_graph)` to find the cycles in the coarse graph
# then call this function to find the corresponding fine-grained edges
function _find_corresponding_fine_grained_edges(
    g::JuliaBUGS.BUGSGraph,
    var_to_stmt_id::Dict{VarName,Int},
    src_stmt_id::Int,
    dst_stmt_id::Int,
)
    # Find all fine-grained edges that correspond to the coarse edge (src_stmt_id, dst_stmt_id)
    fine_grained_edges = []

    for edge in Graphs.edges(g.graph)
        src_varname = MetaGraphsNext.label_for(g, src(edge))
        dst_varname = MetaGraphsNext.label_for(g, dst(edge))

        # Check if this fine-grained edge maps to the coarse edge we're looking for
        if var_to_stmt_id[src_varname] == src_stmt_id &&
            var_to_stmt_id[dst_varname] == dst_stmt_id
            push!(fine_grained_edges, (src_varname, dst_varname))
        end
    end

    return fine_grained_edges
end

# Determine the lexicographic relation between two iteration vectors (loop vars).
# Returns:
# - :zero       -> loop-independent dependence (same iteration)
# - :positive   -> loop-carried with lexicographically non-negative (and not all zero)
# - :negative   -> lexicographically negative (invalid for sequential order)
# - :unknown    -> cannot compare (different loop nests or empty)
function _lex_dependence_relation(src_lv::NamedTuple, dst_lv::NamedTuple)
    # Require identical loop nests (same keys in the same order)
    src_keys = Tuple(keys(src_lv))
    dst_keys = Tuple(keys(dst_lv))
    if src_keys != dst_keys
        return :unknown
    end
    if length(src_keys) == 0
        return :unknown
    end

    # Compute difference vector dst - src in lexicographic order
    first_nonzero = 0
    for k in src_keys
        d = Int(getfield(dst_lv, k)) - Int(getfield(src_lv, k))
        if d != 0
            first_nonzero = d
            break
        end
    end
    if first_nonzero == 0
        return :zero
    elseif first_nonzero > 0
        return :positive
    else
        return :negative
    end
end

# Classify a fine-grained edge by its dependence vector category
function _classify_fine_edge(g::JuliaBUGS.BUGSGraph, src_vn::VarName, dst_vn::VarName)
    src_lv = g[src_vn].loop_vars
    dst_lv = g[dst_vn].loop_vars
    rel = _lex_dependence_relation(src_lv, dst_lv)
    return rel
end

# Build an ordering graph from the coarse statement graph.
#
# - Self-edges are dropped if ALL their fine edges are positive (loop-carried
#   with non-negative dependence vectors). This safely handles recurrences
#   like x[t] ~ f(x[t-1]).
# - Cross-statement edges are always kept. Cycles among them are resolved
#   later by _attempt_resolve_cycles_via_loop_fusion.
# - If a self-edge has a negative dependence vector, we abort (return ok=false).
function _build_ordering_graph_via_dependence_vectors(
    g::JuliaBUGS.BUGSGraph,
    coarse_graph::Graphs.SimpleDiGraph,
    var_to_stmt_id::Dict{VarName,Int};
    diagnostics::Vector{String}=String[],
)
    ordering_graph = Graphs.SimpleDiGraph(Graphs.nv(coarse_graph))
    unfusable = Set{Tuple{Int,Int}}()

    # Iterate all coarse edges and decide whether to keep them for ordering
    for e in Graphs.edges(coarse_graph)
        src_stmt_id = Graphs.src(e)
        dst_stmt_id = Graphs.dst(e)
        # Every coarse edge was created from at least one fine edge (both are built
        # from the same g.graph and var_to_stmt_id), so fine_edges is never empty.
        fine_edges = _find_corresponding_fine_grained_edges(
            g, var_to_stmt_id, src_stmt_id, dst_stmt_id
        )

        # Check all fine edges to classify the coarse edge
        all_positive = true
        has_negative = false
        has_unknown = false
        for (src_vn, dst_vn) in fine_edges
            rel = _classify_fine_edge(g, src_vn, dst_vn)
            if rel === :negative
                has_negative = true
            elseif rel === :unknown
                has_unknown = true
            end
            if rel !== :positive
                all_positive = false
            end
        end

        # Decision logic based on whether it's a self-edge or cross-statement edge
        if src_stmt_id == dst_stmt_id
            # Self-edge: a negative dependence (e.g., x[t] depends on x[t+1]) is invalid
            if has_negative
                push!(
                    diagnostics,
                    "Negative self-dependence prevents ordering: statement $(src_stmt_id)",
                )
                return ordering_graph, false, unfusable
            end
            # Self-edge: only drop if ALL fine edges are positive (loop-carried)
            # This safely breaks recursion cycles like x[t] ~ f(x[t-1])
            if !all_positive
                Graphs.add_edge!(ordering_graph, src_stmt_id, dst_stmt_id)
            end
        else
            # Cross-statement edge: keep by default. A negative dependence between
            # different statements just means the loops cannot be fused - the source
            # statement's loop must complete all iterations before the destination
            # statement's loop begins. This is handled by keeping the edge.
            Graphs.add_edge!(ordering_graph, src_stmt_id, dst_stmt_id)
            (has_negative || has_unknown) && push!(unfusable, (src_stmt_id, dst_stmt_id))
        end
    end

    return ordering_graph, true, unfusable
end

# Build a mapping from statement id to its fissioned loop nest (tuple of (var, lb, ub)).
function _build_stmt_to_loops_map(fissioned_stmts, stmt_ids)
    stmt_to_loops = Dict{Int,Any}()
    for (loops, stmt) in fissioned_stmts
        sid = stmt_ids[first(stmt)]
        stmt_to_loops[sid] = loops
    end
    return stmt_to_loops
end

_loop_var_names(loops) = map(lvh -> lvh[1], collect(loops))

# Attempt to resolve cycles by fusing statements that:
# - are in the same SCC
# - share identical loop variable names and identical bounds (same loop nest)
# - have no lexicographically negative fine-grained dependences among them
# Ordering inside the fused loop is determined by zero-dependence edges.
# Returns ordered statement groups, or nothing if fusion is unsafe.
function _attempt_resolve_cycles_via_loop_fusion(
    g::JuliaBUGS.BUGSGraph,
    ordering_graph::Graphs.SimpleDiGraph,
    var_to_stmt_id::Dict{VarName,Int},
    fissioned_stmts,
    stmt_ids::IdDict{Expr,Int};
    diagnostics::Vector{String}=String[],
)
    stmt_to_loops = _build_stmt_to_loops_map(fissioned_stmts, stmt_ids)

    # Identify SCCs
    sccs = Graphs.strongly_connected_components(ordering_graph)

    # Track which SCCs we will fuse and their internal orders
    fuseable = Dict{Int,Vector{Int}}() # scc_index => ordered stmt ids inside SCC

    for (scc_idx, nodes) in enumerate(sccs)
        if length(nodes) <= 1
            continue
        end

        # Require all statements in SCC to have identical loop nests (names and bounds)
        loops_first = get(stmt_to_loops, nodes[1], nothing)
        if loops_first === nothing
            push!(diagnostics, "Cannot fuse SCC $(scc_idx): missing loop nest metadata")
            return nothing
        end
        names_first = _loop_var_names(loops_first)
        same_loops = true
        for n in nodes[2:end]
            loops_n = get(stmt_to_loops, n, nothing)
            if loops_n === nothing
                push!(
                    diagnostics,
                    "Cannot fuse SCC $(scc_idx): missing loop nest metadata for statement $(n)",
                )
                return nothing
            end
            if _loop_var_names(loops_n) != names_first || loops_n != loops_first
                same_loops = false
                break
            end
        end
        if !same_loops
            push!(
                diagnostics,
                "Cannot fuse SCC $(scc_idx): statements have different loop nests",
            )
            return nothing
        end

        # Build a subgraph with edges only for zero-dependence (loop-independent) relations
        zero_graph = Graphs.SimpleDiGraph(length(nodes))
        idx_of = Dict(n => i for (i, n) in enumerate(nodes))

        # Check all fine edges among nodes for negativity/unknown; collect zero edges
        for u in nodes, v in nodes
            if u == v
                continue
            end
            # find all fine-grained edges mapping u->v
            fine_edges = _find_corresponding_fine_grained_edges(g, var_to_stmt_id, u, v)
            if isempty(fine_edges)
                continue
            end
            # classify
            has_zero = false
            for (src_vn, dst_vn) in fine_edges
                rel = _classify_fine_edge(g, src_vn, dst_vn)
                if rel === :negative
                    push!(
                        diagnostics,
                        "Cannot fuse SCC $(scc_idx): negative dependence inside SCC ($(u) -> $(v))",
                    )
                    return nothing
                elseif rel === :unknown
                    # Edges across different loop nests or missing loop info
                    # make this SCC unsafe to fuse; abort.
                    push!(
                        diagnostics,
                        "Cannot fuse SCC $(scc_idx): unknown dependence inside SCC ($(u) -> $(v))",
                    )
                    return nothing
                elseif rel === :zero
                    has_zero = true
                end
            end
            if has_zero
                Graphs.add_edge!(zero_graph, idx_of[u], idx_of[v])
            end
        end

        # zero_graph must be acyclic to yield an intra-iteration order
        if Graphs.is_cyclic(zero_graph)
            push!(
                diagnostics,
                "Cannot fuse SCC $(scc_idx): intra-iteration order (zero-dep edges) is cyclic",
            )
            return nothing
        end
        # topological_sort returns all vertex indices; zero_graph has length(nodes) >= 2
        # vertices, so local_order is never empty.
        local_order = [nodes[i] for i in Graphs.topological_sort(zero_graph)]
        fuseable[scc_idx] = local_order
    end

    # If ordering_graph has multi-node SCCs but none were fuseable, we can't resolve.
    # (If all SCCs are size 1, the graph is acyclic and this function shouldn't have
    # been called, but we handle it gracefully by proceeding to cluster expansion.)
    has_multi_node_scc = any(length(nodes) > 1 for nodes in sccs)
    if has_multi_node_scc && isempty(fuseable)
        push!(diagnostics, "Cycles exist but no SCCs could be fused")
        return nothing
    end

    # Build a condensed cluster graph: each SCC becomes a cluster; for fuseable SCCs
    # we will drop internal edges and expand in the computed local order later.
    cluster_graph = Graphs.SimpleDiGraph(length(sccs))
    # Map stmt -> cluster index
    stmt_to_cluster = Dict{Int,Int}()
    for (ci, ns) in enumerate(sccs)
        for n in ns
            stmt_to_cluster[n] = ci
        end
    end
    # Add inter-cluster edges
    for e in Graphs.edges(ordering_graph)
        cu = stmt_to_cluster[Graphs.src(e)]
        cv = stmt_to_cluster[Graphs.dst(e)]
        if cu != cv
            Graphs.add_edge!(cluster_graph, cu, cv)
        end
    end

    # Topologically sort clusters
    cluster_order = Graphs.topological_sort(cluster_graph)
    stmt_units = Vector{Int}[]
    for cid in cluster_order
        nodes = sccs[cid]
        if haskey(fuseable, cid)
            push!(stmt_units, fuseable[cid])
        else
            push!(stmt_units, nodes)
        end
    end
    return stmt_units
end

function _sort_fissioned_stmts_by_stmt_units(stmt_units, fissioned_stmts, stmt_ids)
    by_id = Dict{Int,Any}()
    for (loops, stmt) in fissioned_stmts
        by_id[stmt_ids[first(stmt)]] = (loops, stmt)
    end
    sorted_units = []
    for unit_ids in stmt_units
        unit = []
        for id in unit_ids
            haskey(by_id, id) && push!(unit, by_id[id])
        end
        isempty(unit) || push!(sorted_units, unit)
    end
    return sorted_units
end

struct CollectSortedNodes{ET} <: CompilerPass
    sorted_nodes::Vector{<:VarName}
    sorted_stmts::Vector{Expr}
    env::ET
end

function CollectSortedNodes(env::NamedTuple)
    return CollectSortedNodes(VarName[], Expr[], env)
end

function analyze_statement(pass::CollectSortedNodes, expr::Expr, loop_variables::NamedTuple)
    lhs_expression = is_deterministic(expr) ? expr.args[1] : expr.args[2]
    merged_env = merge(pass.env, loop_variables)
    simplified_lhs = simplify_lhs(merged_env, lhs_expression)
    varname = if simplified_lhs isa Symbol
        VarName{simplified_lhs}()
    else
        symbol, indices... = simplified_lhs
        VarName{symbol}(AbstractPPL.Index((indices...,), (;)))
    end
    push!(pass.sorted_nodes, varname)
    push!(pass.sorted_stmts, expr)
    return nothing
end
