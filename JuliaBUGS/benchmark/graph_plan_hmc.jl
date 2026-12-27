# For the sampling packages use the JuliaBUGS test environment.
# julia --startup-file=no --threads=1 --project=test benchmark/graph_plan_hmc.jl
using AbstractMCMC, ADTypes, AdvancedHMC, JuliaBUGS, LinearAlgebra
using LogDensityProblems, MCMCChains, Mooncake, StableRNGs, Statistics
using JuliaBUGS: AbstractPPL

function sample_panel(model, rng, count)
    return AbstractMCMC.sample(
        rng,
        model,
        HMC(0.17, 7),
        count;
        n_adapts=0,
        initial_params=JuliaBUGS.getparams(model.base_model),
        discard_initial=64,
        progress=false,
        chain_type=Chains,
    )
end

function innovations(chain, names, n, steps, count)
    # A selection of multiple columns can retain the original chain order.
    # Read individual columns in the canonical panel order.
    data = reduce(hcat, [vec(Array(chain[name])) for name in names])
    @assert size(data) == (count, n * steps)
    a = reshape(data, count, n, steps)
    for t in steps:-1:2
        @views a[:, :, t] .-= 0.5 .* a[:, :, t - 1]
    end
    return mean(a), std(a)
end

function check_panel(model, n, steps)
    parameters = JuliaBUGS.model_parameters(model.base_model)
    indices = LinearIndices((n, steps))
    order = [indices[AbstractPPL.getoptic(vn).ix...] for vn in parameters]
    @assert isperm(order) && length(order) == n * steps
    for a in (zeros(n, steps), reshape(sin.(1.0:(n * steps)), n, steps))
        v, g = LogDensityProblems.logdensity_and_gradient(model, a[order])
        r = copy(a)
        @views r[:, 2:end] .-= 0.5 .* a[:, 1:(end - 1)]
        gradient = -r
        @views gradient[:, 1:(end - 1)] .+= 0.5 .* r[:, 2:end]
        @assert v ≈ -(length(a) * log(2π) + sum(abs2, r)) / 2
        @assert g ≈ gradient[order]
    end
end

function panel_sampling(n=8, steps=32, count=1024, rounds=10)
    BLAS.set_num_threads(1)
    @info "Versions" VERSION pkgversion(Mooncake) pkgversion(AdvancedHMC)
    program = @bugs begin
        for i in 1:N
            a[i, 1] ~ dnorm(0, 1)
            for t in 2:T
                mu[i, t - 1] = a[i, t - 1] * 0.5
                a[i, t] ~ dnorm(mu[i, t - 1], 1)
            end
        end
    end
    graph = compile(program, (; N=n, T=steps), (; a=zeros(n, steps)))
    vars = sort(
        JuliaBUGS.model_parameters(graph); by=vn -> reverse(AbstractPPL.getoptic(vn).ix)
    )
    names = Symbol.(vars)
    @assert length(vars) == n * steps
    models = []
    for (label, mode) in (
        (:plan, JuliaBUGS.UseGraphPlan), (:source, JuliaBUGS.UseGeneratedLogDensityFunction)
    )
        evaluated = JuliaBUGS.set_evaluation_mode(graph, mode())
        model = JuliaBUGS.BUGSModelWithGradient(evaluated, AutoMooncake(; config=nothing))
        @assert model.base_model.evaluation_mode isa mode
        if label == :plan
            @assert any(
                b -> b isa JuliaBUGS.Model._RepeatedBatch,
                evaluated.evaluation_mode.plan.batches,
            )
        end
        check_panel(model, n, steps)
        warm = Base.invokelatest(sample_panel, model, StableRNG(456), 8)
        moments = innovations(warm, names, n, steps, 8)
        @info "Warmed" label moments
        push!(models, (label, model))
    end
    println("mode,round,seconds,bytes,mean,sd")
    for r in 1:rounds, (label, model) in circshift(models, r - 1)
        GC.gc()
        run = @timed Base.invokelatest(sample_panel, model, StableRNG(7000 + r), count)
        m, s = innovations(run.value, names, n, steps, count)
        println(join((label, r, run.time, run.bytes, m, s), ','))
        flush(stdout)
        @assert abs(m) < 0.03 && abs(s - 1) < 0.03
    end
    return nothing
end

if abspath(PROGRAM_FILE) == @__FILE__
    panel_sampling()
end
