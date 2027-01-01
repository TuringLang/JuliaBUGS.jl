abstract type CompilerPass end

is_deterministic(expr::Expr) = Meta.isexpr(expr, :(=))
is_stochastic(expr::Expr) = Meta.isexpr(expr, :call) && expr.args[1] == :(~)

const FOLDABLE_FUNCTIONS = Set((BUGSPrimitives.BUGS_FUNCTIONS..., :+, :-, :*, :/, :^))

# BUGS requires loop bounds and LHS indices to depend only on data and enclosing
# loops. Resolve them once, before any pass starts computing transformed data.
struct ResolvedStatement
    expr::Expr
    loop_vars::NamedTuple
    name::Symbol
    indices::Tuple{Vararg{Union{Int,UnitRange{Int}}}}
end

function lhs_varname(stmt::ResolvedStatement)
    isempty(stmt.indices) && return VarName{stmt.name}()
    return VarName{stmt.name}(AbstractPPL.Index(stmt.indices, (;)))
end

function analyze_block(pass::CompilerPass, statements::Vector{ResolvedStatement})
    for stmt in statements
        analyze_statement(pass, stmt)
    end
end

function analyze_block(
    pass::CompilerPass,
    expr::Expr,
    loop_vars::NamedTuple=NamedTuple();
    warn_loop_bounds::Ref{Bool}=Ref(false),
)
    return _analyze_block(pass, expr, loop_vars, warn_loop_bounds)
end

# Every loop nest has its own `NamedTuple` type. Specializing on it would compile
# the traversal again for each nest of each model.
Base.@nospecializeinfer function _analyze_block(
    pass::CompilerPass,
    expr::Expr,
    @nospecialize(loop_vars::NamedTuple),
    warn_loop_bounds::Ref{Bool},
)
    if !Meta.isexpr(expr, :block)
        error("The top level expression must be a block.")
    end
    for statement in expr.args
        if is_deterministic(statement) || is_stochastic(statement)
            name, indices = simplify_lhs(pass.env, statement.args[end - 1], loop_vars)
            analyze_statement(pass, ResolvedStatement(statement, loop_vars, name, indices))
        elseif Meta.isexpr(statement, :for)
            loop_var, lb, ub, body = decompose_for_expr(statement)
            lb = Int(simple_arithmetic_eval(pass.env, lb, loop_vars))
            ub = Int(simple_arithmetic_eval(pass.env, ub, loop_vars))
            if lb > ub
                if warn_loop_bounds[]
                    @warn "In BUGS, if the lower bound of for loop is greater than the upper bound, the loop will be skipped."
                    warn_loop_bounds[] = false
                end
            else
                binding = NamedTuple{(loop_var,),Tuple{Int}}
                for loop_var_value in lb:ub
                    _analyze_block(
                        pass,
                        body,
                        merge(loop_vars, binding((loop_var_value,))),
                        warn_loop_bounds,
                    )
                end
            end
        elseif Meta.isexpr(statement, :block)
            # Flatten nested blocks introduced by program reconstruction
            _analyze_block(pass, statement, loop_vars, warn_loop_bounds)
        else
            error("Unsupported expression in top level: $statement")
        end
    end
end

"""
    CollectVariables

This analysis pass instantiates all possible left-hand sides for both deterministic and stochastic 
assignments. Checks include: (1) In a deterministic statement, the left-hand side cannot be 
specified by data; (2) In a stochastic statement, for a multivariate random variable, it cannot be 
partially observed. This pass also returns the sizes of the arrays in the model, determined by the 
largest indices.
"""
struct CollectVariables <: CompilerPass
    env::Dict{Symbol,Any}
    non_data_scalars::Vector{Symbol}
    non_data_array_sizes::OrderedDict{Symbol,Vector{Int}}
    statements::Vector{ResolvedStatement}
end

function CollectVariables(model_def::Expr, data, statements, assignments)
    for var in extract_variables_in_bounds_and_lhs_indices(model_def)
        if !haskey(data, var)
            if var === :(:)
                error(
                    "BUGS language requires explicit range indexing on the LHS, e.g., use `[1:S]` instead of `:`.",
                )
            else
                error(
                    "Variable $var is used in loop bounds or indices but not defined in the data.",
                )
            end
        end
    end

    non_data_scalars = Symbol[]
    non_data_array_sizes = OrderedDict{Symbol,Vector{Int}}()
    for (name, num_dim) in CompilerUtils._model_dimensions(model_def)
        if haskey(data, name)
            if num_dim != 0 && num_dim != ndims(data[name])
                error(
                    "Array variable $name has $num_dim dimensions in the model, but $(ndims(data[name])) dimensions in the data.",
                )
            end
        elseif num_dim == 0
            push!(non_data_scalars, name)
        else
            non_data_array_sizes[name] = zeros(Int, num_dim)
        end
    end

    error_on_undeclared_variables(assignments, non_data_scalars, keys(non_data_array_sizes))

    return CollectVariables(data, non_data_scalars, non_data_array_sizes, statements)
end

function error_on_undeclared_variables(assignments, non_data_scalars, non_data_arrays)
    logical_scalars, stochastic_scalars, logical_arrays, stochastic_arrays = assignments
    for scalar in non_data_scalars
        if scalar ∉ logical_scalars && scalar ∉ stochastic_scalars
            error(
                "Scalar variable $scalar is used in the model, but it is not defined in the model or data.",
            )
        end
    end

    for array in non_data_arrays
        if array ∉ logical_arrays && array ∉ stochastic_arrays
            error(
                "Array variable $array is used in the model, but it is not defined in the model or data.",
            )
        end
    end
end

"""
    evaluate(expr, env)

Evaluate `expr` in the environment `env`.

# Examples
```jldoctest; setup=:(using JuliaBUGS: evaluate)
julia> evaluate(:(x[1]), (x = [1, 2, 3],)) # array indexing is evaluated if possible
1

julia> evaluate(:(x[1] + 1), (x = [1, 2, 3],))
2

julia> evaluate(:(x[1:2]), NamedTuple()) |> Meta.show_sexpr # ranges are evaluated
(:ref, :x, 1:2)

julia> evaluate(:(x[1:2]), (x = [1, 2, 3],))
2-element Vector{Int64}:
 1
 2

julia> evaluate(:(x[1:3]), (x = [1, 2, missing],)) # when evaluate an array, if any element is missing, original expr is returned
:(x[1:3])

julia> evaluate(:(x[y[1] + 1] + 1), NamedTuple()) # if a ref expr can't be evaluated, it's returned as is
:(x[y[1] + 1] + 1)

julia> evaluate(:(sum(x[:])), (x = [1, 2, 3],)) # function calls are evaluated if possible
6

julia> evaluate(:(f(1)), NamedTuple()) # if a function call can't be evaluated, it's returned as is
:(f(1))
```
"""
evaluate(expr, env) = _evaluate(expr, env, (;), nothing)

is_resolved(::Union{Int,Float64}) = true
is_resolved(::AbstractArray{<:Union{Int,Float64}}) = true
is_resolved(::UnitRange) = false
is_resolved(::Any) = false

function lhs_is_resolved(env, stmt::ResolvedStatement)
    value = env[stmt.name]
    isempty(stmt.indices) && return is_resolved(value)
    return _indices_resolved(value, stmt.indices)
end

function _indices_resolved(value, indices)
    eltype(value) === Missing && return false
    Missing <: eltype(value) || return true
    return !any(ismissing, view(value, indices...))
end

function is_specified_by_data(data, var::Symbol)
    haskey(data, var) || return false
    data[var] isa AbstractArray &&
        error("In BUGS, implicit indexing on the LHS is not allowed.")
    return true
end
function is_specified_by_data(data, var::Symbol, indices...)
    haskey(data, var) || return false
    values = @views data[var][indices...]
    return values isa AbstractArray ? any(!ismissing, values) : !ismissing(values)
end

function is_partially_specified_as_data(data, var::Symbol, indices...)
    haskey(data, var) || return false
    values = @views data[var][indices...]
    return values isa AbstractArray && any(ismissing, values) && any(!ismissing, values)
end

function analyze_statement(pass::CollectVariables, stmt::ResolvedStatement)
    (; name, indices, expr) = stmt
    if isempty(indices)
        if is_deterministic(expr) &&
            (haskey(stmt.loop_vars, name) || is_specified_by_data(pass.env, name))
            error("Variable $name is specified by data, can't be assigned to.")
        end
    elseif !haskey(pass.env, name)
        dims = pass.non_data_array_sizes[name]
        for i in eachindex(dims)
            dims[i] = max(dims[i], last(indices[i]))
        end
    elseif is_deterministic(expr)
        if is_specified_by_data(pass.env, name, indices...)
            error(
                "$name[$(join(indices, ", "))] is (are) specified by data, can't be assigned to.",
            )
        end
    elseif is_partially_specified_as_data(pass.env, name, indices...)
        error(
            "$name[$(join(indices, ", "))] partially observed, not allowed, rewrite so that the variables are either all observed or all unobserved.",
        )
    end
    push!(pass.statements, stmt)
    return nothing
end

function post_process(pass::CollectVariables)
    return pass.non_data_scalars, pass.non_data_array_sizes
end

"""
    CheckRepeatedAssignments

BUGS generally forbids the same variable (scalar or array location) to appear more than once. The only exception
is when a variable appear exactly twice: one for logical assignment and one for stochastic assignment, and the variable
must be a transformed data.

In this pass, we check the following cases:
- A variable appear on the LHS of multiple logical assignments
- A variable appear on the LHS of multiple stochastic assignments
- Scalars appear on the LHS of both logical and stochastic assignments

The exceptional case will be checked after `DataTransformation` pass.
"""
struct CheckRepeatedAssignments <: CompilerPass
    env::Dict{Symbol,Any}
    overlap_scalars::Tuple{Vararg{Symbol}}
    logical_assignment_trackers::Dict{Symbol,BitArray}
    stochastic_assignment_trackers::Dict{Symbol,BitArray}
end

function CheckRepeatedAssignments(
    model_def::Expr,
    data,
    non_data_array_sizes,
    assignments=CompilerUtils._assigned_variables(model_def),
)
    logical_scalars, stochastic_scalars, logical_arrays, stochastic_arrays = assignments

    overlap_scalars = Tuple(intersect(logical_scalars, stochastic_scalars))

    logical_assignment_trackers = Dict{Symbol,BitArray}()
    stochastic_assignment_trackers = Dict{Symbol,BitArray}()

    for (arrays, trackers) in (
        (logical_arrays, logical_assignment_trackers),
        (stochastic_arrays, stochastic_assignment_trackers),
    )
        for v in arrays
            dims = haskey(data, v) ? size(data[v]) : non_data_array_sizes[v]
            trackers[v] = falses(dims...)
        end
    end

    return CheckRepeatedAssignments(
        data isa NamedTuple ? Dict{Symbol,Any}(pairs(data)) : data,
        overlap_scalars,
        logical_assignment_trackers,
        stochastic_assignment_trackers,
    )
end

function analyze_statement(pass::CheckRepeatedAssignments, stmt::ResolvedStatement)
    isempty(stmt.indices) && return nothing
    trackers = if is_deterministic(stmt.expr)
        pass.logical_assignment_trackers
    else
        pass.stochastic_assignment_trackers
    end
    return set_assignment_tracker!(trackers[stmt.name], stmt.name, stmt.indices)
end

function set_assignment_tracker!(tracker, v, indices)
    assigned = view(tracker, indices...)
    any(assigned) && error("$v already assigned at indices $indices")
    fill!(assigned, true)
    return nothing
end

function post_process(pass::CheckRepeatedAssignments)
    suspect_arrays = Dict{Symbol,BitArray}()
    overlap_arrays = intersect(
        keys(pass.logical_assignment_trackers), keys(pass.stochastic_assignment_trackers)
    )
    for v in overlap_arrays
        conflicts =
            pass.logical_assignment_trackers[v] .& pass.stochastic_assignment_trackers[v]
        any(conflicts) && (suspect_arrays[v] = conflicts)
    end
    return pass.overlap_scalars, suspect_arrays
end

const Dependency = Union{Symbol,Tuple{Symbol,Vararg{Int}}}

"""
    DataTransformation

Fold deterministic assignments that depend only on data. When a value is missing,
wait for that scalar or array element instead of rescanning the model. A statement
waits for just one input at a time: retrying it can expose a new dependency, for
instance when a previously unknown index becomes available.
"""
mutable struct DataTransformation <: CompilerPass
    env::Dict{Symbol,Any}
    already_warned::Bool
    blocked_on::Union{Nothing,Dependency}
    waiting::Dict{Dependency,Vector{Int}}
    ready::BitVector
    deferred::Vector{Int}
    last_ready::Int
end

function DataTransformation(env, n)
    return DataTransformation(
        env, false, nothing, Dict{Dependency,Vector{Int}}(), falses(n), Int[], 0
    )
end

function analyze_block(pass::DataTransformation, statements::Vector{ResolvedStatement})
    for (i, stmt) in pairs(statements)
        analyze_statement(pass, stmt, i)
    end
    # Preserve source order when several loop iterations assign the same scalar.
    # Only revisit woken statements, including later ones woken during this sweep.
    while !isempty(pass.deferred)
        i, pass.last_ready = extrema(pass.deferred)
        empty!(pass.deferred)
        while true
            pass.ready[i] = false
            analyze_statement(pass, statements[i], i)
            i == pass.last_ready && break
            i = findnext(pass.ready, i + 1)
        end
    end
end

function analyze_statement(pass::DataTransformation, stmt::ResolvedStatement, i::Int)
    is_deterministic(stmt.expr) || return nothing
    lhs_is_resolved(pass.env, stmt) && return nothing
    pass.blocked_on = nothing
    rhs = _evaluate(stmt.expr.args[end], pass.env, stmt.loop_vars, pass)
    if !is_resolved(rhs)
        if !isnothing(pass.blocked_on)
            push!(get!(Vector{Int}, pass.waiting, pass.blocked_on), i)
        end
        return nothing
    end

    (; name, indices) = stmt
    if !pass.already_warned
        displayed_lhs = isempty(indices) ? name : "$name[$(join(indices, ", "))]"
        @warn """
        Variables that can be directly computed from data are considered 'transformed data' in BUGS.
        These variables won't appear in the probabilistic graph.
        In this model, '$(displayed_lhs)' is one such variable.
        There may be others, but this warning is only shown once.
        If you're not working with existing BUGS programs, consider pre-computing these variables in Julia for efficiency.
        """
        pass.already_warned = true
    end
    if isempty(indices)
        pass.env[name] = rhs
        wake_dependents!(pass, name, i)
    else
        pass.env[name] = BangBang.setindex!!(pass.env[name], rhs, indices...)
        if !isempty(pass.waiting)
            for index in Iterators.product(indices...)
                wake_dependents!(pass, (name, index...), i)
            end
        end
    end
    return nothing
end

function wake_dependents!(pass, key, i)
    dependents = pop!(pass.waiting, key, nothing)
    isnothing(dependents) && return nothing
    for j in dependents
        pass.ready[j] = true
        if j <= i
            push!(pass.deferred, j)
        else
            pass.last_ready = max(pass.last_ready, j)
        end
    end
    return nothing
end

"""
    evaluate_and_track_dependencies(var, env)

Return the value of `var` and its unresolved dependencies in first-use order.
Array dependencies include their indices. An unknown index can read any element
along its dimension.

# Examples
```jldoctest; setup = :(using JuliaBUGS: evaluate_and_track_dependencies)
julia> evaluate_and_track_dependencies(:(x[a]), (x=[missing, missing], a = missing))
(missing, (:a, (:x, 1:2)))

julia> evaluate_and_track_dependencies(:(x[a]), (x=[missing, missing], a = 1))
(missing, ((:x, 1),))

julia> evaluate_and_track_dependencies(:(x[y[1]+1]+a+1), (x=[missing, missing], y = [missing, missing], a = missing))
(missing, ((:y, 1), (:x, 1:2), :a))

julia> evaluate_and_track_dependencies(:(x[a, b]), (x = [1 2 3; 4 5 6], a = missing, b = missing))
(missing, (:a, :b, (:x, 1:2, 1:3)))

julia> evaluate_and_track_dependencies(:(getindex(x[1:2, 1:3], a, b)), (x = [1 2 3; 4 5 6], a = missing, b = missing))
(missing, (:a, :b))

julia> evaluate_and_track_dependencies(:(getindex(x[1:2, 1:3], 1, 1)), (x = [1 2 3; 4 5 6], a = missing, b = missing))
(1, ())

julia> evaluate_and_track_dependencies(:(getindex(x[1:2, 1:3], a, b)), (x = [1 2 missing; 4 5 6], a = missing, b = missing))
(missing, ((:x, 1:2, 1:3), :a, :b))
```
"""
function evaluate_and_track_dependencies(var, env)
    deps = Any[]
    value = _evaluate(var, env, (;), deps)
    return value, Tuple(unique!(deps))
end

# Only `evaluate` builds partially evaluated expressions. Propagation stops at
# the first unknown input, while graph construction needs every possible parent.
# Each loop nest has its own `NamedTuple` type, so nothing here specializes on it.
Base.@nospecializeinfer function _evaluate(
    @nospecialize(expr),
    env,
    @nospecialize(loop_vars::NamedTuple),
    tracker,
    need_value::Bool=true,
)
    if expr isa Symbol
        expr === :(:) && return Colon()
        expr in (:nothing, :missing, :Inf) && return expr
        isdefined(loop_vars, expr) && return getfield(loop_vars, expr)
        value = get(env, expr, missing)
        ismissing(value) || return value
        track_dependency!(tracker, expr, ())
        return expr
    elseif !(expr isa Expr)
        return expr
    elseif Meta.isexpr(expr, :ref)
        name = expr.args[1]::Symbol
        indices = Vector{Any}(undef, length(expr.args) - 1)
        for i in eachindex(indices)
            index = _evaluate(expr.args[i + 1], env, loop_vars, tracker)
            indices[i] = index isa Float64 ? Int(index) : index
        end
        return evaluate_ref(tracker, name, get(env, name, nothing), indices, need_value)
    elseif !Meta.isexpr(expr, :call)
        error("Unsupported expression: $expr")
    end

    # The edge pass needs actual values only inside indices. Do not build argument
    # arrays or evaluate the distribution and arithmetic calls around those refs.
    if !need_value
        for i in 2:length(expr.args)
            _evaluate(expr.args[i], env, loop_vars, tracker, false)
        end
        return missing
    end
    f = expr.args[1]
    args = Vector{Any}(undef, length(expr.args) - 1)
    resolved = true
    for i in eachindex(args)
        args[i] = _evaluate(expr.args[i + 1], env, loop_vars, tracker)
        if !is_resolved(args[i])
            tracker isa DataTransformation && return missing
            resolved = false
        end
    end
    if resolved
        if f === :(:)
            return Int(args[1]):Int(args[2])
        elseif f in FOLDABLE_FUNCTIONS
            return getfield(BUGSPrimitives, f)(args...)
        elseif f === :getindex && tracks_every_parent(tracker)
            return getindex(args...)
        end
    end
    return isnothing(tracker) ? Expr(:call, f, args...) : missing
end

tracks_every_parent(tracker) = false
tracks_every_parent(::Vector) = true

# `indices` is empty for a scalar.
track_dependency!(::Nothing, name, indices) = nothing
function track_dependency!(deps::Vector, name, indices)
    return push!(deps, isempty(indices) ? name : (name, indices...))
end
function track_dependency!(pass::DataTransformation, name, indices)
    if isnothing(pass.blocked_on)
        pass.blocked_on = isempty(indices) ? name : (name, indices...)
    end
    return nothing
end

function evaluate_ref(tracker, name, @nospecialize(array), indices::Vector{Any}, need_value)
    if !isnothing(array) && all(i -> i isa Union{Int,UnitRange{Int},Colon}, indices)
        for (i, index) in pairs(indices)
            if !(index isa Colon) && last(index) > size(array, i)
                error(
                    "Variable $name[$(join(indices, ", "))] is used in the model, but it or its elements are not defined in the model or data.",
                )
            end
        end
        if !need_value
            # Only unresolved references contribute graph edges. Avoid materializing
            # slices, especially data matrices shared by every loop iteration.
            checkbounds(array, indices...)
            if Missing <: eltype(array) &&
                (!all(i -> i isa Int, indices) || ismissing(array[indices...]))
                track_dependency!(tracker, name, indices)
            end
            return missing
        end
        value = array[indices...]
        is_resolved(value) && return value
        if ismissing(value) || tracks_every_parent(tracker)
            track_dependency!(tracker, name, indices)
        end
    elseif tracks_every_parent(tracker)
        possible = Any[
            index isa Int ? index : (1:size(array, i)) for (i, index) in pairs(indices)
        ]
        track_dependency!(tracker, name, possible)
    end
    return isnothing(tracker) ? Expr(:ref, name, indices...) : missing
end

struct StatementFunction
    args::Tuple{Vararg{Symbol}}
    expr::Expr
    func::_OpaqueClosureFunction
    is_censored::Bool

    function StatementFunction(statement::Expr, env, eval_module::Module)
        lhs, rhs = statement.args[end - 1], statement.args[end]
        args, body = make_function_expr(lhs, rhs, env)
        func = _make_opaque_closure(body, eval_module)
        censored =
            is_stochastic(statement) && _calls(rhs, BUGSPrimitives.censored, eval_module)
        return new(args, body, func, censored)
    end
end

"""
    AddVertices

Create one vertex per non-folded assignment. Iterations of a statement share the
same function but retain their own loop variables and observation status.
"""
struct AddVertices{G<:BUGSGraph} <: CompilerPass
    env::Dict{Symbol,Any}
    g::G
    vertex_id_tracker::Dict{Symbol,Union{Int,Array{Int}}}
    # The vertex each assignment defines. Parents are added once every ID is known.
    assignments::Vector{Tuple{Int,Expr,NamedTuple}}
    functions::IdDict{Expr,StatementFunction}
    eval_module::Module
end

function AddVertices(eval_env::NamedTuple, eval_module::Module=Main)
    return AddVertices(
        Dict{Symbol,Any}(pairs(eval_env)),
        MetaGraph(DiGraph(), VarName, NodeInfo),
        Dict{Symbol,Union{Int,Array{Int}}}(),
        Tuple{Int,Expr,NamedTuple}[],
        IdDict{Expr,StatementFunction}(),
        eval_module,
    )
end

# Whether `rhs` calls `f`, with the callee looked up where the node functions run: under
# `@model` that is the caller's module, where `censored` can be `Distributions.censored`.
function _calls(rhs, f, eval_module::Module)
    Meta.isexpr(rhs, :call) && rhs.args[1] isa Symbol || return false
    callee = rhs.args[1]
    return isdefined(eval_module, callee) && getglobal(eval_module, callee) === f
end

"""
    make_function_expr(lhs, rhs, env)

Generate a function expression for the given right-hand side expression `rhs`. The generated function will take
a `NamedTuple` as its argument, which contains the values of the variables used in `rhs`.

# Examples
```jldoctest; setup = :(using JuliaBUGS: make_function_expr)
julia> make_function_expr(:(x[a, b]), :(x[a, b] + 1), (x = [1 2 3; 4 5 6], a = missing, b = missing))
((:a, :b, :x), :(function (evaluation_env, loop_vars)
      (; a, b, x) = evaluation_env
      (;) = loop_vars
      return x[Int(a), Int(b)] + 1
  end))

julia> make_function_expr(:(x[a, b]), :(x[a, b] + 1), (;x = [1 2 3; 4 5 6]))
((:a, :b, :x), :(function (evaluation_env, loop_vars)
      (; x) = evaluation_env
      (; a, b) = loop_vars
      return x[Int(a), Int(b)] + 1
  end))
```
"""
function make_function_expr(lhs, rhs, env)
    args = keys(CompilerUtils._variable_dimensions(rhs, ()))
    loop_vars, variables = Symbol[], Symbol[]
    for arg in args
        push!(haskey(env, arg) ? variables : loop_vars, arg)
    end

    unpacking_expr = :((; $(variables...),) = evaluation_env)
    unpacking_loop_vars_expr = :((; $(loop_vars...),) = loop_vars)
    func_body = __cast_array_indices_to_Int(rhs)

    return Tuple(args), MacroTools.@q function (evaluation_env, loop_vars)
        $(unpacking_expr)
        $(unpacking_loop_vars_expr)
        return $(func_body)
    end
end

function analyze_statement(pass::AddVertices, stmt::ResolvedStatement)
    (; expr, name, indices) = stmt
    stochastic = is_stochastic(expr)
    observed = lhs_is_resolved(pass.env, stmt)
    !stochastic && observed && return nothing

    # A loop that repeats a statement without indexing its LHS defines the same
    # variable again: keep the first vertex, and the parents of every iteration.
    code = isempty(indices) ? get(pass.vertex_id_tracker, name, 0)::Int : 0
    if iszero(code)
        # Delay eval until the first actual vertex: a skipped loop or a transformed
        # data statement needs no Julia function at all.
        f = get!(pass.functions, expr) do
            StatementFunction(expr, pass.env, pass.eval_module)
        end
        node = NodeInfo(
            stochastic, observed, f.is_censored, f.expr, f.func, f.args, stmt.loop_vars
        )
        code = add_node!(pass.g, lhs_varname(stmt), node)
        if isempty(indices)
            pass.vertex_id_tracker[name] = code
        else
            # Overlaps between array assignments have already been checked.
            ids = get!(pass.vertex_id_tracker, name) do
                zeros(Int, size(pass.env[name]))
            end
            fill!(view(ids, indices...), code)
        end
    end
    push!(pass.assignments, (code, expr, stmt.loop_vars))
    return nothing
end

# MetaGraphsNext compiles `add_vertex!` and `add_edge!` again for each label type, and
# every model variable has its own `VarName` type. Insert by integer code and keep
# the directed MetaGraph's label and metadata dictionaries in sync here.
Base.@nospecializeinfer function add_node!(
    g::BUGSGraph, @nospecialize(vn::VarName), node::NodeInfo
)
    add_vertex!(g.graph)
    code = nv(g.graph)
    @inline setindex!(g.vertex_labels, vn, code)
    @inline setindex!(g.vertex_properties, (code, node), vn)
    return code
end

function add_dependency!(g::BUGSGraph, src::Int, dst::Int)
    if src != dst && add_edge!(g.graph, src, dst)
        labels = (label_for(g, src), label_for(g, dst))
        @inline setindex!(g.edge_data, nothing, labels)
    end
    return nothing
end

# Collects the parents of one vertex while `_evaluate` walks its statement.
struct ParentTracker{G<:BUGSGraph}
    pass::AddVertices{G}
    dst::Int
    expr::Expr
end

tracks_every_parent(::ParentTracker) = true

# A dependency can refer to a later statement, so this runs after every vertex exists.
function add_edges!(pass::AddVertices)
    for (dst, expr, loop_vars) in pass.assignments
        tracker = ParentTracker(pass, dst, expr)
        _evaluate(expr.args[end], pass.env, loop_vars, tracker, false)
    end
    return nothing
end

function track_dependency!(tracker::ParentTracker, name, indices)
    (; pass, dst, expr) = tracker
    if isempty(indices)
        src = pass.vertex_id_tracker[name]
        src isa Int || error("$name is an array, but referenced as a scalar at $expr")
        add_dependency!(pass.g, src, dst)
    else
        ids = get(pass.vertex_id_tracker, name, nothing)
        add_array_dependencies!(
            pass.g, dst, ids, pass.env[name], name, Tuple(indices), expr
        )
    end
    return nothing
end

function add_array_dependencies!(g, dst, ids, values, name, indices, expr)
    ranges = to_indices(values, indices)
    for idx in Iterators.product(ranges...)
        src = isnothing(ids) ? 0 : ids[idx...]
        if !iszero(src)
            add_dependency!(g, src, dst)
        elseif ismissing(values[idx...])
            error(
                "Variable $name[$(join(indices, ", "))] is referenced, but not defined, at $expr.",
            )
        end
    end
    return nothing
end
