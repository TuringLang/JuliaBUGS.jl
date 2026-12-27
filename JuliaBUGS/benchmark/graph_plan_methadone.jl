# Independent gradient based on normal residuals, including all five bounded
# scale parameter transforms and their change-of-variable derivatives.
function methadone_positions(m)
    idx = Dict{Symbol,Vector{Int}}()
    for (i, vn) in enumerate(JuliaBUGS.model_parameters(m))
        name = JuliaBUGS.AbstractPPL.getsym(vn)
        optic = JuliaBUGS.AbstractPPL.getoptic(vn)
        loc = hasproperty(optic, :ix) ? only(optic.ix) : 1
        a = get!(idx, name, Int[])
        while length(a) < loc
            push!(a, 0)
        end
        @assert iszero(a[loc])
        a[loc] = i
    end
    @assert sort(reduce(vcat, values(idx))) == 1:LogDensityProblems.dimension(m)
    return (; idx...)
end

# The location tuple j maps each numbered parameter to a coordinate
# in graph order. ss accumulates sums of squared residuals, separately
# for the three random effects and the two sets of observations.
function methadone_reference(d, j, x)
    g = zeros(length(x))
    const_prior = (j.lambda..., j.mu_source..., j.mu_region..., j.beta...)
    lp = 0.0
    for i in const_prior
        g[i] = -x[i] * 0.0001
        lp -= (log(2π * 10000) + 0.0001 * x[i]^2) / 2
    end
    scales = (
        only(j.sd_person),
        only(j.sd_source),
        only(j.sd_region),
        only(j.sd_epsilon),
        only(j.sd_eta),
    )
    ps = map(i -> 1 / (1 + exp(-x[i])), scales)
    sd = 10 .* ps
    ss = zeros(5)
    for (k, positions, mu) in (
        (1, j.person_effect, 0),
        (2, j.source_effect, only(j.mu_source)),
        (3, j.region_effect, only(j.mu_region)),
    )
        for i in positions
            r = x[i] - (mu == 0 ? 0.0 : x[mu])
            ss[k] += r * r
            g[i] -= r / sd[k]^2
            mu == 0 || (g[mu] += r / sd[k]^2)
        end
    end
    b1, b2, b3, b4 = j.beta
    for i in 1:(d.n_indexed)
        reg = d.region_indexed[i]
        a, b, c = j.region_effect[reg],
        j.source_effect[reg],
        j.person_effect[d.person_indexed[i]]
        f1, f2, f3, f4 = d.x1[i], d.x2[i], d.x3[i], d.x4[i]
        s = d.source_indexed[i]
        r =
            d.outcome_y[i] -
            (x[b1] * f1 + x[b2] * f2 + x[b3] * f3 + x[b4] * f4 + x[a] + x[b] * s + x[c])
        ss[4] += r^2
        dv = r / sd[4]^2
        g[b1] += dv * f1
        g[b2] += dv * f2
        g[b3] += dv * f3
        g[b4] += dv * f4
        g[a] += dv
        g[b] += dv * s
        g[c] += dv
    end
    for i in 1:(d.n_nonindexed)
        reg = d.region_nonindexed[i]
        a, b, c = j.region_effect[reg], j.source_effect[reg], only(j.lambda)
        s = d.source_nonindexed[i]
        r = d.outcome_z[i] - (x[c] + x[a] + x[b] * s)
        ss[5] += r^2
        dv = r / sd[5]^2
        g[c] += dv
        g[a] += dv
        g[b] += dv * s
    end
    # For s=10p and p=logistic(q), the uniform prior plus the log
    # Jacobian simplifies to log(p*(1-p)). Its derivative is 1-2p.
    n = (d.n_persons, d.n_regions, d.n_regions, d.n_indexed, d.n_nonindexed)
    for k in eachindex(scales)
        p = ps[k]
        v = ss[k] / sd[k]^2
        lp += log(p * (1 - p)) - (n[k] * log(2π * sd[k]^2) + v) / 2
        g[scales[k]] = (v - n[k]) * (1 - p) + 1 - 2p
    end
    return lp, g
end

function check_methadone(graph, points, reference, gradients, label)
    @assert graph.transformed
    j = methadone_positions(graph)
    for (q, observed, g) in zip(points, reference, gradients)
        value, expected = methadone_reference(graph.data, j, q)
        @assert isapprox(observed, value; rtol=1e-9, atol=1e-9)
        @assert length(g) == length(expected) == 20438
        delta = maximum(abs.(g .- expected) ./ max.(1, abs.(expected)))
        @info "Analytic gradient on the large hierarchy" label delta
        @assert delta < 1e-7
    end
    return nothing
end
