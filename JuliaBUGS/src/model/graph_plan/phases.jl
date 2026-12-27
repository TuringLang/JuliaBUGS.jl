# Try a constant shift for each stream when levels cannot be matched.
# Number the records of each kernel in their original graph order. For
# k kernels, give row i of stream a time k*i + p[a]. The edge (a,i) ->
# (b,j) then requires p[b] >= p[a] + k*(i-j) + 1. Only the strongest
# lower bound for each directed pair matters.
function _phase_bounds(indexed, nodes, g)
    at = Dict(code_for(g, nodes[id].vn) => loc for (id, loc) in indexed)
    bounds = Dict{Tuple{Int,Int},Int}()
    for (v, (b, j)) in at, u in inneighbors(g, v)
        a, i = get(at, u, (0, 0))
        iszero(a) && continue  # an earlier component
        bounds[a, b] = max(get(bounds, (a, b), typemin(Int)), i - j)
    end
    return bounds
end

# Parallel Bellman-Ford relaxations from zero. A successful solution
# has to be nonnegative after translation. A path of k edges repeats a
# vertex. A strict improvement at round k would imply a positive cycle.
function _phases(k, bounds)
    old = zeros(Int128, k)
    next = similar(old)
    for _ in 1:k
        copyto!(next, old)
        for ((a, b), d) in bounds
            # k and d fit in signed machine words. A very long path
            # can still exceed the wide accumulator. Keep the original
            # traversal if the candidate cannot be represented.
            lower, overflow = Base.add_with_overflow(old[a], Int128(k) * d + 1)
            overflow && return nothing
            next[b] = max(next[b], lower)
        end
        next == old && return old
        old, next = next, old
    end
    return nothing
end

# Maximize the common interval for fixed stream orders. Translate any
# schedule by whole periods so its first complete round is 1. Then all
# phases are at most k-1. Substituting q = (k-1) - p reverses the edges
# and gives a nonnegative lower-bound problem. The least q loses the
# fewest rows on *every* stream.
function _common_rounds(counts, bounds)
    k = length(counts)
    q = _phases(k, ((b, a) => d for ((a, b), d) in bounds))
    isnothing(q) && return nothing
    skip = div.(q, k)
    rounds = minimum(i -> counts[i] - skip[i], eachindex(counts))
    rounds >= 2 || return nothing
    order = sortperm(mod.(q, k); rev=true)
    return (; order, start=Int.(skip) .+ 1, rounds=Int(rounds))
end

# Before and after the common interval, keep the graph's order. A
# single remaining stream needs no dispatch table.
function _fringe!(out, nodes, part, k, g)
    isempty(part) && return out
    ids = [Int[] for _ in 1:k]
    positions = Tuple{Int,Int}[]
    streams = Int[]
    key = zeros(Int, k)
    for (id, (a, _)) in part
        if iszero(key[a])
            push!(streams, a)
            key[a] = length(streams)
        end
        push!(ids[a], id)
        push!(positions, (key[a], length(ids[a])))
    end
    if length(streams) == 1
        push!(out, _node_batch(nodes, ids[only(streams)], g))
    else
        batches = Tuple(_node_batch(nodes, ids[a], g; matrices=false) for a in streams)
        push!(out, _InterleavedBatch(batches, _NodeBatch{false,Tuple{Int,Int}}(positions)))
    end
    return out
end

function _shifted_batches(nodes, indexed, streams, counts, g)
    k = length(streams)
    any(<(2), counts) && return nothing
    candidate = _common_rounds(counts, _phase_bounds(indexed, nodes, g))
    isnothing(candidate) && return nothing
    order, start, n = candidate
    rows = [streams[a][start[a]:(start[a] + n - 1)] for a in order]

    before = filter(t -> t[2][2] < start[t[2][1]], indexed)
    after = filter(t -> t[2][2] >= start[t[2][1]] + n, indexed)
    # Check the final concrete order separately. This also covers
    # the two boundaries where the order switches back to graph order.
    rank = Dict{Int,Int}()
    for (id, _) in before
        rank[code_for(g, nodes[id].vn)] = length(rank) + 1
    end
    for i in 1:n, stream in rows
        rank[code_for(g, nodes[stream[i]].vn)] = length(rank) + 1
    end
    for (id, _) in after
        rank[code_for(g, nodes[id].vn)] = length(rank) + 1
    end
    length(rank) == length(indexed) || return nothing
    _edges_forward(rank, g) || return nothing

    out = Any[]
    _fringe!(out, nodes, before, k, g)
    kernels = Tuple(_node_batch(nodes, row, g; matrices=false) for row in rows)
    forward = k == 2 && _single_use(nodes, rows[1], rows[2], g)
    push!(out, _RepeatedBatch{true,typeof(kernels),Int,false,Int(forward)}(kernels, 1, n))
    _fringe!(out, nodes, after, k, g)
    return out
end
