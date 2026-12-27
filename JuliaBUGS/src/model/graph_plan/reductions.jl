# A slice may be used in a reduction and its individual entries may be
# used again. Keep scalar reads, and forward only the checked reduction.
struct _Folded{F}
    value::Float64
end
@inline Base.sum(x::_Folded{typeof(sum)}) = x.value
@inline JuliaBUGS.BUGSPrimitives.mean(x::_Folded{typeof(JuliaBUGS.BUGSPrimitives.mean)}) =
    x.value

struct _ReducedInput{F,A,I}
    data::A
    slice::I
    result::_Folded{F}
end
@inline Base.getindex(x::_ReducedInput, i::Vararg{Int}) = x.data[i...]
@inline function Base.getindex(x::_ReducedInput, i::Vararg{Union{Int,UnitRange{Int}}})
    i === x.slice || throw(BoundsError(x.data, i))
    return x.result
end

# K names the input. I is the lexical counter common to this row
# or column. A vector needs no counter. D identifies the reduced axis.
struct _ReductionBatch{K,I,D,Short,F,B}
    op::F
    batch::B
    span::UnitRange{Int}
end
@inline _batch_length(b::_ReductionBatch) = _batch_length(b.batch)
@inline _batch_node(b::_ReductionBatch, i) = _batch_node(b.batch, i)

function _find_reduction(expr, loops)
    expr isa Expr || return nothing
    if Meta.isexpr(expr, :call, 2) && expr.args[1] in (:sum, :mean)
        ref = expr.args[2]
        if Meta.isexpr(ref, :ref) && length(ref.args) in (2, 3) && ref.args[1] isa Symbol
            name, ix... = ref.args
            name in loops && return nothing
            d = findfirst(ix) do x
                return x isa UnitRange{Int} || (
                    Meta.isexpr(x, :call, 3) &&
                    x.args[1] === :(:) &&
                    x.args[2] isa Int &&
                    x.args[3] isa Int
                )
            end
            isnothing(d) && return nothing
            span = ix[d] isa UnitRange{Int} ? ix[d] : (ix[d].args[2]:ix[d].args[3])
            isempty(span) && return nothing
            counter = nothing
            if length(ix) == 2
                k = ix[3 - d]
                Meta.isexpr(k, :call, 2) && k.args[1] === :Int && k.args[2] in loops ||
                    return nothing
                counter = k.args[2]
            end
            return (; name, counter, d, span, expr)
        end
    end
    for arg in expr.args
        found = _find_reduction(arg, loops)
        !isnothing(found) && return found
    end
    return nothing
end

# Changing the input's type is invisible only when every occurrence
# is this reduction or a scalar indexing operation. Never pass a
# wrapper to a user function, another reduction or another slice.
function _only_projection(ex, row, loops)
    ex isa Symbol && return ex !== row.name
    ex isa Expr || return true
    JuliaBUGS._same_node_expr(ex, row.expr) && return true
    if Meta.isexpr(ex, :ref) && ex.args[1] === row.name
        return all(@view ex.args[2:end]) do i
            return i isa Int ||
                   (Meta.isexpr(i, :call, 2) && i.args[1] === :Int && i.args[2] in loops)
        end
    end
    return all(a -> _only_projection(a, row, loops), ex.args)
end

_prepare_reduction(batch, model) = batch
function _prepare_reduction(
    batch::Union{_MatrixBatch{false,N},_LinearBatch{false,N}}, model
) where {N<:_PlanNode{TransformedParameter}}
    origin = batch.origin
    info = model.g[origin.vn]
    expr = info.node_function_expr
    Meta.isexpr(expr, :function, 2) &&
        Meta.isexpr(expr.args[2], :block, 3) &&
        Meta.isexpr(expr.args[2].args[3], :return, 1) || return batch
    rhs = only(expr.args[2].args[3].args)
    loops = keys(origin.loops)
    r = _find_reduction(rhs, loops)
    isnothing(r) && return batch
    r.name !== AbstractPPL.getsym(origin.vn) && r.name in info.node_args || return batch
    _only_projection(rhs, r, loops) || return batch
    context = model.compile_options.eval_module
    op = first(r.expr.args) === :sum ? sum : JuliaBUGS.BUGSPrimitives.mean
    isdisjoint((:Int, :(:), first(r.expr.args)), info.node_args) &&
        JuliaBUGS._calls(r.expr, op, context) &&
        isdefined(context, :Int) &&
        getglobal(context, :Int) === Int &&
        isdefined(context, :(:)) &&
        getglobal(context, :(:)) === Colon() || return batch
    input = model.evaluation_env[r.name]
    if isnothing(r.counter)
        input isa Vector{Float64} && checkbounds(Bool, input, r.span) || return batch
    else
        input isa Matrix{Float64} && batch isa _MatrixBatch || return batch
        rows, cols = batch.counts
        for k in 1:rows
            idx = _matrix_node(batch, k, cols).loops[r.counter]
            checkbounds(Bool, axes(input, 3 - r.d), idx) &&
                checkbounds(Bool, axes(input, r.d), r.span) || return batch
            all(j -> _matrix_node(batch, k, j).loops[r.counter] === idx, 1:cols) ||
                return batch
        end
    end
    # A two-term Float64 sum is one addition even for a strided view.
    # Keep the original vector reduction in longer slices. Changing the
    # storage layout can change how Base reassociates those additions.
    short = op === sum && length(r.span) == 2
    return _ReductionBatch{r.name,r.counter,r.d,short,typeof(op),typeof(batch)}(
        op, batch, r.span
    )
end

@inline function _run_batch(
    b::_ReductionBatch{K,I,D,Short}, env, prior, ll, x, trans
) where {K,I,D,Short}
    data = getproperty(env, K)
    if !(data isa (I === nothing ? Vector{Float64} : Matrix{Float64}))
        return _run_batch(b.batch, env, prior, ll, x, trans)
    end
    rows, cols = I === nothing ? (1, _batch_length(b.batch)) : b.batch.counts
    for r in rows:-1:1
        ix = if I === nothing
            (b.span,)
        else
            i = getproperty(_matrix_node(b.batch, r, cols).loops, I)
            D == 2 ? (i, b.span) : (b.span, i)
        end
        slice = Short ? view(data, ix...) : data[ix...]
        total = _Folded{typeof(b.op)}(b.op(slice))
        src = _ReducedInput(data, ix, total)
        for j in cols:-1:1
            node = if I === nothing
                _batch_node(b.batch, cols - j + 1)
            else
                _matrix_node(b.batch, r, j)
            end
            localenv = merge(env, NamedTuple{(K,)}((src,)))
            rhs = _plan_rhs(node, localenv)
            env, prior, ll = _plan_step(node, rhs, env, prior, ll, x, trans)
        end
    end
    return env, prior, ll
end
