# Compile the existing graph into a tuple of typed batches. The
# representation and the dependence tests are separate from the hot
# path below. No regenerated BUGS syntax is needed for evaluation.
include("graph_plan/records.jl")
include("graph_plan/schedule.jl")

@inline _observation_score(dist, value) = _node_logpdf(dist, value)

# The library only reads a multinomial count vector. For plain array
# slices we can pass a view without changing dispatch for custom helpers.
@inline _observation_value(dist, optic, data) = optic(data)

@inline function _observation_value(
    dist::Distributions.Multinomial{Float64,Vector{Float64}},
    optic::AbstractPPL.Index{I,NamedTuple{(),Tuple{}},AbstractPPL.Iden},
    data::Array{T},
) where {I<:Tuple{Vararg{Union{Int,UnitRange{Int}}}},T<:Union{Int,Float64}}
    if count(x -> x isa UnitRange, optic.ix) == 1
        return view(data, optic.ix...)
    end
    return optic(data)
end

# A valid single-trial multinomial carries one selected category. Only
# use this rule for observations. Keep the distribution's checks for
# malformed counts, mismatched dimensions or invalid probability inputs.
@inline function _one_trial(p, counts)
    axes(counts) == axes(p) || return 0
    selected = 0
    for i in eachindex(counts)
        isfinite(p[i]) && p[i] >= 0 || return 0
        if !iszero(counts[i])
            isone(counts[i]) && iszero(selected) || return 0
            selected = i
        end
    end
    return selected
end

@inline function _observation_score(
    dist::Distributions.Multinomial{Float64,Vector{Float64}},
    value::Union{Vector{T},SubArray{T,1,<:Array}},
) where {T<:Union{Float64,Int}}
    if Distributions.ntrials(dist) == 1
        p = Distributions.probs(dist)
        category = _one_trial(p, value)
        iszero(category) || return log(p[category])
    end
    return logpdf(dist, value)
end

@inline function _plan_step(
    node::_PlanNode{Observation}, dist, env, prior, likelihood, x, trans
)
    vn = node.vn
    value = _observation_value(
        dist, AbstractPPL.getoptic(vn), getproperty(env, AbstractPPL.getsym(vn))
    )
    return env, prior, likelihood + _observation_score(dist, value)
end

@inline function _plan_step(
    node::_PlanNode{TransformedParameter}, value, env, prior, likelihood, x, trans
)
    env = BangBang.setindex!!(env, value, node.vn)
    return env, prior, likelihood
end

@inline function _plan_step(
    node::_PlanNode{ModelParameter}, dist, env, prior, likelihood, x, ::Val{T}
) where {T}
    # Scalar nodes need only one entry, even in a plate of many parameters.
    input = dist isa UnivariateDistribution ? x[first(node.span)] : view(x, node.span)
    if T
        b_inv = Bijectors.inverse(Bijectors.bijector(dist))
        raw = reconstruct(b_inv, dist, input)
        value, jac = Bijectors.with_logabsdet_jacobian(b_inv, raw)
    else
        value, jac = reconstruct(dist, input), 0.0
    end
    prior += _node_logpdf(dist, value) + jac
    env = BangBang.setindex!!(env, value, node.vn)
    return env, prior, likelihood
end

@inline _plan_rhs(node, env) = @inline node.f(env, node.loops)

# Score all draws sharing one covariance with a single triangular solve.
# A full normal has an identity bijector in both parameter spaces. Assign
# each latent draw to its graph location before running downstream nodes.
@inline function _normal_batch(batch, dist, data, env, prior, ll)
    observed = _batch_node(batch, 1) isa _PlanNode{Observation}
    samples = similar(data, length(dist), _batch_length(batch))
    for i in 1:_batch_length(batch)
        node = _batch_node(batch, i)
        if observed
            samples[:, i] = AbstractPPL.getoptic(node.vn)(data)
        else
            samples[:, i] = view(data, node.span)
            env = BangBang.setindex!!(env, view(samples, :, i), node.vn)
        end
    end
    lp = _normal_loglikelihood(dist, samples)
    return observed ? (env, prior, ll + lp) : (env, prior + lp, ll)
end

@inline function _run_batch(batch, env, prior, ll, x, trans)
    shared = _shared_distribution(batch)
    dist = shared ? _plan_rhs(_batch_node(batch, 1), env) : nothing
    if shared && dist isa Distributions.FullNormal
        node = _batch_node(batch, 1)
        data = if node isa _PlanNode{Observation}
            getproperty(env, AbstractPPL.getsym(node.vn))
        else
            x
        end
        data isa Array{<:Real} && return _normal_batch(batch, dist, data, env, prior, ll)
    end
    for i in 1:_batch_length(batch)
        node = _batch_node(batch, i)
        rhs = shared ? dist : _plan_rhs(node, env)
        env, prior, ll = _plan_step(node, rhs, env, prior, ll, x, trans)
    end
    return env, prior, ll
end

# The validation path uses divrem for random access. Incremental counters
# reconstruct exactly the same records without division or a nested AD loop.
@inline function _run_batch(batch::_MatrixBatch, env, prior, ll, x, trans)
    shared = _shared_distribution(batch)
    dist = shared ? _plan_rhs(batch.origin, env) : nothing
    i, cols = batch.counts
    j = cols
    for _ in 1:_batch_length(batch)
        node = _matrix_node(batch, i, j)
        rhs = shared ? dist : _plan_rhs(node, env)
        env, prior, ll = _plan_step(node, rhs, env, prior, ll, x, trans)
        i -= Int(j == 1)
        j = ifelse(j == 1, cols, j - 1)
    end
    return env, prior, ll
end

# A recurrence selects a kernel at runtime. Emit a branch with a constant
# field index for each possible kernel, so every call stays concretely typed.
@generated function _run_selected(
    kernels::B, k, row, env, prior, ll, x, trans
) where {B<:Tuple}
    body = Expr(:block, Expr(:meta, :inline))
    for i in 1:fieldcount(B)
        push!(
            body.args,
            quote
                if k == $i
                    node = _batch_node(getfield(kernels, $i), row)
                    return _plan_step(node, _plan_rhs(node, env), env, prior, ll, x, trans)
                end
            end,
        )
    end
    push!(body.args, :(throw(BoundsError(kernels, k))))
    return body
end

@inline function _run_batch(batch::_InterleavedBatch, env, prior, ll, x, trans)
    for i in 1:_batch_length(batch.order)
        k, row = _batch_node(batch.order, i)
        env, prior, ll = _run_selected(batch.kernels, k, row, env, prior, ll, x, trans)
    end
    return env, prior, ll
end

# The first counter of a rectangular kernel can advance with the repeated
# loop. Use the counters directly only when the two widths agree.
@inline _round_node(b, row, r, first, width) = _batch_node(b, row)
@inline function _round_node(b::_MatrixBatch, row, r, first, width)
    rows, cols = b.counts
    if cols === width
        return _matrix_node(b, rows - r + 1, cols - (row - first))
    end
    return _batch_node(b, row)
end

# A consumer may use the same cell multiple times. The check above
# excludes uses of the array itself and all other indices.
struct _RowValue{T,I}
    value::T
    index::I
end
@inline function Base.getindex(x::_RowValue, ix::Vararg{Int})
    x.index === ix || throw(BoundsError(x, ix))
    return x.value
end

@inline function _pass_value(a, b, env, prior, ll, x, trans, copied)
    return _pass_computed(a, b, _plan_rhs(a, env), env, prior, ll, x, trans, copied)
end

@inline function _pass_computed(a, b, value, env, prior, ll, x, trans, copied)
    sym = AbstractPPL.getsym(a.vn)
    data = getproperty(env, sym)
    # This path needs no storage conversion. Fall back for widened
    # elements (e.g. ForwardDiff), unusual storage or other scalar types.
    if data isa Array{Float64} && value isa Float64
        cell = _RowValue(value, AbstractPPL.getoptic(a.vn).ix)
        local_env = merge(env, NamedTuple{(sym,)}((cell,)))
        dist = _plan_rhs(b, local_env)
        env, prior, ll = _plan_step(b, dist, env, prior, ll, x, trans)
        return env, prior, ll, copied
    end
    # This block has a single producer array. Materialize a copy once,
    # at the first store requiring conversion or a wider element type.
    if !copied
        env = merge(env, NamedTuple{(sym,)}((copy(data),)))
    end
    env, prior, ll = _plan_step(a, value, env, prior, ll, x, trans)
    env, prior, ll = _plan_step(b, _plan_rhs(b, env), env, prior, ll, x, trans)
    return env, prior, ll, true
end

# Peel the short prefix in order, then compute several independent
# temporaries before scoring their observations. Only a private
# producer slot can be written by a fallback store. Later producers
# in this group have no access to that array.
function _blocked_observations(single, size)
    prepare, score = Expr(:block), Expr(:block)
    for i in 0:(size - 1)
        a, v = gensym(:producer), gensym(:value)
        push!(
            prepare.args,
            quote
                $a = _round_node(batch.kernels[1], row + $i, r, lo, batch.layout)
                $v = _plan_rhs($a, env)
            end,
        )
        push!(
            score.args,
            quote
                consumer = _round_node(batch.kernels[2], row + $i, r, lo, batch.layout)
                env, prior, ll, copied = _pass_computed(
                    $a, consumer, $v, env, prior, ll, x, trans, copied
                )
            end,
        )
    end
    return quote
        cut = lo + rem(batch.layout, $size)
        for row in lo:(cut - 1)
            $single
        end
        for row in cut:($size):hi
            $prepare
            $score
        end
    end
end

# Emit one typed step per kernel. A block can run a loop per kernel
# or one loop over all the kernels. A fused loop needs no level
# boundaries unless it can reuse the counters of a rectangular plate.
@generated function _run_batch(
    batch::_RepeatedBatch{Single,B,L,Fused,Forward}, env, prior, ll, x, trans
) where {Single,B,L,Fused,Forward}
    body = Expr(:block)
    flat = Fused && all(t -> !(t <: _MatrixBatch), fieldtypes(B))
    for k in 1:fieldcount(B)
        fetch = if (Single || flat)
            :(_batch_node(getfield(batch.kernels, $k), row))
        else
            :(_round_node(getfield(batch.kernels, $k), row, r, lo, batch.layout))
        end
        if !iszero(Forward)
            if k == 1
                push!(body.args, :(producer = $fetch))
            else
                push!(
                    body.args,
                    :(
                        (env, prior, ll, copied) = _pass_value(
                            producer, $fetch, env, prior, ll, x, trans, copied
                        )
                    ),
                )
            end
            continue
        end
        step = quote
            node = $fetch
            env, prior, ll = _plan_step(
                node, _plan_rhs(node, env), env, prior, ll, x, trans
            )
        end
        push!(body.args, (Single || Fused) ? step : :(
            for row in lo:hi
                $step
            end
        ))
    end
    if flat
        return quote
            $(Expr(:meta, :inline))
            copied = false
            for row in 1:_batch_length(first(batch.kernels))
                $body
            end
            return env, prior, ll
        end
    elseif Forward > 1
        body = _blocked_observations(body, Forward)
    elseif Fused
        body = :(
            for row in lo:hi
                $body
            end
        )
    end
    bounds = Single ? :(row = r) : quote
        hi = _block_end(batch.layout, r)
        lo = _block_end(batch.layout, r - 1) + 1
    end
    return quote
        $(Expr(:meta, :inline))
        copied = false
        for r in 1:(batch.rounds)
            $bounds
            $body
        end
        return env, prior, ll
    end
end

@inline _plan_run(::Tuple{}, env, prior, ll, x, trans) = prior + ll
@inline function _plan_run(batches::Tuple, env, prior, ll, x, trans)
    # The length is constant for each specialization. For long tuples the
    # splat in Base.tail can leave generic calls and allocate intermediate tuples.
    length(batches) > 32 && return _run_wide_plan(batches, env, prior, ll, x, trans)
    env, prior, ll = _run_batch(first(batches), env, prior, ll, x, trans)
    return _plan_run(Base.tail(batches), env, prior, ll, x, trans)
end

# Emit one call per kernel group, regardless of the number of graph nodes
# it contains. The generator uses just the arity, with no access to the
# model, graph, data, or the world in which the node functions were defined.
@generated function _run_wide_plan(batches::B, env, prior, ll, x, trans) where {B<:Tuple}
    body = Expr(:block, Expr(:meta, :inline))
    for i in 1:fieldcount(B)
        push!(
            body.args,
            :(
                (env, prior, ll) = _run_batch(
                    getfield(batches, $i), env, prior, ll, x, trans
                )
            ),
        )
    end
    push!(body.args, :(return prior + ll))
    return body
end

@inline function (plan::_GraphPlan{T,W})(x, env) where {T,W}
    length(x) == plan.dimension || throw(DimensionMismatch("incorrect parameter length"))
    buffers = @inline map(copy, NamedTuple{W}(env))
    local_env = merge(env, buffers)
    return _plan_run(plan.batches, local_env, 0.0, 0.0, x, Val(T))
end

# Scalar reads from fixed data have no dependence on the parameter vector.
# Keep references so that in-place updates remain visible.
struct _DataColumn{A}
    values::A
end
@inline Base.getindex(col::_DataColumn, ix::Vararg{Int}) = col.values[ix...]

# Only replace arrays that the node functions index with literal or loop
# indices. Slices and arrays passed directly to a helper keep their Julia type.
function _filter_data_columns!(columns, ex, loops)
    if ex isa Symbol
        delete!(columns, ex)
    elseif ex isa Expr
        if ex.head == :ref && first(ex.args) isa Symbol
            scalar = all(@view ex.args[2:end]) do index
                return index isa Int || (
                    Meta.isexpr(index, :call, 2) &&
                    index.args[1] == :Int &&
                    index.args[2] in loops
                )
            end
            scalar && return nothing
        end
        for arg in ex.args
            _filter_data_columns!(columns, arg, loops)
        end
    end
    return nothing
end

function _plan_workspace(model, writers)
    env = model.evaluation_env
    gd = model.graph_evaluation_data
    columns = Set{Symbol}(
        k for k in keys(env) if env[k] isa Array && isbitstype(eltype(env[k]))
    )
    checked = Base.IdSet{Expr}()
    # Only fully overwritten arrays can be reused as destinations. Mixed
    # arrays must start with their current observed/fixed entries on each call.
    masks = Dict{Symbol,BitArray}()
    for name in writers
        values = env[name]
        values isa Array{<:AbstractFloat} && (masks[name] = falses(size(values)))
    end
    for (i, vn) in enumerate(gd.sorted_nodes)
        sym = AbstractPPL.getsym(vn)
        optic = AbstractPPL.getoptic(vn)
        node = model.g[vn]
        node.may_read_initial && delete!(masks, sym)
        ex = node.node_function_expr
        if ex ∉ checked
            push!(checked, ex)
            # make_function_expr emits two unpacking assignments and a return.
            # Keep all inputs intact if the form of the node is unknown.
            if Meta.isexpr(ex, :function, 2) &&
                Meta.isexpr(ex.args[2], :block, 3) &&
                Meta.isexpr(ex.args[2].args[3], :return, 1)
                _filter_data_columns!(columns, ex.args[2].args[3], keys(node.loop_vars))
            else
                setdiff!(columns, node.node_args)
            end
        end
        simple_index =
            optic isa AbstractPPL.Index &&
            isempty(optic.kw) &&
            optic.child isa AbstractPPL.Iden
        if gd.variable_types[i] != Observation ||
            !simple_index ||
            !(optic.ix isa Tuple{Vararg{Int}})
            delete!(columns, sym)
        end
        if gd.is_model_parameter_vals[i] || gd.variable_types[i] == TransformedParameter
            mask = get(masks, sym, nothing)
            isnothing(mask) && continue
            if simple_index
                view(mask, optic.ix...) .= true
            end
        end
    end
    fields = Tuple(name for name in writers if haskey(masks, name) && all(masks[name]))
    readonly = Tuple(name for name in keys(env) if name in columns)
    buffers = map(copy, NamedTuple{fields}(env))
    data = map(_DataColumn, NamedTuple{readonly}(env))
    return merge(env, buffers, data), Tuple(name for name in writers if name ∉ fields)
end

function _prepare_plan_gradient(adtype, model, plan::_GraphPlan{T,W}, x) where {T,W}
    # AbstractPPL scratch permits read-only slots as constants. Passing the
    # workspace once lets Mooncake reuse its tangent buffers across calls.
    workspace, remaining = _plan_workspace(model, W)
    partial = _GraphPlan{T,remaining,typeof(plan.batches)}(plan.batches, plan.dimension)
    return AbstractPPL.prepare(adtype, partial, x; scratch=(workspace,))
end

# Node functions can be newer than the caller's world. Cache one specialization
# of the entire traversal, passing the plan as an argument (no captured state).
_evaluate_plan(x, context) = context[1](x, context[2])

function _prepare_graph_plan(model)
    return UseGraphPlan(
        _graph_plan(model), JuliaBUGS._OpaqueClosureFunction(_evaluate_plan)
    )
end

function _eval_logdensity(model, mode::UseGraphPlan, x)
    return mode.evaluate(x, (mode.plan, model.evaluation_env))
end
