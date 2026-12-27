# julia --threads=4 --startup-file=no --project=benchmark benchmark/check_graph_plan_threads.jl
include("graph_plan.jl")
using Test

function exercise_workers(model, targets, input, reference)
    calls = 128
    ids = zeros(Int, length(targets))
    # Alternate a dense vector and a contiguous view. This also exercises
    # the last-specialization cache under simultaneous signature changes.
    Threads.@threads :static for w in eachindex(targets)
        ids[w] = Threads.threadid()
        for j in 1:calls
            k = mod1(w + 3 * j, length(input))
            q = input[k]
            vector = isodd(j + w) ? q : view(q, :)
            expected, grad = reference[k]
            @assert isapprox(
                LogDensityProblems.logdensity(model, vector), expected; rtol=1e-10
            )
            value, g = LogDensityProblems.logdensity_and_gradient(targets[w], q)
            @assert value == expected && g == grad
        end
    end
    @test allunique(ids)
    @test length(model.evaluation_mode.evaluate.specializations) == 2
    return calls * length(ids)
end

function threaded_checks(name, workers)
    graph = benchmark_model(name)
    x = JuliaBUGS.getparams(graph)
    inputs = [x .+ 0.0001 .* cos.(j .* eachindex(x)) for j in 1:13]
    backup = deepcopy(inputs)
    model = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
    env = deepcopy(model.evaluation_env)
    ad = AutoMooncake(; config=nothing)
    serial = JuliaBUGS.BUGSModelWithGradient(model, ad)
    reference = map(inputs) do q
        value, gradient = LogDensityProblems.logdensity_and_gradient(serial, q)
        @test isfinite(value) && all(isfinite, gradient)
        @test isapprox(value, LogDensityProblems.logdensity(graph, q); rtol=1e-10)
        (value, gradient)
    end
    targets = [JuliaBUGS.BUGSModelWithGradient(model, ad) for _ in 1:workers]
    @test all(t -> t.base_model.evaluation_mode isa JuliaBUGS.UseGraphPlan, targets)
    calls = Base.invokelatest(exercise_workers, model, targets, inputs, reference)
    @test inputs == backup
    @test isequal(model.evaluation_env, env)
    @info "Concurrent plan" name workers calls
end

function run_threaded_checks()
    workers = Threads.nthreads(:default)
    workers > 1 || throw(ArgumentError("Start Julia with at least two threads"))
    BLAS.set_num_threads(1)
    Random.seed!(289)
    @testset "Shared plan and private gradients" begin
        for name in (:rats, :choices8, :lagged, :birats)
            threaded_checks(name, workers)
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    run_threaded_checks()
end
