# Fixed-time integration experiment, not posterior sampling. Input starts come
# from the independently seeded stock random-walk chains in lapwing_sampling.jl.
include("lapwing_geometry.jl")
using Distributions: logistic

function replay_geometry(out)
    BLAS.set_num_threads(1)
    mkpath(out)
    m = lapwing_model(; initial=lapwing_start(1))
    anchor = JuliaBUGS.getparams(m)
    g = JuliaBUGS.set_evaluation_mode(m, JuliaBUGS.UseGeneratedLogDensityFunction())
    rw = normal_rwmh(g)
    chains = fetch.([Threads.@spawn lapwing_chain(i, "normal-rwmh", rw) for i in 1:4])
    labels = [
        coefficients
        @varname(sigy)
        [@varname(Na[t]) for t in 2:(data.T)]
        [@varname(N1[t]) for t in 2:(data.T - 1)]
    ]
    a2col = findfirst(==(@varname(Na[2])), labels)
    open(joinpath(out, "reference-tails.csv"), "w") do io
        csvrow(io, "chain,draw,adult2")
        for (i, c) in enumerate(chains), k in axes(c, 1)
            csvrow(io, i, k, c[k, a2col])
        end
    end
    # Quantiles learned from chains 1–2; chains 3–4 supply the replay positions.
    cuts = quantile(vcat(chains[1][:, a2col], chains[2][:, a2col]), [0.01, 0.05, 0.20])
    ref = vcat(chains[3:4]...)
    ref[:, 9] .= -log.(ref[:, 9])
    labels[9] = @varname(tauy)
    vars = JuliaBUGS.Model.model_parameters(m)
    ref = ref[:, Int[indexin(vars, labels)...]]
    p = Int[indexin(vars, JuliaBUGS.Model.model_parameters(g))...]
    C = cov(rw.proposal.proposal)[p, p] * (length(p) / 2.38^2)
    idx(v) = only(findall(==(v), vars))
    a, j, j3 = idx(@varname(Na[2])), idx(@varname(N1[2])), idx(@varname(N1[3]))
    a1, b1, ar, br =
        idx.([@varname(alpha1), @varname(beta1), @varname(alphar), @varname(betar)])
    function innovation(x)
        v = x[a] * exp(x[ar] + 2 * x[br]) * logistic(x[a1] + data.f[2] * x[b1])
        return (x[j3] - v) / sqrt(v)
    end
    rng = Xoshiro(10988)
    U = cholesky(Symmetric(C)).U
    # Common quantile strata, same 48 positions and physical momenta per arm
    # in each stratum. Sample without replacement (not posterior frequencies).
    bins = [searchsortedfirst(cuts, v) for v in ref[:, a]]
    cases = vcat([shuffle(rng, findall(==(k), bins))[1:48] for k in 1:4]...)
    momenta = [U \ randn(rng, length(vars)) for _ in cases]
    open(joinpath(out, "replay.csv"), "w") do io
        csvrow(
            io,
            "chart,eps,stratum,case,ref_chain,ref_draw,start_a2,invalid,finite_large_error,first_event_step,prev_a2,prev_z,prev_energy_error,event_a2,max_abs_energy_error",
        )
        for chart in (:original, :logsum, :innovation)
            tr = LapwingTrace(
                JuliaBUGS.BUGSModelWithGradient(m, AutoForwardDiff()),
                chart == :innovation ? RecruitmentChart(j3, a1, b1, ar, br) : chart,
                [a],
                [j],
                0,
                0,
                zeros(length(vars)),
                Inf,
                NaN,
                NaN,
            )
            @assert anchor[a] == 1000
            D = chart_derivative(tr, anchor)
            M = Matrix(Symmetric(D * C * D'))
            h = Hamiltonian(DenseEuclideanMetric(M), AbstractMCMC.LogDensityModel(tr))
            check_chart(tr, ref[argmin(ref[:, a]), :], M)
            yy = stack([sampler_coords(tr, x) for x in eachrow(ref)]; dims=1)
            L = cholesky(Symmetric(M)).L
            eigen = eigvals(Symmetric(L \ cov(yy) / L'))
            println((;
                chart, cuts, spectrum=extrema(eigen), condition=last(eigen) / first(eigen)
            ))
            flush(stdout)
            for (k, row) in enumerate(cases), eps in (0.18, 0.09)
                x = ref[row, :]
                z = AdvancedHMC.phasepoint(h, sampler_coords(tr, x), D' \ momenta[k])
                H0 = AdvancedHMC.energy(z)
                prev = z
                dH = 0.0
                maxerr = 0.0
                large = invalid = false
                step = 0
                for n in 1:round(Int, 1.44 / eps)
                    prev = z
                    z = AdvancedHMC.step(Leapfrog(eps), h, z)
                    dH = AdvancedHMC.energy(z) - H0
                    invalid = !isfinite(z) || !isfinite(dH)
                    large = !invalid && dH > 1000
                    !invalid && (maxerr = max(maxerr, abs(dH)))
                    if invalid || large
                        step = n
                        break
                    end
                end
                px = model_coords(tr, prev.θ)
                csvrow(
                    io,
                    chart,
                    eps,
                    bins[row],
                    k,
                    3 + (row - 1) ÷ 4000,
                    1 + (row - 1) % 4000,
                    x[a],
                    Int(invalid),
                    Int(large),
                    step,
                    px[a],
                    innovation(px),
                    AdvancedHMC.energy(prev) - H0,
                    model_coords(tr, z.θ)[a],
                    maxerr,
                )
            end
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    replay_geometry(only(ARGS))
end
