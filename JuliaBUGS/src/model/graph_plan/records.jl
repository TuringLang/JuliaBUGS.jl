# A node's evaluation role, concrete function, variable and loop-variable types
# identify its kernel. No array sizes, loop bounds, or parameter offsets in types.
struct _PlanNode{K,F,V,L,S}
    f::F
    vn::V
    loops::L
    span::S
end

function _plan_node(kind, f::F, vn, loops, span) where {F}
    return _PlanNode{kind,F,typeof(vn),typeof(loops),typeof(span)}(f, vn, loops, span)
end

# Tables of immutable node metadata can be excluded from differentiation.
# Single nodes use a tuple. Non-isbits records keep ordinary vector access.
struct _NodeBatch{Shared,N}
    nodes::Vector{N}
end

# A one-dimensional plate can have different strides in graph space and in
# the flat parameter vector. Both are values, including for reverse walks.
struct _LinearBatch{Shared,N,D}
    origin::N
    count::Int
    step::D
    parameter_step::Int
end

# A rectangular plate. Nothing denotes ordinary nested counters.
# Shifted and permuted traversals can store two separate strides.
struct _MatrixBatch{Shared,N,D}
    origin::N
    counts::NTuple{2,Int}
    parameter_stride::Int
    steps::D
end

# A recurrence can interleave multiple kernels. Each stays concretely typed.
# The order table selects a kernel and the row to execute within that kernel.
struct _InterleavedBatch{B}
    kernels::B
    order::_NodeBatch{false,Tuple{Int,Int}}
end

# The same kernel sequence repeats, with one block from each kernel per
# round. The layout is a common block width or cumulative row counts.
# Fused moves the loop inside a block outside the kernel sequence.
# Forward counts private scalars passed directly to the next kernel
# in one group. Zero keeps ordinary stores.
struct _RepeatedBatch{Single,B,L,Fused,Forward}
    kernels::B
    layout::L
    rounds::Int
end
_is_fused(::_RepeatedBatch{S,B,L,F}) where {S,B,L,F} = F
_forward_width(::_RepeatedBatch{S,B,L,F,P}) where {S,B,L,F,P} = P
_forwarding(b::_RepeatedBatch) = !iszero(_forward_width(b))

@inline _block_end(width::Int, r) = width * r
@inline _block_end(layout::_NodeBatch, r) = _batch_node(layout, r + 1)

@inline _batch_length(batch::_NodeBatch) = length(batch.nodes)
@inline _batch_node(batch::_NodeBatch, i) = @inbounds batch.nodes[i]
@inline _batch_length(batch::_LinearBatch) = batch.count
@inline function _shift_record(node::N, indices, loops, displacement) where {N}
    vn = VarName{AbstractPPL.getsym(node.vn)}(AbstractPPL.Index(indices, NamedTuple()))
    span = if isnothing(node.span)
        nothing
    else
        offset = first(node.span) + displacement
        offset:offset
    end
    return N(node.f, vn, typeof(node.loops)(loops), span)
end

@inline _step_values(s) = s
@inline _step_values(::Val{S}) where {S} = S
@inline function _batch_node(batch::_LinearBatch, i)
    node, step = batch.origin, _step_values(batch.step)
    k = i - 1
    advance = (x, d) -> x + k * d
    indices = map(advance, AbstractPPL.getoptic(node.vn).ix, step.indices)
    loops = map(advance, values(node.loops), step.loops)
    return _shift_record(node, indices, loops, k * batch.parameter_step)
end

@inline function _batch_node(batch::_LinearBatch{Shared,N,Int}, i) where {Shared,N}
    node = batch.origin
    index = (only(values(node.loops)) + (i - 1) * batch.step,)
    vn = VarName{AbstractPPL.getsym(node.vn)}(AbstractPPL.Index(index, NamedTuple()))
    span = if isnothing(node.span)
        nothing
    else
        offset = first(node.span) + (i - 1) * batch.parameter_step
        offset:offset
    end
    return N(node.f, vn, typeof(node.loops)(index), span)
end

@inline _batch_length(batch::_MatrixBatch) = prod(batch.counts)
@inline function _matrix_node(batch::_MatrixBatch, i, j)
    node = batch.origin
    (; parameter_step) = batch.steps
    outer, inner = _step_values(batch.steps.outer), _step_values(batch.steps.inner)
    rows, cols = batch.counts
    r, c = rows - i, cols - j
    advance = (x, a, b) -> x + r * a + c * b
    indices = map(advance, AbstractPPL.getoptic(node.vn).ix, outer.indices, inner.indices)
    loops = map(advance, values(node.loops), outer.loops, inner.loops)
    return _shift_record(
        node, indices, loops, r * batch.parameter_stride + c * parameter_step
    )
end
@inline function _matrix_node(batch::_MatrixBatch{Shared,N,Nothing}, i, j) where {Shared,N}
    node = batch.origin
    rows, cols = batch.counts
    a, b = values(node.loops)
    # i and j count remaining entries, independent of traversal direction.
    index = (ifelse(a == 1, rows - i + 1, i), ifelse(b == 1, cols - j + 1, j))
    vn = VarName{AbstractPPL.getsym(node.vn)}(AbstractPPL.Index(index, NamedTuple()))
    span = if isnothing(node.span)
        nothing
    else
        offset = first(node.span) + (rows - i) * batch.parameter_stride + (cols - j)
        offset:offset
    end
    return N(node.f, vn, typeof(node.loops)(index), span)
end
@inline function _batch_node(batch::_MatrixBatch, k)
    rows, cols = batch.counts
    r, c = divrem(k - 1, cols)
    return _matrix_node(batch, rows - r, cols - c)
end

@inline _batch_length(batch) = length(batch)
@inline _batch_node(batch, i) = @inbounds batch[i]
@inline _shared_distribution(::_NodeBatch{Shared}) where {Shared} = Shared
@inline _shared_distribution(::_LinearBatch{Shared}) where {Shared} = Shared
@inline _shared_distribution(::_MatrixBatch{Shared}) where {Shared} = Shared
@inline _shared_distribution(batch) = false

function _axis_step(origin, next)
    indices = map(-, AbstractPPL.getoptic(next.vn).ix, AbstractPPL.getoptic(origin.vn).ix)
    loops = map(-, values(next.loops), values(origin.loops))
    return (; indices, loops)
end

# Specialize only on short axis directions. Loop bounds, offsets and
# arbitrary strides stay ordinary values.
function _specialize_axes(step::NamedTuple)
    ds = (step.indices..., step.loops...)
    return length(ds) <= 4 && all(x -> -1 <= x <= 1, ds) ? Val(step) : step
end

function _parameter_step(origin, next)
    return isnothing(origin.span) ? 0 : first(next.span) - first(origin.span)
end

function _compact_batch(batch::_NodeBatch{Shared,N}; matrices=true) where {Shared,N}
    rows = batch.nodes
    length(rows) > 1 || return batch
    origin = first(rows)
    optic = AbstractPPL.getoptic(origin.vn)
    loops = values(origin.loops)
    if !(
        optic isa AbstractPPL.Index &&
        optic.child isa AbstractPPL.Iden &&
        isempty(optic.kw) &&
        optic.ix isa Tuple{Vararg{Int}} &&
        loops isa Tuple{Vararg{Int}} &&
        (isnothing(origin.span) || length(origin.span) == 1)
    )
        return batch
    end
    n = length(rows)
    inner = _axis_step(origin, rows[2])
    parameter_step = _parameter_step(origin, rows[2])
    # Most scalar plates use the loop counter itself as the destination.
    step = if loops isa Tuple{Int} && optic.ix == loops && inner.indices == inner.loops
        only(inner.loops)
    else
        _specialize_axes(inner)
    end
    linear = _LinearBatch{Shared,N,typeof(step)}(origin, n, step, parameter_step)
    # A mismatch suggests the start of a second row. Only keep a candidate
    # that reconstructs every field of every record, including parameter spans.
    start = findfirst(i -> _batch_node(linear, i) !== rows[i], eachindex(rows))
    isnothing(start) && return linear
    cols = start - 1
    matrices && cols > 1 || return batch
    count, extra = divrem(n, cols)
    iszero(extra) || return batch
    stride = _parameter_step(origin, rows[start])
    if loops isa NTuple{2,Int} && loops == optic.ix
        regular = _MatrixBatch{Shared,N,Nothing}(origin, (count, cols), stride, nothing)
        all(i -> _batch_node(regular, i) === rows[i], eachindex(rows)) && return regular
    end
    outer = _axis_step(origin, rows[start])
    steps = (; inner=_specialize_axes(inner), outer=_specialize_axes(outer), parameter_step)
    candidate = _MatrixBatch{Shared,N,typeof(steps)}(origin, (count, cols), stride, steps)
    return if all(i -> _batch_node(candidate, i) === rows[i], eachindex(rows))
        candidate
    else
        batch
    end
end

function _node_batch(nodes, ids, g; matrices=true)
    node = nodes[first(ids)]
    length(ids) == 1 && return (node,)
    N = typeof(node)
    rows = N[nodes[i] for i in ids]
    isbitstype(N) || return rows
    # The bound index tuple is read-only, but can differ between rows.
    # Hoisting a single distribution would lose that distinction.
    node.f isa JuliaBUGS._BoundIndices && return _NodeBatch{false,N}(rows)
    Base.issingletontype(typeof(node.f)) || return rows
    # Reuse one distribution within this evaluation only if the RHS reads
    # neither a loop index nor the variable written by this batch.
    args = g[node.vn].node_args
    shared =
        !(node isa _PlanNode{TransformedParameter}) &&
        AbstractPPL.getsym(node.vn) ∉ args &&
        isdisjoint(keys(node.loops), args)
    return _compact_batch(_NodeBatch{shared,N}(rows); matrices)
end
