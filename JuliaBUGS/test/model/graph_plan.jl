using JuliaBUGS.Model: UseGraphPlan, UseGraph, set_evaluation_mode
using LogDensityProblems: logdensity, logdensity_and_gradient

# Deliberately in a caller module, without registering the helper in JuliaBUGS.
module GraphPlanCaller
using JuliaBUGS: @model
using Distributions: Normal

shifted(x) = 2x + 1

@model function regression((; a, y))
    a ~ Normal(0, 1)
    y ~ Normal(shifted(a), 1)
end

bias(w::Vector{Float64}) = sum(w)

@model function weighted((; a, y), n, x, w)
    a ~ Normal(0, 1)
    for i in 1:n
        y[i] ~ Normal(a * x[i] + bias(w[:]), 1)
    end
end

location(::Int) = 1.0
location(::Float64) = -1.0

switchtype(i, a) = i == 2 ? 1 : 2a
@model function mixed_result((; a, y))
    a ~ Normal(0, 1)
    for i in 1:4
        mu[i] = switchtype(i, a)
        y[i] ~ Normal(mu[i], 1)
    end
end
@model function typed_locations((; y))
    for i in 1:2
        y[i] ~ Normal(location(1), 1)
    end
    for i in 3:4
        y[i] ~ Normal(location(1.0), 1)
    end
end
end

module GraphPlanShadow
using JuliaBUGS: @model
using Distributions: Normal

sum(x::Vector{Float64}) = 2 * Base.sum(x)

@model function doubled((; a, y), x)
    a ~ Normal(0, 1)
    for i in 1:4
        mu[i] = a * (x[i] - sum(x[:]))
    end
    y ~ Normal(mu[1] + mu[2] + mu[3] - mu[4], 1)
end
end

# Independent finite oracle. With three streams and largest edge
# weight 3*1+1, the least feasible phases fit in 0:8. A simple path
# has at most two edges. This also bounds the spread of the solution
# for the reversed graph. Try each alignment of the period boundary.
function verify_three_streams()
    pairs = [(i, j) for i in 1:3 for j in 1:3 if i != j]
    candidates = [q for q in Iterators.product(0:8, 0:8, 0:8) if minimum(q) == 0]
    counts = (4, 3, 2)
    function overlap(p)
        shifts = fld.(p, 3)
        return minimum(counts .+ shifts) - maximum(shifts)
    end
    total = valid = 0
    for config in Iterators.product(ntuple(_ -> (-2, -1, 0, 1, nothing), 6)...)
        bounds = Dict{Tuple{Int,Int},Int}()
        for (pair, d) in zip(pairs, config)
            isnothing(d) || (bounds[pair] = d)
        end
        actual = JuliaBUGS.Model._phases(3, bounds)
        window = JuliaBUGS.Model._common_rounds(counts, bounds)
        feasible = false
        best = 0
        for q in candidates
            ordered = all(bounds) do bound
                (u, v), d = bound
                return 3d + q[u] < q[v]
            end
            ordered || continue
            feasible = true
            @assert !isnothing(actual)
            @assert all(i -> 0 <= actual[i] <= q[i], 1:3)
            for offset in 0:2
                best = max(best, overlap(q .+ offset))
            end
        end
        @assert feasible == !isnothing(actual)
        @assert (best >= 2) == !isnothing(window)
        if !isnothing(window)
            @assert window.rounds == best
            position = invperm(window.order)
            start = window.start
            for i in 1:3
                @assert 1 <= start[i] <= counts[i] - best + 1
            end
            for ((u, v), d) in bounds
                @assert 3 * (d - start[u] + start[v]) + position[u] < position[v]
            end
        end
        if feasible
            for ((u, v), d) in bounds
                @assert 3d + actual[u] < actual[v]
            end
        end
        total += 1
        valid += feasible
    end
    return (; total, valid)
end

@testset "UseGraphPlan" begin
    copies(::JuliaBUGS.Model._GraphPlan{T,W}) where {T,W} = W
    planned(m) = set_evaluation_mode(m, UseGraphPlan())
    gradient(m, ad=AutoMooncake(; config=nothing)) = JuliaBUGS.BUGSModelWithGradient(m, ad)

    @testset "Shared distribution, inference and allocations" begin
        program = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                y[i] ~ dnorm(a, 2)
            end
        end
        y = collect(range(-1.0, 2.0; length=256))
        m = planned(compile(program, (; N=length(y), y), (; a=0.25)))
        @test length(m.evaluation_mode.plan.batches) == 2
        @test last(m.evaluation_mode.plan.batches) isa JuliaBUGS.Model._LinearBatch
        wrapper = gradient(m)
        function hot_calls(m, wrapper, x)
            lp = @inferred logdensity(m, x)
            value, g = @inferred logdensity_and_gradient(wrapper, x)
            density_bytes = @allocated logdensity(m, x)
            gradient_bytes = @allocated logdensity_and_gradient(wrapper, x)
            backend_bytes = @allocated AbstractPPL.value_and_gradient!!(wrapper.prep, x)
            return lp, value, g, density_bytes, gradient_bytes - backend_bytes
        end
        # The node functions created by compile are visible in the latest world.
        lp, value, g, density_bytes, wrapper_bytes = Base.invokelatest(
            hot_calls, m, wrapper, [0.25]
        )
        @test lp ≈ value
        @test g ≈ [2 * sum(y .- 0.25) - 0.25]
        # Allow space for the returned gradient copy. The underlying AD
        # cache's allocation cost depends on the Julia and Mooncake versions.
        @test density_bytes <= 256
        @test wrapper_bytes <= 256
        @test last(logdensity_and_gradient(wrapper, [1.0])) ≈ [2 * sum(y .- 1) - 1]
        forward = gradient(m, AutoMooncakeForward(; config=nothing))
        @test last(logdensity_and_gradient(forward, [0.25])) ≈ g
        updated = JuliaBUGS.set_observed_values!(m, Dict(@varname(y[2]) => 0.4))
        @test logdensity(updated, [0.25]) != value
        @test first(logdensity_and_gradient(wrapper, [0.25])) ≈ logdensity(wrapper, [0.25])
        fallback = @test_logs (:warn, r"UseGraphPlan") gradient(m, AutoForwardDiff())
        @test fallback.base_model.evaluation_mode isa UseGraph
    end

    @testset "Rectangular plates and parameter gaps" begin
        program = @bugs begin
            for i in 1:N
                a[i] ~ dnorm(0, 1)
                for j in 1:P
                    x[i, j] ~ dnorm(a[i], 1)
                    y[i, j] ~ dnorm(x[i, j], 2)
                end
            end
        end
        M = JuliaBUGS.Model
        N, P = 4, 3
        x = reshape(sin.(1.0:(N * P)), N, P)
        graph = compile(program, (; N, P, y=x .+ 0.1), (; x, a=ones(N)))
        model = planned(graph)
        plates = filter(b -> b isa M._MatrixBatch, model.evaluation_mode.plan.batches)
        @test length(plates) == 2
        latent = only(b for b in plates if !isnothing(b.origin.span))
        @test latent.parameter_stride == P + 1
        @test M._batch_length(latent) == N * P
        rows = [M._batch_node(latent, k) for k in 1:(N * P)]
        @test [v.vn for v in rows] == [
            vn for vn in JuliaBUGS.model_parameters(graph) if AbstractPPL.getsym(vn) == :x
        ]
        # A swap away from the first two records and row boundaries
        # must invalidate the candidate even when all dimensions agree.
        rows[5], rows[6] = rows[6], rows[5]
        table = M._NodeBatch{false,eltype(rows)}(rows)
        @test M._compact_batch(table) === table
        wrapper = gradient(model)
        θ = JuliaBUGS.getparams(graph)
        for q in (θ, θ .+ 0.1 .* sin.(eachindex(θ)))
            v, g = logdensity_and_gradient(wrapper, q)
            @test v ≈ logdensity(graph, q)
            @test logdensity(model, q) ≈ v
            @test g ≈ ForwardDiff.gradient(z -> logdensity(graph, z), q)
        end
    end

    @testset "Compact records preserve every field" begin
        M = JuliaBUGS.Model
        table(rows) = M._NodeBatch{false,eltype(rows)}(rows)
        function check_rows(rows, kind)
            batch = M._compact_batch(table(rows))
            @test batch isa kind
            @test M._batch_length(batch) == length(rows)
            @test all(i -> M._batch_node(batch, i) === rows[i], eachindex(rows))
            return batch
        end
        for d in (-1, 1)
            rows = map(0:8) do r
                i = 15 + d * r
                p = 50 - 3 * r
                M._plan_node(M.ModelParameter, identity, @varname(x[i]), (; t=i + 1), p:p)
            end
            check_rows(rows, M._LinearBatch)
            for e in (-1, 1), dims in (2, 3)
                matrix = map(0:34) do k
                    r, c = divrem(k, 7)
                    i, j = 10 + 2 * e * c, 10 + d * r
                    p = 150 - 25 * r + 2 * c
                    vn = dims == 2 ? @varname(x[i, j]) : @varname(x[i, 2, j])
                    M._plan_node(M.ModelParameter, identity, vn, (; t=j + 1, s=2i), p:p)
                end
                b = check_rows(matrix, M._MatrixBatch)
                @test b.counts == (5, 7)
                @test b.parameter_stride == -25
                for width in (7, 5)
                    @test all(eachindex(matrix)) do k
                        r = cld(k, width)
                        M._round_node(b, k, r, (r - 1) * width + 1, width) === matrix[k]
                    end
                end
                # Only the final span is wrong.
                n = last(matrix)
                matrix[end] = typeof(n)(n.f, n.vn, n.loops, 1000:1000)
                check_rows(matrix, M._NodeBatch)
            end
        end
    end

    @testset "Single-trial multinomial observations" begin
        M = JuliaBUGS.Model
        probabilities = [0.2, 0.8, 0.0]
        d = Distributions.Multinomial(1, probabilities)
        for u in (
            [1, 0, 0],
            [0, 1, 0],
            [0, 0, 1],
            zeros(Int, 3),
            [1, 1, 0],
            [2, -1, 0],
            [0.0, 1.0, 0.0],
            [0.0, 0.25, 0.75],
            [NaN, 0.0, 1.0],
        )
            @test isequal(M._observation_score(d, u), logpdf(d, u))
        end
        d2 = Distributions.Multinomial(2, probabilities)
        @test M._observation_score(d2, [1, 1, 0]) ≈ logpdf(d2, [1, 1, 0])
        @test M._observation_score(d2, [0, 1, 0]) == -Inf
        @test M._one_trial(probabilities, [0, 1]) == 0
        @test M._one_trial(probabilities, [0, 1, 0]) == 2
        @test M._one_trial([0.4, NaN], [1, 0]) == 0
        @test M._one_trial([-0.5, 1.5], [0, 1]) == 0
        counts = [0 1 0; 1 0 0]
        optic = JuliaBUGS.AbstractPPL.getoptic(@varname(counts[1, 1:3]))
        row = M._observation_value(d, optic, counts)
        @test parent(row) === counts
        @test M._observation_score(d, row) ≈ log(0.8)
        counts[1, :] .= [1, 0, 0]
        @test M._observation_score(d, row) ≈ log(0.2)

        program = @bugs begin
            theta ~ dnorm(0, 1)
            p[1] = 1 / (1 + exp(-theta))
            p[2] = 1 - p[1]
            p[3] = 0
            for i in 1:3
                y[i, 1:3] ~ dmulti(p[1:3], 1)
            end
        end
        y = [1 0 0; 0 1 0; 1 0 0]
        graph = compile(program, (; y), (; theta=0.25))
        for backend in
            (AutoMooncake(; config=nothing), AutoMooncakeForward(; config=nothing))
            wrapper = gradient(planned(graph), backend)
            for q in (-1.3, 0.25, 1.2)
                value, g = logdensity_and_gradient(wrapper, [q])
                @test value ≈ logdensity(graph, [q])
                @test only(g) ≈ 2 - 3 / (1 + exp(-q)) - q
            end
        end
    end

    @testset "Shared multivariate distribution with varying precision" begin
        program = @bugs begin
            beta ~ dnorm(0, 1)
            rho ~ dnorm(0, 1)
            precision[1, 1] = 1.0
            precision[2, 2] = 1.0
            precision[1, 2] = rho
            precision[2, 1] = rho
            for j in 1:2
                mu[j] = beta * slope[j]
            end
            for i in 1:3
                y[i, 1:2] ~ dmnorm(mu[:], precision[:, :])
                z[i] ~ dnorm(y[i, 1] - y[i, 2], 2)
            end
        end
        slope = [1.0, -2.0]
        y = [0.1 0.8; -0.2 0.5; 0.7 0.0]
        graph = compile(program, (; slope, y), (; beta=0.25, rho=0.0))
        model = planned(graph)
        wrapper = gradient(model)
        names = AbstractPPL.getsym.(JuliaBUGS.model_parameters(model))
        # The off-diagonal derivative is nonzero even at identity precision.
        for (b, t) in ((0.25, 0.0), (-0.1, 0.4))
            params = (; beta=b, rho=t)
            x = [params[k] for k in names]
            v, g = logdensity_and_gradient(wrapper, x)
            residuals = [row - b * slope for row in eachrow(y)]
            P = [1.0 t; t 1.0]
            db = -b + sum(r -> dot(slope, P * r), residuals)
            dt = -t - length(residuals) * t / (1 - t^2) - sum(r -> r[1] * r[2], residuals)
            expected = (; beta=db, rho=dt)
            @test v ≈ logdensity(graph, x)
            @test g ≈ [expected[k] for k in names]
        end
        # The same multivariate nodes can instead be latent, with a separate
        # downstream likelihood that needs each sample in the correct row.
        graph = compile(program, (; slope, z=zeros(3)), (; beta=0.25, rho=0.2, y))
        model = planned(graph)
        x = JuliaBUGS.getparams(graph)
        v, g = logdensity_and_gradient(gradient(model), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(t -> logdensity(graph, t), x)
    end

    @testset "Scalar covariates and helpers taking arrays" begin
        x, y, w = collect(1.0:4.0), [1.0, 0.0, 3.0, 2.0], [-0.2, 0.3]
        model = planned(GraphPlanCaller.weighted((; y), length(y), x, w))
        wrapper = gradient(model)
        for t in (0.2, -0.3)
            model.evaluation_env.x[2] += 0.2
            inputs = model.evaluation_env.x
            v, g = logdensity_and_gradient(wrapper, [t])
            @test v ≈ logdensity(model, [t])
            @test g ≈ [dot(inputs, y .- t .* inputs .- sum(w)) - t]
        end
    end

    @testset "Common slice reductions" begin
        M = JuliaBUGS.Model
        reductions(m) = filter(b -> b isa M._ReductionBatch, m.evaluation_mode.plan.batches)
        function check_reused(graph, op, span)
            m = planned(graph)
            b = only(reductions(m))
            @test b.op === op
            @test b.span == span
            w = gradient(m)
            f = gradient(m, AutoMooncakeForward(; config=nothing))
            for t in (0.3, -0.6, 0.3)
                point = [t]
                reference = logdensity(graph, point)
                expected = ForwardDiff.gradient(z -> logdensity(graph, z), point)
                @test logdensity(m, point) ≈ reference
                for wrapper in (w, f)
                    v, g = logdensity_and_gradient(wrapper, point)
                    @test v ≈ reference
                    @test g ≈ expected
                end
            end
        end
        # Each entry contributes to a numerator and to the shared
        # denominator. Cover the two-term and longer reduction paths.
        normalize = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                for j in 1:K
                    e[i, j] = exp(a * x[i, j])
                    p[i, j] = e[i, j] / sum(e[i, :])
                end
                y[i, 1:K] ~ dmulti(p[i, 1:K], 1)
            end
        end
        N = 4
        for K in (2, 7)
            x = reshape(sin.(1.0:(N * K)), N, K)
            y = [Int(j == mod1(i, K)) for i in 1:N, j in 1:K]
            check_reused(compile(normalize, (; N, K, x, y), (; a=0.3)), sum, 1:K)
        end
        # The reduced dimension need not match the nesting order.
        cols = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                for j in 1:K
                    e[j, i] = exp(a * x[j, i])
                    p[i, j] = e[j, i] / sum(e[:, i])
                end
                y[i, 1:K] ~ dmulti(p[i, 1:K], 1)
            end
        end
        K = 5
        x = reshape(1.3 .+ sin.(1.0:(N * K)), N, K)
        y = [Int(j == mod1(i, K)) for i in 1:N, j in 1:K]
        check_reused(compile(cols, (; N, K, x=permutedims(x), y), (; a=0.3)), sum, 1:K)
        center = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:4
                e[i] = exp(a * x[i])
                mu[i] = e[i] - mean(e[2:4])
            end
            y ~ dnorm(sum(mu[:]), 1)
        end
        inputs = (; x=[1.0, -1.0, 2.0, 0.5], y=0.1)
        check_reused(compile(center, inputs, (; a=0.3)), JuliaBUGS.BUGSPrimitives.mean, 2:4)

        # Reject multiple slices, a changing column, writes to the
        # input array and a user binding that differs from Base.sum.
        two = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:4
                mu[i] = a * x[i] / (sum(x[:]) + sum(x[2:4]))
            end
            y ~ dnorm(sum(mu[:]), 1)
        end
        vary = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                for j in 1:K
                    m[i, j] = a * x[i, j] / sum(x[:, j])
                end
                y[i] ~ dnorm(sum(m[i, :]), 1)
            end
        end
        own = @bugs begin
            a ~ dnorm(0, 1)
            for i in 3:K
                m[i] = a * i + sum(m[1:2])
            end
            y ~ dnorm(sum(m[3:K]), 1)
        end
        partial = (; K, y=1.0, m=[1.0, 2.0, missing, missing, missing])
        for graph in (
            compile(two, inputs, (; a=0.3)),
            compile(vary, (; N, K, x, y=ones(N)), (; a=0.3)),
            compile(own, partial, (; a=0.3)),
            GraphPlanShadow.doubled((; y=inputs.y), inputs.x),
        )
            m = planned(graph)
            @test isempty(reductions(m))
            @test logdensity(m, [0.2]) ≈ logdensity(graph, [0.2])
        end
    end

    @testset "Sharing functions with distinct literal indices" begin
        # Literal subscripts at both levels vary. Neither is a loop counter.
        program = @bugs begin
            a ~ dnorm(0, 1)
            y[1] ~ dnorm(a * X[2, j[1]], 1)
            y[2] ~ dnorm(a * X[1, j[2]], 1)
        end
        data = (; y=[0.1, 0.3], X=[0.2 1.0; -1.0 0.7], j=[2, 1])
        graph = compile(program, data, (; a=0.5))
        p = planned(graph)
        b = last(p.evaluation_mode.plan.batches)
        @test b isa JuliaBUGS.Model._NodeBatch{false}
        @test length(b.nodes) == 2
        @test all(n -> n.f isa JuliaBUGS._BoundIndices, b.nodes)
        @test b.nodes[1].f.f === b.nodes[2].f.f
        @test b.nodes[1].f.indices != b.nodes[2].f.indices
        weights = [0.7, 0.2]
        io = IOBuffer()
        serialize(io, p)
        restored = deserialize(seekstart(io))
        source = set_evaluation_mode(graph, JuliaBUGS.UseGeneratedLogDensityFunction())
        @test source.evaluation_mode isa JuliaBUGS.UseGeneratedLogDensityFunction
        for m in (graph, p, source, restored)
            g = gradient(m)
            for a in (-0.2, 0.5)
                residual = data.y .- a .* weights
                expected = -(3log(2π) + a^2 + sum(abs2, residual)) / 2
                @test logdensity(m, [a]) ≈ expected
                value, grad = logdensity_and_gradient(g, [a])
                @test value ≈ expected
                @test grad ≈ [dot(weights, residual) - a]
            end
        end

        typed = GraphPlanCaller.typed_locations((; y=[1.0, 1.0, -1.0, -1.0]))
        @test logdensity(typed, Float64[]) ≈ -2log(2π)
        @test logdensity(planned(typed), Float64[]) ≈ -2log(2π)
    end

    @testset "Parameter layout, partial observations and generated quantities" begin
        program = @bugs begin
            tau ~ dgamma(2, 3)
            for i in 1:N
                x[i] ~ dnorm(0, tau)
                mu[i] = 2 * x[i]
                y[i] ~ dnorm(mu[i], tau)
                pred[i] ~ dnorm(mu[i], 1)
            end
            # y is also read by a node function and must retain its array API.
            z ~ dnorm(x[2] + sum(y[:]), tau)
        end
        # Latent indices 2, 3 and 5 do not have a constant stride.
        data = (;
            N=5,
            x=[1.0, missing, missing, 3.0, missing],
            y=[1.1, -0.3, 0.6, 0.1, 0.5],
            z=1.4,
        )
        graph = compile(program, data, (; tau=1.5, x=[missing, 0.2, -0.1, missing, 0.5]))
        model = planned(graph)
        @test model.evaluation_mode isa UseGraphPlan
        @test isnothing(model.log_density_computation_function)
        @test JuliaBUGS.model_parameters(model) == JuliaBUGS.model_parameters(graph)
        @test LogDensityProblems.dimension(model) == 4
        @test JuliaBUGS.getparams(model) == JuliaBUGS.getparams(graph)
        @test length(JuliaBUGS.generated_quantities(model)) == 5
        stored = deepcopy(model.evaluation_env)
        x = JuliaBUGS.getparams(graph)
        @test logdensity(model, view(x, :)) ≈ logdensity(graph, x)
        @test logdensity(model, Float32.(x)) ≈ logdensity(graph, Float32.(x))
        @test logdensity(model, BigFloat.(x)) ≈ logdensity(graph, BigFloat.(x))
        @test_throws DimensionMismatch logdensity(model, [x; 0.0])
        # Compare AD at distinct points and revisit the first point to catch
        # stale intermediates and gradient-buffer aliasing.
        ref = gradient(graph, AutoForwardDiff())
        for ad in (AutoMooncake(; config=nothing), AutoMooncakeForward(; config=nothing))
            wrapper = gradient(model, ad)
            @test wrapper.base_model.evaluation_mode isa UseGraphPlan
            old = last(logdensity_and_gradient(wrapper, x))
            saved = copy(old)
            for q in (x .+ [0.1, -0.3, 0.2, 0.15], x)
                expected, g = logdensity_and_gradient(ref, q)
                @test logdensity(model, q) ≈ expected
                v, actual = logdensity_and_gradient(wrapper, q)
                @test v ≈ expected
                @test actual ≈ g
            end
            @test old == saved
        end
        @test isequal(model.evaluation_env, stored)
        before = logdensity(model, x)
        updated = JuliaBUGS.set_observed_values!(model, Dict(@varname(x[1]) => -0.9))
        @test updated.evaluation_env.mu[1] == -1.8
        fresh_data = (; data..., x=[-0.9, missing, missing, 3.0, missing])
        fresh = compile(
            program, fresh_data, (; tau=1.5, x=[missing, 0.2, -0.1, missing, 0.5])
        )
        @test JuliaBUGS.model_parameters(fresh) == JuliaBUGS.model_parameters(updated)
        @test logdensity(updated, x) ≈ logdensity(fresh, x)
        @test logdensity(updated, x) ≈
            logdensity(set_evaluation_mode(updated, UseGraph()), x)
        @test logdensity(updated, x) != before
    end

    @testset "Reverse-time recurrence with no observations" begin
        # A negative dependence prevents source generation. Build and evaluate
        # in one function to exercise the world age of newly created node functions.
        function reverse_chain()
            program = @bugs begin
                for i in 1:(N - 1)
                    x[i] ~ dnorm(x[i + 1], 1)
                end
                x[N] ~ dnorm(0, 1)
            end
            m = planned(compile(program, (; N=4), (; x=[0.2, 0.1, 0.3, 0.5])))
            x = JuliaBUGS.getparams(m)
            return x, logdensity(m, x), logdensity_and_gradient(gradient(m), x)
        end
        x, lp, (v, g) = reverse_chain()
        @test x == [0.5, 0.3, 0.1, 0.2]
        @test lp ≈ -2log(2π) - (x[1]^2 + sum(abs2, diff(x))) / 2
        @test v ≈ lp
        @test g ≈ [-0.7, 0.0, 0.3, -0.1]
    end

    @testset "Repeated layers of dependent kernels" begin
        program = @bugs begin
            rho ~ dgamma(2, 3)
            for i in 1:N
                a[i, 1] ~ dnorm(0, 1)
                for t in 2:T
                    mu[i, t - 1] = a[i, t - 1] * rho
                    a[i, t] ~ dnorm(mu[i, t - 1], 1)
                end
            end
        end
        for N in (1, 4)
            T = 5
            a = reshape(sin.(1.0:(N * T)), N, T)
            graph = compile(program, (; N, T), (; a, rho=0.4))
            for trans in (true, false)
                ref = JuliaBUGS.settrans(graph, trans)
                model = planned(ref)
                batches = model.evaluation_mode.plan.batches
                layer = only(b for b in batches if b isa JuliaBUGS.Model._RepeatedBatch)
                @test (layer.layout, layer.rounds) == (N, T - 1)
                @test length(layer.kernels) == 2
                M = JuliaBUGS.Model
                @test M._is_fused(layer) == (N > 1)
                @test M._forwarding(layer)
                kind = N == 1 ? M._LinearBatch : M._MatrixBatch
                @test all(b -> b isa kind, layer.kernels)
                @test isbitstype(typeof(layer))
                for b in layer.kernels
                    @test all(1:(N * (T - 1))) do k
                        r = cld(k, N)
                        M._round_node(b, k, r, (r - 1) * N + 1, N) === M._batch_node(b, k)
                    end
                end
                @test JuliaBUGS.model_parameters(ref) == JuliaBUGS.model_parameters(model)
                wrapped = gradient(model)
                x = JuliaBUGS.getparams(ref)
                for q in (x, x .+ 0.05 .* cos.(eachindex(x)))
                    v, g = logdensity_and_gradient(wrapped, q)
                    @test v ≈ logdensity(ref, q)
                    @test logdensity(model, q) ≈ v
                    @test g ≈ ForwardDiff.gradient(z -> logdensity(ref, z), q)
                end
            end
        end
    end

    @testset "A whole block must precede every consumer" begin
        M = JuliaBUGS.Model
        program = @bugs begin
            for i in 1:N
                a[i, 1] ~ dnorm(0, 1)
                for t in 2:T
                    mu[i, t - 1] = a[i, t - 1] / N
                    a[i, t] ~ dnorm(sum(mu[:, t - 1]), 1)
                end
            end
        end
        N, T = 4, 5
        a = reshape(cos.(1.0:(N * T)), N, T)
        graph = compile(program, (; N, T), (; a))
        model = planned(graph)
        layer = only(
            b for b in model.evaluation_mode.plan.batches if b isa M._RepeatedBatch
        )
        @test (layer.layout, layer.rounds) == (N, T - 1)
        @test !M._is_fused(layer)
        @test !M._forwarding(layer)
        x = JuliaBUGS.getparams(graph)
        v, g = logdensity_and_gradient(gradient(model), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(z -> logdensity(graph, z), x)
    end

    @testset "Group private values before read-only consumers" begin
        M = JuliaBUGS.Model
        program = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                for j in 1:P
                    p[i, j] = ilogit(a + z[i, j])
                    y[i, j] ~ dbern(p[i, j])
                end
            end
        end
        N = 3
        for (P, width) in ((5, 1), (16, 4), (17, 2), (18, 2))
            z = reshape(sin.(1.0:(N * P)), N, P)
            y = Int.(z .> 0.2)
            graph = compile(program, (; N, P, z, y), (; a=0.15))
            model = planned(graph)
            plan = model.evaluation_mode.plan
            pair = only(b for b in plan.batches if b isa M._RepeatedBatch)
            @test M._forward_width(pair) == width
            @test (pair.rounds, pair.layout) == (N, P)
            @test :p ∉ copies(plan)
            old = copy(model.evaluation_env.p)
            r = gradient(model)
            f = gradient(model, AutoMooncakeForward(; config=nothing))
            for x in ([0.15], [-0.45], [0.15])
                target = logdensity(graph, x)
                expected = sum(y .- inv.(1 .+ exp.(-z .- only(x)))) - only(x)
                @test logdensity(model, x) ≈ target
                for g in (r, f)
                    v, dx = logdensity_and_gradient(g, x)
                    @test v ≈ target
                    @test only(dx) ≈ expected
                end
                # Dual values exercise the materializing path inside each group.
                @test only(ForwardDiff.gradient(q -> logdensity(model, q), x)) ≈ expected
            end
            @test isequal(old, model.evaluation_env.p)
        end

        # Even a read of a known cell in the producer's array disables
        # grouping. The single-use check may still forward each scalar.
        old_cell = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                p[i, 1] = i / N
                for j in 2:P
                    p[i, j] = ilogit(a + p[i, 1])
                    y[i, j - 1] ~ dbern(p[i, j])
                end
            end
        end
        graph = compile(old_cell, (; N, P=17, y=zeros(Int, N, 16)), (; a=0.1))
        model = planned(graph)
        @test all(model.evaluation_mode.plan.batches) do b
            return !(b isa M._RepeatedBatch) || M._forward_width(b) <= 1
        end
        @test logdensity(model, [0.1]) ≈ logdensity(graph, [0.1])
    end

    @testset "Move a private scalar loop to its only consumer" begin
        M = JuliaBUGS.Model
        program = @bugs begin
            a ~ dnorm(0, 1)
            b ~ dnorm(0, 1)
            for i in 1:N
                mu[i] = a * z[i]
                y[i] ~ dnorm(mu[i] + mu[i], exp(b))
            end
        end
        data = (; N=10, z=cos.(1.0:10.0), y=sin.(1.0:10.0))
        graph = compile(program, data, (; a=0.5, b=0.25))
        model = planned(graph)
        batch = only(
            b for b in model.evaluation_mode.plan.batches if b isa M._RepeatedBatch
        )
        @test M._forwarding(batch)
        @test batch.rounds == 10
        @test :mu ∉ copies(model.evaluation_mode.plan)
        wrapped = gradient(model)
        x = JuliaBUGS.getparams(graph)
        saved = copy(model.evaluation_env.mu)
        for q in (x, x .- 0.3, x)
            v, g = logdensity_and_gradient(wrapped, q)
            @test logdensity(model, q) ≈ logdensity(graph, q) ≈ v
            @test g ≈ ForwardDiff.gradient(z -> logdensity(graph, z), q)
            @test g ≈ ForwardDiff.gradient(z -> logdensity(model, z), q)
        end
        @test isequal(saved, model.evaluation_env.mu)
        shared = deepcopy(program.model_def)
        push!(shared.args, :(s ~ dnorm(sum(mu[:]), 1)))
        ref = compile(shared, merge(data, (; s=0.75)), (; a=0.5, b=0.25))
        p = planned(ref)
        @test !any(
            k -> k isa M._RepeatedBatch && M._forwarding(k), p.evaluation_mode.plan.batches
        )
        @test :mu in copies(p.evaluation_mode.plan)
        q = JuliaBUGS.getparams(ref)
        v, g = logdensity_and_gradient(gradient(p), q)
        @test v ≈ logdensity(ref, q)
        @test g ≈ ForwardDiff.gradient(z -> logdensity(ref, z), q)
    end

    @testset "First materialized store and mixed array ownership" begin
        graph = GraphPlanCaller.mixed_result((; y=[0.2, -0.5, 0.1, 0.4]))
        m = planned(graph)
        @test :mu ∉ copies(m.evaluation_mode.plan)
        saved = deepcopy(m.evaluation_env)
        for q in ([0.2], [-0.8])
            @test logdensity(m, q) ≈ logdensity(graph, q)
            @test isequal(m.evaluation_env, saved)
            @test ForwardDiff.gradient(z -> logdensity(m, z), q) ≈
                ForwardDiff.gradient(z -> logdensity(graph, z), q)
        end
        program = @bugs begin
            mu[1] ~ dnorm(0, 1)
            z ~ dnorm(mu[1], 1)
            for i in 2:N
                mu[i] = mu[1] * i
                y[i - 1] ~ dnorm(mu[i], 1)
            end
        end
        g = compile(program, (; N=5, z=0.1, y=zeros(4)), (; mu=ones(5)))
        p = planned(g)
        @test :mu in copies(p.evaluation_mode.plan)
        @test any(
            k -> k isa JuliaBUGS.Model._RepeatedBatch && JuliaBUGS.Model._forwarding(k),
            p.evaluation_mode.plan.batches,
        )
        old = copy(p.evaluation_env.mu)
        @test logdensity(p, [-0.23]) ≈ logdensity(g, [-0.23])
        @test p.evaluation_env.mu == old
    end

    @testset "Forward one column and observe another" begin
        program = @bugs begin
            a ~ dnorm(0, 1)
            for i in 1:N
                x[i, 1] = i * a
                x[i, 2] ~ dnorm(x[i, 1], 1)
            end
        end
        x = Matrix{Union{Missing,Float64}}(missing, 4, 2)
        x[:, 2] = 1:4
        graph = compile(program, (; N=4, x), (; a=0.2))
        m = planned(graph)
        src = set_evaluation_mode(graph, JuliaBUGS.UseGeneratedLogDensityFunction())
        @test src.evaluation_mode isa JuliaBUGS.UseGeneratedLogDensityFunction
        @test :x ∉ copies(m.evaluation_mode.plan)
        stored = copy(m.evaluation_env.x)
        w = gradient(m)
        for a in (0.4, -0.25)
            value, g = logdensity_and_gradient(w, [a])
            @test value ≈ -(5log(2π) + a^2 + 30(a - 1)^2) / 2
            @test g ≈ [30 - 31a]
            @test value ≈ logdensity(graph, [a]) ≈ logdensity(m, [a]) ≈ logdensity(src, [a])
            @test stored == m.evaluation_env.x
        end
        @test all(ismissing, x[:, 1])
    end

    @testset "Variable-width layers" begin
        # Levels of widths 2, 3, 1. The first block width divides the
        # kernel count, but the later blocks cannot repeat at that width.
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 2:7
                mu[i - 1] = x[prev[i - 1]] / 2
                x[i] ~ dnorm(mu[i - 1], 1)
            end
        end
        data = (; prev=[1, 1, 2, 2, 3, 4])
        graph = compile(program, data, (; x=sin.(1.0:7.0)))
        model = planned(graph)
        layer = only(
            b for
            b in model.evaluation_mode.plan.batches if b isa JuliaBUGS.Model._RepeatedBatch
        )
        @test layer.layout.nodes == [0, 2, 5, 6]
        @test JuliaBUGS.Model._is_fused(layer)
        @test JuliaBUGS.Model._forwarding(layer)
        @test layer.rounds == 3
        @test length(layer.kernels) == 2
        wrapped = gradient(model)
        x = JuliaBUGS.getparams(graph)
        for q in (x, x .+ 0.13 .* cos.(eachindex(x)))
            v, g = logdensity_and_gradient(wrapped, q)
            @test v ≈ logdensity(graph, q)
            @test logdensity(model, q) ≈ v
            @test g ≈ ForwardDiff.gradient(z -> logdensity(graph, z), q)
        end
    end

    @testset "Equal kernel counts with incompatible block boundaries" begin
        # The first layer of mu has two entries, the first layer of x
        # four. Every node is active through the final observation.
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 2:7
                mu[i - 1] = x[prev[i - 1]] / 2
                x[i] ~ dnorm(mu[at[i - 1]], 1)
            end
            y ~ dnorm(sum(x[:]) + sum(mu[:]), 1)
        end
        data = (; prev=[1, 1, 2, 2, 3, 4], at=[1, 1, 1, 2, 4, 5], y=0.0)
        graph = compile(program, data, (; x=sin.(1.0:7.0)))
        model = planned(graph)
        @test any(
            b -> b isa JuliaBUGS.Model._InterleavedBatch, model.evaluation_mode.plan.batches
        )
        x = JuliaBUGS.getparams(graph)
        v, g = logdensity_and_gradient(gradient(model), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(q -> logdensity(graph, q), x)
    end

    @testset "Overlapping streams with unequal loop bounds" begin
        program = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 1:6
                mu[i] = x[i] / 2
            end
            for i in 2:6
                x[i] ~ dnorm(mu[i - 1], 1)
            end
            y ~ dnorm(mu[6], 1)
        end
        graph = compile(program, (; y=2.0), (; x=collect(1.0:6.0)))
        model = planned(graph)
        M = JuliaBUGS.Model
        batch = only(
            b for b in model.evaluation_mode.plan.batches if b isa M._RepeatedBatch
        )
        @test (batch.layout, batch.rounds) == (1, 5)
        @test M._forwarding(batch)
        # The final mean still needs storage for the observation.
        @test :mu in copies(model.evaluation_mode.plan)
        x = JuliaBUGS.getparams(graph) .+ 0.3
        @test logdensity(model, x) ≈ logdensity(graph, x)
        points = [x .+ i / 10 for i in 1:8]
        jobs = [Threads.@spawn logdensity(model, q) for q in points]
        @test fetch.(jobs) ≈ [logdensity(graph, q) for q in points]
        v, g = logdensity_and_gradient(gradient(model), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(q -> logdensity(graph, q), x)
    end

    @testset "Constant offsets and an infeasible pair" begin
        M = JuliaBUGS.Model
        @test verify_three_streams() == (; total=15625, valid=6105)
        @test M._phases(2, Dict((1, 2) => 1, (2, 1) => -2)) == [0, 3]
        @test isnothing(M._phases(2, Dict((1, 2) => 3, (2, 1) => -3)))
        # A long filter and two shorter loops. Earliest phases (0,1,3L+1)
        # give no common rounds. Delaying stream 2 yields all L rounds.
        for L in (2, 17, 100000)
            edges = Dict((1, 2) => 0, (1, 3) => L, (2, 3) => 0, (3, 1) => -L - 1)
            @test M._phases(3, edges) == [0, 1, 3L + 1]
            latest = M._common_rounds((2L, L, L), edges)
            @test latest.rounds == L
            @test latest.start == [L + 1, 1, 1]
            @test last(latest.order) == 3
        end
        delayed = @bugs begin
            x[1] ~ dnorm(0, 1)
            a[1] = x[1] / 2
            c[1] = x[1] / 3
            for i in 1:(2 * L)
                a[i + 1] = (a[i] + x[prev[i]]) / 4
            end
            for j in 1:L
                c[j + 1] = (c[j] + a[j + 1]) / 4
            end
            for k in 1:L
                x[k + 1] ~ dnorm(c[k + 1] + a[k + L + 1], 1)
            end
        end
        data = (; L=4, prev=[1, 1, 1, 1, 1, 2, 3, 4])
        graph = compile(delayed, data, (; x=sin.(1.0:5.0)))
        m = planned(graph)
        batch = only(b for b in m.evaluation_mode.plan.batches if b isa M._RepeatedBatch)
        @test (length(batch.kernels), batch.layout, batch.rounds) == (3, 1, 4)
        @test !any(b -> b isa M._InterleavedBatch, m.evaluation_mode.plan.batches)
        x = JuliaBUGS.getparams(m)
        v, g = logdensity_and_gradient(gradient(m), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(q -> logdensity(graph, q), x)

        lagged = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 1:N
                mu[i] = x[prev[i]] / 4
            end
            for j in 1:(N - 1)
                x[j + 1] ~ dnorm(mu[j] + mu[j + 1], 1)
            end
        end
        N = 12
        graph = compile(lagged, (; N, prev=[1; 1:(N - 1)]), (; x=sin.(1.0:N)))
        m = planned(graph)
        batch = only(b for b in m.evaluation_mode.plan.batches if b isa M._RepeatedBatch)
        @test (batch.layout, batch.rounds) == (1, N - 1)
        @test !M._forwarding(batch)
        x = JuliaBUGS.getparams(m)
        v, g = logdensity_and_gradient(gradient(m), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(q -> logdensity(graph, q), x)

        # Four means precede both draws. Both draws precede both
        # remaining means. No constant offset can satisfy these edges.
        blocked = @bugs begin
            x[1] ~ dnorm(0, 1)
            for i in 1:6
                mu[i] = sum(x[lo[i]:hi[i]]) / 4
                x[i + 1] ~ dnorm(sum(mu[a[i]:b[i]]), 1)
            end
        end
        data = (;
            lo=[1, 1, 1, 1, 2, 2],
            hi=[1, 1, 1, 1, 3, 3],
            a=[1, 1, 5, 5, 5, 5],
            b=[4, 4, 6, 6, 6, 6],
        )
        graph = compile(blocked, data, (; x=sin.(1.0:7.0)))
        p = planned(graph)
        @test any(b -> b isa M._InterleavedBatch, p.evaluation_mode.plan.batches)
        x = JuliaBUGS.getparams(p)
        v, g = logdensity_and_gradient(gradient(p), x)
        @test v ≈ logdensity(graph, x)
        @test g ≈ ForwardDiff.gradient(q -> logdensity(graph, q), x)
    end

    @testset "More than 32 distinct kernels" begin
        # Distinct statements exercise the wide tuple, unlike a single loop.
        n = 33
        program = Expr(:block, [:(x[$i] ~ dnorm($i, 1)) for i in 1:n]...)
        model = planned(compile(program, (;), (; x=collect(1.0:n))))
        @test length(model.evaluation_mode.plan.batches) == n
        shift = sin.(1.0:n)
        q = JuliaBUGS.getparams(model) .+ shift
        expected = -(n * log(2π) + sum(abs2, shift)) / 2
        function wide_density(m, x)
            value = @inferred logdensity(m, x)
            return value, @allocated logdensity(m, x)
        end
        lp, bytes = Base.invokelatest(wide_density, model, q)
        @test lp ≈ expected
        # Allow for a local copy of x, but avoid per-kernel tuple allocations.
        @test bytes <= 1024
        v, g = logdensity_and_gradient(gradient(model), q)
        @test v ≈ expected
        @test g ≈ -shift
    end

    @testset "Dimension-changing transform, graph changes and serialization" begin
        program = @bugs begin
            p[1:3] ~ Dirichlet(a[:])
            z ~ dnorm(p[2], 1)
            y ~ dnorm(z + p[1], 1)
        end
        graph = compile(program, (; a=ones(3), y=0.3), (; p=[0.2, 0.5, 0.3], z=0.4))
        model = planned(graph)
        for transformed in (false, true)
            model = JuliaBUGS.settrans(model, transformed)
            ref = JuliaBUGS.settrans(graph, transformed)
            x = JuliaBUGS.getparams(ref)
            @test length(x) == (transformed ? 3 : 4)
            @test logdensity(model, x) ≈ logdensity(ref, x)
            v, g = logdensity_and_gradient(gradient(model), x)
            @test v ≈ logdensity(ref, x)
            @test g ≈ ForwardDiff.gradient(q -> logdensity(ref, q), x)
            io = IOBuffer()
            serialize(io, model)
            restored = deserialize(seekstart(io))
            @test restored.evaluation_mode isa UseGraphPlan
            @test logdensity(restored, x) ≈ logdensity(ref, x)
        end
        for modified in
            (AbstractPPL.condition(model, (; z=0.7)), AbstractPPL.fix(model, (; z=0.7)))
            @test modified.evaluation_mode isa UseGraph
            x = JuliaBUGS.getparams(modified)
            @test logdensity(planned(modified), x) ≈ logdensity(modified, x)
        end
    end

    @testset "Switching modes and restoring a different graph order" begin
        program = @bugs begin
            for i in 1:N
                a[i] ~ dnorm(0, 1)
                b[i] ~ dnorm(0, 1)
                y[i] ~ dnorm(a[i] + b[i], 1)
            end
        end
        data = (; N=3, y=[1.0, 2.0, 3.0])
        inits = (; a=[0.1, 0.2, 0.3], b=[0.0, 0.25, 0.4])
        m = planned(compile(program, data, inits))
        source = set_evaluation_mode(m, JuliaBUGS.UseGeneratedLogDensityFunction())
        @test source.evaluation_mode isa JuliaBUGS.UseGeneratedLogDensityFunction
        x = JuliaBUGS.getparams(source)
        regenerated = JuliaBUGS.Model.regenerate_log_density_function(m)
        @test regenerated.evaluation_mode isa UseGraphPlan
        @test JuliaBUGS.getparams(regenerated) == x
        @test logdensity(regenerated, x) ≈ logdensity(source, x)
        wrapper = gradient(planned(source))
        io = IOBuffer()
        serialize(io, wrapper)
        restored = deserialize(seekstart(io))
        @test restored.base_model.evaluation_mode isa UseGraphPlan
        @test JuliaBUGS.model_parameters(restored.base_model) ==
            JuliaBUGS.model_parameters(source)
        @test JuliaBUGS.getparams(restored.base_model) == x
        v, g = logdensity_and_gradient(restored, x)
        @test v ≈ logdensity(source, x)
        @test g ≈ last(logdensity_and_gradient(wrapper, x))
    end

    @testset "Caller bindings, empty inputs, support and inference" begin
        model = planned(GraphPlanCaller.regression((; y=2.0)))
        @test logdensity(model, [0.25]) ≈ -log(2π) - (0.25^2 + 0.5^2) / 2
        @test last(logdensity_and_gradient(gradient(model), [0.25])) ≈ [0.75]
        observed = planned(GraphPlanCaller.regression((; a=0.25, y=2.0)))
        @test logdensity(observed, Float64[]) ≈ logdensity(model, [0.25])
        v, g = logdensity_and_gradient(gradient(observed), Float64[])
        @test v ≈ logdensity(observed, Float64[])
        @test isempty(g)
        prior = @bugs begin
            a ~ dnorm(0, 1)
        end
        latent = compile(prior, (;), (; a=0.5))
        fixed = planned(AbstractPPL.fix(latent, (; a=0.5)))
        @test logdensity(fixed, Float64[]) == 0.0

        program = @bugs begin
            tau ~ dnorm(1, 1)
            for i in 1:2
                precision[i] = i * tau
                y[i] ~ dnorm(0, precision[i])
            end
        end
        model = planned(compile(program, (; y=zeros(2)), (; tau=1.0)))
        @test logdensity(model, [-1.0]) == -Inf
        wrapper = gradient(model)
        v, g = logdensity_and_gradient(wrapper, [-1.0])
        @test v == -Inf
        @test all(isnan, g)
        @test last(logdensity_and_gradient(wrapper, [1.0])) ≈ [1.0]
    end
end
