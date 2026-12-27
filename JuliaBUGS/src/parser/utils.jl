module CompilerUtils

using OrderedCollections: OrderedDict, OrderedSet

export create_eval_env,
    concretize_eval_env,
    decompose_for_expr,
    extract_variable_names_and_numdims,
    extract_variables_in_bounds_and_lhs_indices,
    extract_variables_assigned_to,
    concretize_colon_indexing,
    simplify_lhs,
    simple_arithmetic_eval

"""
    create_eval_env(non_data_scalars, non_data_array_sizes, data)

Construct the compiler's mutable environment. Keep it as a dictionary while
variables change type, then build the model's `NamedTuple` in `concretize_eval_env`.

Arrays given by data will only be copied if they contain `missing` values. This copy behavior ensures 
that the evaluation environment is a self-contained snapshot, avoiding unintended side effects on the input data.

Variables not given by data will be assigned `missing` values.
"""
Base.@nospecializeinfer function create_eval_env(
    non_data_scalars, non_data_array_sizes, @nospecialize(data::NamedTuple)
)
    eval_env = Dict{Symbol,Any}()
    for k in keys(data)
        v = getfield(data, k)
        if v isa AbstractArray
            if Base.nonmissingtype(eltype(v)) === eltype(v)
                eval_env[k] = v
            elseif eltype(v) === Missing
                eval_env[k] = fill(missing, size(v)...)
            else
                eval_env[k] = copy(v)
            end
        else
            eval_env[k] = v
        end
    end

    for s in non_data_scalars
        eval_env[s] = missing
    end

    for (a, dims) in non_data_array_sizes
        eval_env[a] = fill(missing, dims...)
    end

    return eval_env
end

"""
    concretize_eval_env(eval_env)

Return the model environment as a `NamedTuple`, narrowing the element type of
arrays that no longer contain missing values.

# Examples
```jldoctest; setup = :(using JuliaBUGS.Parser.CompilerUtils: concretize_eval_env)
julia> concretize_eval_env((a = Union{Missing,Int}[1, 2, 3],))
(a = [1, 2, 3],)

```
"""
function concretize_eval_env(eval_env)
    return NamedTuple(k => _concretize_value(v) for (k, v) in pairs(eval_env))
end

_concretize_value(v) = v
function _concretize_value(v::AbstractArray{T}) where {T}
    if Missing <: T && T !== Missing && !any(ismissing, v)
        return convert(AbstractArray{Base.nonmissingtype(T)}, v)
    end
    return v
end

"""
    decompose_for_expr(expr::Expr)

Decompose a for-loop expression into its components. The function returns four items: the 
loop variable, the lower bound, the upper bound, and the body of the loop.

# Examples
```jldoctest; setup = :(using JuliaBUGS.Parser.CompilerUtils: decompose_for_expr; using MacroTools)
julia> ex = MacroTools.@q for i in 1:3
           x[i] = i
           for j in 1:3
               y[i, j] = i + j
           end
       end;

julia> loop_var, lb, ub, body = decompose_for_expr(ex);

julia> loop_var
:i

julia> lb
1

julia> ub
3

julia> body == MacroTools.@q begin
           x[i] = i
           for j in 1:3
               y[i, j] = i + j
           end
       end
true
```
"""
@inline function decompose_for_expr(expr::Expr)
    loop_var::Symbol = expr.args[1].args[1]
    lb::Union{Int,Float64,Symbol,Expr} = expr.args[1].args[2].args[2]
    ub::Union{Int,Float64,Symbol,Expr} = expr.args[1].args[2].args[3]
    body::Expr = expr.args[2]
    return loop_var, lb, ub, body
end

"""
    extract_variable_names_and_numdims(expr, excluded)

Extract all the array variable names and number of dimensions from a given simple expression. 

# Examples:
```jldoctest; setup = :(using JuliaBUGS.Parser.CompilerUtils: extract_variable_names_and_numdims)
julia> extract_variable_names_and_numdims(:((a + b) * c), ())
(a = 0, b = 0, c = 0)

julia> extract_variable_names_and_numdims(:((a + b) * c), (:a,))
(b = 0, c = 0)

julia> extract_variable_names_and_numdims(:(a[i]), ())
(a = 1, i = 0)

julia> extract_variable_names_and_numdims(:(a[i]), (:i,))
(a = 1,)

julia> extract_variable_names_and_numdims(42, ())
NamedTuple()

julia> extract_variable_names_and_numdims(:x, (:x,))
NamedTuple()

julia> extract_variable_names_and_numdims(:(x[1, :]), ())
(x = 2,)
```
"""
function extract_variable_names_and_numdims(expr, excluded::Tuple{Vararg{Symbol}})
    return NamedTuple(_variable_dimensions(expr, excluded))
end

function _variable_dimensions(expr, excluded)
    variables = Dict{Symbol,Int}()
    if expr isa Expr
        _collect_dimensions!(variables, expr, excluded)
    elseif expr isa Symbol && expr ∉ excluded && expr ∉ (:missing, :nothing)
        variables[expr] = 0
    end
    return variables
end

# Inspect the normalized AST without rebuilding it. A call's first argument is
# a function name, whereas a reference's first argument names an array.
function _collect_dimensions!(variables, expr::Expr, excluded)
    ref = Meta.isexpr(expr, :ref)
    if ref
        variables[expr.args[1]] = length(expr.args) - 1
    end
    if ref || Meta.isexpr(expr, :call)
        for i in 2:length(expr.args)
            arg = expr.args[i]
            if arg isa Symbol &&
                arg ∉ excluded &&
                (ref ? arg !== :(:) : arg ∉ (:nothing, :missing, :Inf))
                variables[arg] = 0
            end
        end
    end
    for arg in expr.args
        arg isa Expr && _collect_dimensions!(variables, arg, excluded)
    end
    return nothing
end

"""
    extract_variable_names_and_numdims(expr::Expr)
   
Extract all the array variable names and number of dimensions. Inconsistent number of dimensions
will raise an error.

# Example:
```jldoctest; setup = :(using JuliaBUGS.Parser: bugs_top; using JuliaBUGS.Parser.CompilerUtils: extract_variable_names_and_numdims)
extract_variable_names_and_numdims(
    bugs_top(:(begin
        for i in 1:N
            for j in 1:T
                Y[i, j] = _step((var"obs.t"[i] - t[j]) + eps)
                dN[i, j] = Y[i, j] * _step((t[j + 1] - var"obs.t"[i]) - eps) * fail[i]
            end
        end
        for j in 1:T
            for i in 1:N
                dN[i, j] ~ dpois(Idt[i, j])
                Idt[i, j] = Y[i, j] * exp(beta * Z[i]) * dL0[j]
            end
            dL0[j] ~ dgamma(mu[j], c)
            mu[j] = var"dL0.star"[j] * c
            var"S.treat"[j] = pow(exp(-(sum(dL0[1:j]))), exp(beta * -0.5))
            var"S.placebo"[j] = pow(exp(-(sum(dL0[1:j]))), exp(beta * 0.5))
        end
        c = 0.001
        r = 0.1
        for j in 1:T
            var"dL0.star"[j] = r * (t[j + 1] - t[j])
        end
        beta ~ dnorm(0.0, 1.0e-6)
    end))
)

# output

(N = 0, T = 0, Y = 2, var"obs.t" = 1, eps = 0, t = 1, dN = 2, fail = 1, Idt = 2, Z = 1, beta = 0, dL0 = 1, mu = 1, c = 0, var"dL0.star" = 1, var"S.treat" = 1, var"S.placebo" = 1, r = 0)
```
"""
function extract_variable_names_and_numdims(expr::Expr)
    return NamedTuple(_model_dimensions(expr))
end

function _model_dimensions(expr::Expr)
    # Growing a NamedTuple here compiles a new merge for every prefix of the model.
    dimensions = OrderedDict{Symbol,Int}()
    extract_array_ndims_block!(dimensions, expr, Symbol[])
    return dimensions
end

function extract_array_ndims_block!(dimensions, expr::Expr, loop_vars)
    for stmt in expr.args
        if Meta.isexpr(stmt, (:(=), :call))
            extract_array_ndims_expr!(dimensions, stmt.args[end - 1], loop_vars)
            extract_array_ndims_expr!(dimensions, stmt.args[end], loop_vars)
        elseif Meta.isexpr(stmt, :for)
            loop_var, lower, upper, body = decompose_for_expr(stmt)
            extract_array_ndims_expr!(dimensions, lower, loop_vars)
            extract_array_ndims_expr!(dimensions, upper, loop_vars)
            push!(loop_vars, loop_var)
            extract_array_ndims_block!(dimensions, body, loop_vars)
            pop!(loop_vars)
        end
    end
    return nothing
end

function extract_array_ndims_expr!(dimensions, expr, loop_vars)
    for (var, n) in _variable_dimensions(expr, loop_vars)
        if get!(dimensions, var, n) != n
            error("Variable $var has inconsistent dimensions")
        end
    end
    return nothing
end

"""
    extract_variables_in_bounds_and_lhs_indices(expr::Expr)

Extract all the variable names used in the bounds and indices of the arrays in the program.

# Example:
```jldoctest; setup = :(using JuliaBUGS.Parser: bugs_top; using JuliaBUGS.Parser.CompilerUtils: extract_variables_in_bounds_and_lhs_indices)
extract_variables_in_bounds_and_lhs_indices(
    bugs_top(:(begin
        for i in 1:N
            for j in 1:T
                Y[i, j] = _step((var"obs.t"[i] - t[j]) + eps)
                dN[i, j] = Y[i, j] * _step((t[j + 1] - var"obs.t"[i]) - eps) * fail[i]
            end
        end
        for j in 1:T
            for i in 1:N
                dN[i, j] ~ dpois(Idt[i, j])
                Idt[i, j] = Y[i, j] * exp(beta * Z[i]) * dL0[j]
            end
            dL0[j] ~ dgamma(mu[j], c)
            mu[j] = var"dL0.star"[j] * c
            var"S.treat"[j] = pow(exp(-(sum(dL0[1:j]))), exp(beta * -0.5))
            var"S.placebo"[j] = pow(exp(-(sum(dL0[1:j]))), exp(beta * 0.5))
        end
        c = 0.001
        r = 0.1
        for j in 1:T
            var"dL0.star"[j] = r * (t[j + 1] - t[j])
        end
        beta ~ dnorm(0.0, 1.0e-6)
    end))
)

# output

(:N, :T)
```
"""
function extract_variables_in_bounds_and_lhs_indices(expr::Expr)
    variables = OrderedSet{Symbol}()
    extract_variables_in_bounds_and_lhs_indices!(variables, expr, Symbol[])
    return Tuple(variables)
end
function extract_variables_in_bounds_and_lhs_indices!(variables, expr::Expr, loop_vars)
    for stmt in expr.args
        if Meta.isexpr(stmt, (:(=), :call))
            lhs = stmt.args[end - 1]
            if Meta.isexpr(lhs, :ref)
                for i in 2:length(lhs.args)
                    union!(variables, keys(_variable_dimensions(lhs.args[i], loop_vars)))
                end
            end
        elseif Meta.isexpr(stmt, :for)
            loop_var, lower, upper, body = decompose_for_expr(stmt)
            union!(variables, keys(_variable_dimensions(lower, loop_vars)))
            union!(variables, keys(_variable_dimensions(upper, loop_vars)))
            push!(loop_vars, loop_var)
            extract_variables_in_bounds_and_lhs_indices!(variables, body, loop_vars)
            pop!(loop_vars)
        end
    end
    return nothing
end

Base.@nospecializeinfer function simplify_lhs(
    data, lhs, @nospecialize(loop_vars::NamedTuple)
)
    lhs isa Symbol && return lhs, ()
    if !Meta.isexpr(lhs, :ref)
        error(
            "LHS of a statement can only be a symbol or an indexing expression, but get $lhs.",
        )
    end
    return lhs.args[1],
    ntuple(length(lhs.args) - 1) do i
        simple_arithmetic_eval(data, lhs.args[i + 1], loop_vars)
    end
end

"""
    extract_variables_assigned_to(expr::Expr)

Returns four tuples contains the Symbol of the variable assigned to in the program.
The first tuple contains the logical scalar variables, the second tuple contains the stochastic scalar variables,
the third tuple contains the logical array variables, and the fourth tuple contains the stochastic array variables.

# Example:
```jldoctest; setup = :(using JuliaBUGS.Parser: bugs_top; using JuliaBUGS.Parser.CompilerUtils: extract_variables_assigned_to)
extract_variables_assigned_to(
    bugs_top(:(begin
        for i in 1:N
            for j in 1:T
                Y[i, j] = _step((var"obs.t"[i] - t[j]) + eps)
                dN[i, j] = Y[i, j] * _step((t[j + 1] - var"obs.t"[i]) - eps) * fail[i]
            end
        end
        for j in 1:T
            for i in 1:N
                dN[i, j] ~ dpois(Idt[i, j])
                Idt[i, j] = Y[i, j] * exp(beta * Z[i]) * dL0[j]
            end
            dL0[j] ~ dgamma(mu[j], c)
            mu[j] = var"dL0.star"[j] * c
            var"S.treat"[j] = pow(exp(-(sum(dL0[1:j]))), exp(beta * -0.5))
            var"S.placebo"[j] = pow(exp(-(sum(dL0[1:j]))), exp(beta * 0.5))
        end
        c = 0.001
        r = 0.1
        for j in 1:T
            var"dL0.star"[j] = r * (t[j + 1] - t[j])
        end
        beta ~ dnorm(0.0, 1.0e-6)
    end))
)

# output

((:c, :r), (:beta,), (Symbol("dL0.star"), :dN, :mu, Symbol("S.treat"), Symbol("S.placebo"), :Y, :Idt), (:dN, :dL0))
```
"""
function extract_variables_assigned_to(expr::Expr)
    return Tuple.(_assigned_variables(expr))
end
function _assigned_variables(expr::Expr)
    return extract_variables_assigned_to(
        expr, OrderedSet{Symbol}(), OrderedSet{Symbol}(), Set{Symbol}(), Set{Symbol}()
    )
end
function extract_variables_assigned_to(
    expr::Expr,
    logical_scalars::OrderedSet{Symbol},
    stochastic_scalars::OrderedSet{Symbol},
    logical_arrays::Set{Symbol},
    stochastic_arrays::Set{Symbol},
)
    for stmt in expr.args
        if Meta.isexpr(stmt, (:(=), :call))
            logical = Meta.isexpr(stmt, :(=))
            lhs = stmt.args[end - 1]
            if lhs isa Symbol
                scalars = logical ? logical_scalars : stochastic_scalars
                if lhs in scalars
                    kind = logical ? "Logical" : "Stochastic"
                    error("$kind scalar variable $lhs is assigned to more than once")
                end
                push!(scalars, lhs)
            else
                push!(logical ? logical_arrays : stochastic_arrays, lhs.args[1])
            end
        elseif Meta.isexpr(stmt, :for)
            extract_variables_assigned_to(
                stmt.args[2],
                logical_scalars,
                stochastic_scalars,
                logical_arrays,
                stochastic_arrays,
            )
        end
    end
    return logical_scalars, stochastic_scalars, logical_arrays, stochastic_arrays
end

"""
    concretize_colon_indexing(expr, eval_env::NamedTuple)

Replace all `Colon()`s in `expr` with the corresponding array size.

# Examples
```jldoctest; setup = :(using JuliaBUGS.Parser.CompilerUtils: concretize_colon_indexing)
julia> concretize_colon_indexing(:(f(x[1, :])), (x = [1 2 3 4; 5 6 7 8; 9 10 11 12],))
:(f(x[1, 1:4]))
```
"""
function concretize_colon_indexing(expr::Expr, eval_env::NamedTuple)
    return concretize_colon_indexing!(copy(expr), eval_env)
end

function concretize_colon_indexing!(expr::Expr, @nospecialize(eval_env))
    for (i, arg) in pairs(expr.args)
        if arg isa Expr
            concretize_colon_indexing!(arg, eval_env)
        elseif arg === :(:) && i > 1 && Meta.isexpr(expr, :ref)
            n = size(eval_env[expr.args[1]], i - 1)
            expr.args[i] = Expr(:call, :(:), 1, n)
        end
    end
    return expr
end

"""
    simple_arithmetic_eval(data, expr)

This function evaluates expressions that consist solely of arithmetic operations and indexing. It 
is specifically designed for scenarios such as calculating array indices or determining loop boundaries.

# Example:
```jldoctest; setup = :(using JuliaBUGS.Parser.CompilerUtils: simple_arithmetic_eval)
julia> simple_arithmetic_eval((a = 1, b = [1, 2]), 1)
1

julia> simple_arithmetic_eval((a = 1, b = [1, 2]), :a)
1

julia> simple_arithmetic_eval((a = 1, b = [1, 2]), :(a + b[1]))
2
```
"""
simple_arithmetic_eval(data, expr) = simple_arithmetic_eval(data, expr, (;))

function simple_arithmetic_eval(data, expr::Union{Int,UnitRange{Int}}, loop_vars)
    return expr
end
Base.@nospecializeinfer function simple_arithmetic_eval(
    data, expr::Symbol, @nospecialize(loop_vars::NamedTuple)
)
    if isdefined(loop_vars, expr)
        return getfield(loop_vars, expr)
    elseif !haskey(data, expr)
        throw(ArgumentError("Don't know the value of $expr."))
    end
    return Int(data[expr])
end
Base.@nospecializeinfer function simple_arithmetic_eval(
    data, expr::Expr, @nospecialize(loop_vars::NamedTuple)
)
    if Meta.isexpr(expr, :call)
        f = expr.args[1]
        args = ntuple(length(expr.args) - 1) do i
            value = simple_arithmetic_eval(data, expr.args[i + 1], loop_vars)
            if value isa UnitRange
                error("Don't know how to do arithmetic between UnitRange and Integer.")
            end
            return Int(value)
        end
        if f == :+
            return sum(args)
        elseif f == :*
            return prod(args)
        else
            @assert length(args) == 2
            if f == :-
                return args[1] - args[2]
            elseif f == :/
                return Int(args[1] / args[2])
            elseif f == :(:)
                return UnitRange(Int(args[1]), Int(args[2]))
            else
                error("Don't know how to evaluate function $(string(f)).")
            end
        end
    elseif Meta.isexpr(expr, :ref)
        var, indices = simplify_lhs(data, expr, loop_vars)
        return Int(data[var][indices...])
    else
        error("Don't know how to evaluate $expr.")
    end
end

end # module
