# T selects the parameter space. W names the indexed fields to copy on each
# density call. B is the concrete tuple of batches in execution order.
struct _GraphPlan{T,W,B}
    batches::B
    dimension::Int
end

function _graph_plan(model; layers=true, reductions=layers)
    gd = model.graph_evaluation_data
    lengths =
        model.transformed ? model.transformed_var_lengths : model.untransformed_var_lengths
    nodes = _PlanNode[]
    writes = OrderedDict{Symbol,Int}()
    next = 1
    for (i, vn) in enumerate(gd.sorted_nodes)
        kind = gd.variable_types[i]
        kind in (GeneratedQuantity, FixedParameter) && continue
        if kind == ModelParameter
            gd.is_model_parameter_vals[i] || continue
            len = lengths[vn]
            span = next:(next + len - 1)
            next += len
        else
            span = nothing
        end
        if kind != Observation && !(AbstractPPL.getoptic(vn) isa AbstractPPL.Iden)
            sym = AbstractPPL.getsym(vn)
            writes[sym] = get(writes, sym, 0) + 1
        end
        f = JuliaBUGS._opaque_source(gd.node_function_vals[i])
        push!(nodes, _plan_node(kind, f, vn, gd.loop_vars_vals[i], span))
    end
    batches = _plan_batches(
        nodes, model.g; layers, reduction_model=reductions ? model : nothing
    )
    # Count only stores that still materialize. A temporary that shares
    # its array with any other writer must retain the ordinary copy.
    for batch in batches
        if batch isa _RepeatedBatch && _forwarding(batch)
            source = first(batch.kernels)
            sym = AbstractPPL.getsym(_batch_node(source, 1).vn)
            writes[sym] -= _batch_length(source)
        end
    end
    writers = Tuple(sym for (sym, n) in writes if n > 0)
    return _GraphPlan{model.transformed,writers,typeof(batches)}(batches, next - 1)
end

# Test a row-by-row order directly. External predecessors have run already.
# Reuse the dictionary holding levels after constructing the block layout.
function _fuse_rows!(positions, buckets, nodes, g)
    for (k, bucket) in enumerate(buckets), (row, (_, id)) in enumerate(bucket)
        v = code_for(g, nodes[id].vn)
        positions[v] = (row - 1) * length(buckets) + k
    end
    return _edges_forward(positions, g)
end

function _edges_forward(positions, g)
    for (v, slot) in positions
        for u in inneighbors(g, v)
            get(positions, u, 0) < slot || return false
        end
    end
    return true
end

# Only interpret integer arithmetic on the lexical counters here. Never
# execute a user function or specialize on a proposal or a mutable input.
function _fixed_subscript(ex, loops)
    ex isa Int && return ex
    ex isa Symbol && return get(loops, ex, nothing)
    if Meta.isexpr(ex, :call, 2) && ex.args[1] === :Int
        return _fixed_subscript(ex.args[2], loops)
    elseif Meta.isexpr(ex, :call, 3) && ex.args[1] in (:+, :-)
        a = _fixed_subscript(ex.args[2], loops)
        b = _fixed_subscript(ex.args[3], loops)
        a isa Int && b isa Int && return ex.args[1] === :+ ? a + b : a - b
    end
    return nothing
end

function _reads_here(ex, sym, index, loops)
    ex isa Symbol && return ex !== sym
    ex isa Expr || return true
    if ex.head === :ref && ex.args[1] === sym
        return length(ex.args) == length(index) + 1 && all(
            j -> _fixed_subscript(ex.args[j + 1], loops) === index[j], eachindex(index)
        )
    end
    return all(e -> _reads_here(e, sym, index, loops), ex.args)
end

# Every scalar producer must feed exactly the next consumer. Reject a
# slice, an array argument to a helper, a dynamic subscript or a second
# consumer, including one in a different component.
function _single_use(nodes, a, b, g)
    length(a) == length(b) || return false
    for (i, j) in zip(a, b)
        producer, consumer = nodes[i], nodes[j]
        producer isa _PlanNode{TransformedParameter} || return false
        g[producer.vn].may_read_initial && return false
        sym = AbstractPPL.getsym(producer.vn)
        optic = AbstractPPL.getoptic(producer.vn)
        optic isa AbstractPPL.Index &&
            isempty(optic.kw) &&
            optic.child isa AbstractPPL.Iden &&
            optic.ix isa Tuple{Vararg{Int}} || return false
        out = Graphs.outneighbors(g, code_for(g, producer.vn))
        length(out) == 1 && only(out) == code_for(g, consumer.vn) || return false
        code = g[consumer.vn].node_function_expr
        sym in g[consumer.vn].node_args || return false
        sym in keys(consumer.loops) && return false
        Meta.isexpr(code, :function, 2) &&
            Meta.isexpr(code.args[2], :block, 3) &&
            Meta.isexpr(code.args[2].args[3], :return, 1) || return false
        _reads_here(code.args[2].args[3], sym, optic.ix, consumer.loops) || return false
    end
    return true
end

# Within one component, label each node in graph order by 1 + the maximum
# label of its local predecessors. Every internal edge strictly increases
# this label. Predecessors in other components have already run.
function _repeated_batch(nodes, indexed, counts, g)
    n = first(counts)
    n > 1 && all(==(n), counts) || return nothing
    levels = Dict{Int,Int}()
    buckets = [Tuple{Int,Int}[] for _ in counts]
    for (id, (k, _)) in indexed
        v = code_for(g, nodes[id].vn)
        level = 1
        for u in inneighbors(g, v)
            level = max(level, 1 + get(levels, u, 0))
        end
        levels[v] = level
        push!(buckets[k], (level, id))
    end
    # Ties are independent. Group them by kernel, then by graph position.
    foreach(sort!, buckets)
    sort!(buckets; by=first)
    # The first kernel proposes a partition. Equal levels are contiguous.
    # Validate a whole block at once by comparing its endpoints in each
    # sorted kernel. Across all blocks, levels must never decrease.
    first_kernel = first(buckets)
    stops = Int[0]
    start = 1
    previous = 0
    for stop in 1:n
        stop < n && first_kernel[stop][1] == first_kernel[stop + 1][1] && continue
        for bucket in buckets
            level = bucket[start][1]
            level >= previous && bucket[stop][1] == level || return nothing
            previous = level
        end
        push!(stops, stop)
        start = stop + 1
    end
    rounds = length(stops) - 1
    rounds >= 2 || return nothing
    width = stops[2]
    regular = all(r -> stops[r + 1] == r * width, 1:rounds)
    layout = regular ? width : _NodeBatch{false,Int}(stops)
    kernels = Tuple(_node_batch(nodes, last.(bucket), g) for bucket in buckets)
    fuse = layout !== 1 && _fuse_rows!(levels, buckets, nodes, g)
    forward =
        (layout === 1 || fuse) &&
        length(buckets) == 2 &&
        _single_use(nodes, last.(buckets[1]), last.(buckets[2]), g)
    return _RepeatedBatch{layout === 1,typeof(kernels),typeof(layout),fuse,Int(forward)}(
        kernels, layout, rounds
    )
end

# Delay a private producer loop to the point of use. Preserve the full
# order of its consumer loop, including any loop-carried dependencies.
# Process from the end so that no loop enters two different pairs.
function _paired_plates(order, components, coarse, members, nodes, g)
    # A negative entry marks a delayed producer. A positive entry
    # names the producer to run together with this consumer.
    pairs = zeros(Int, length(members))
    eligible = falses(length(members))
    for group in components
        length(group) == 1 && (eligible[only(group)] = true)
    end
    for i in Iterators.reverse(order)
        length(components[i]) == 1 || continue
        k = only(components[i])
        a = members[k]
        iszero(pairs[k]) && length(a) > 1 || continue
        nodes[first(a)] isa _PlanNode{TransformedParameter} || continue
        next = outneighbors(coarse, k)
        length(next) == 1 || continue
        j = only(next)
        # A single outgoing edge from a singleton component leads
        # to a distinct component. Require it to be a singleton too.
        eligible[j] && iszero(pairs[j]) && length(members[j]) == length(a) || continue
        _single_use(nodes, a, members[j], g) || continue
        pairs[k] = -j
        pairs[j] = k
    end
    return pairs
end

# A syntactic cost hint only. A different binding or a missed call
# can change the group size, never the operation that gets called.
function _uses_exponential(ex)
    ex isa Expr || return false
    Meta.isexpr(ex, :call, 2) && first(ex.args) in (:exp, :ilogit) && return true
    return any(_uses_exponential, ex.args)
end

function _forward_pair(a, b, g)
    kernels = (a, b)
    matrix = a isa _MatrixBatch ? a : b
    rounds, width = matrix isa _MatrixBatch ? matrix.counts : (_batch_length(a), 1)
    # Restrict blocking to long, private rows with a read-only
    # consumer. Even for widened values that require a store, no
    # producer can see any earlier assignment to this array.
    block = 1
    if width >= 16 &&
        a isa _MatrixBatch &&
        b isa _MatrixBatch &&
        b.origin isa _PlanNode{Observation} &&
        _uses_exponential(g[a.origin.vn].node_function_expr)
        sym = AbstractPPL.getsym(a.origin.vn)
        if all(i -> sym ∉ g[_batch_node(a, i).vn].node_args, 1:_batch_length(a))
            # Keep groups small for the reverse tape. Use four only
            # on complete groups, otherwise peel at most one position.
            block = iszero(rem(width, 4)) ? 4 : 2
        end
    end
    return _RepeatedBatch{width === 1,typeof(kernels),Int,width !== 1,block}(
        kernels, width, rounds
    )
end

include("phases.jl")
include("reductions.jl")

# Coarsen by kernel. Keep the graph subsequence for any component that
# does not admit the repeated schedule, including irregular recurrences.
function _plan_batches(nodes, g; layers=true, reduction_model=nothing)
    isempty(nodes) && return ()
    kernels = Dict{DataType,Int}()
    members = Vector{Int}[]
    lookup = zeros(Int, nv(g))
    for (i, node) in enumerate(nodes)
        k = get!(kernels, typeof(node)) do
            push!(members, Int[])
            length(members)
        end
        lookup[code_for(g, node.vn)] = k
        push!(members[k], i)
    end
    coarse = DiGraph(length(members))
    for edge in edges(g)
        s, d = lookup[src(edge)], lookup[dst(edge)]
        if !iszero(s) && !iszero(d) && s != d
            add_edge!(coarse, s, d)
        end
    end
    components = strongly_connected_components(coarse)
    order = topological_sort(condensation(coarse, components))
    paired = if layers
        _paired_plates(order, components, coarse, members, nodes, g)
    else
        zeros(Int, length(members))
    end
    out = Any[]
    for i in order
        group = components[i]
        if length(group) == 1
            k = only(group)
            paired[k] < 0 && continue
            block = _node_batch(nodes, members[k], g)
            if paired[k] > 0
                a = _node_batch(nodes, members[paired[k]], g)
                block = _forward_pair(a, block, g)
            elseif !isnothing(reduction_model)
                block = _prepare_reduction(block, reduction_model)
            end
            push!(out, block)
            continue
        end
        indexed = [
            (id, (j, row)) for (j, k) in enumerate(group) for
            (row, id) in enumerate(members[k])
        ]
        sort!(indexed)
        if layers
            counts = [length(members[k]) for k in group]
            repeated = _repeated_batch(nodes, indexed, counts, g)
            if !isnothing(repeated)
                push!(out, repeated)
                continue
            end
            shifted = _shifted_batches(nodes, indexed, members[group], counts, g)
            if !isnothing(shifted)
                append!(out, shifted)
                continue
            end
        end
        # A selector needs random access. Avoid integer division per row.
        batches = Tuple(_node_batch(nodes, members[k], g; matrices=false) for k in group)
        positions = last.(indexed)
        push!(out, _InterleavedBatch(batches, _NodeBatch{false,Tuple{Int,Int}}(positions)))
    end
    return Tuple(out)
end
