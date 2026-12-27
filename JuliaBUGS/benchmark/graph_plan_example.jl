# Run from JuliaBUGS with --project=benchmark.
using ADTypes, JuliaBUGS, LogDensityProblems, Mooncake

# Each draw reads two successive means. The first two means both depend on x[1].
function lagged_graph(x)
    n = length(x)
    prev = [1; 1:(n - 1)]
    program = @bugs begin
        x[1] ~ dnorm(0, 1)
        for i in 1:N
            mu[i] = x[prev[i]] / 4
        end
        for j in 1:(N - 1)
            x[j + 1] ~ dnorm(mu[j] + mu[j + 1], 1)
        end
    end
    return compile(program, (; N=n, prev), (; x=copy(x)))
end

# Differentiate the Gaussian residuals by hand in x[1], ..., x[N] order.
function reference(x)
    value = -(length(x) * log(2π) + x[1]^2) / 2
    grad = zeros(length(x))
    grad[1] = -x[1]
    for k in 2:length(x)
        i = max(1, k - 2)
        j = k - 1
        r = x[k] - (x[i] + x[j]) / 4
        value -= r^2 / 2
        grad[k] -= r
        grad[i] += r / 4
        grad[j] += r / 4
    end
    return value, grad
end

function check_gradients(graph, model, x, ad)
    target = JuliaBUGS.BUGSModelWithGradient(model, ad)
    @assert target.base_model.evaluation_mode isa JuliaBUGS.UseGraphPlan
    for q in (x, x .+ 0.125, x)
        lp, g = LogDensityProblems.logdensity_and_gradient(target, q)
        expected, grad = reference(q)
        @assert lp ≈ LogDensityProblems.logdensity(graph, q)
        @assert lp ≈ expected && g ≈ grad
    end
    println(nameof(typeof(ad)), " agrees with the analytic gradient at all three calls")
end

initial = sin.(1.0:12.0)
graph = lagged_graph(initial)
model = JuliaBUGS.set_evaluation_mode(graph, JuliaBUGS.UseGraphPlan())
x = JuliaBUGS.getparams(model)
@assert x == JuliaBUGS.getparams(graph) == initial

# These internal types are useful for inspecting a plan during development.
batches = model.evaluation_mode.plan.batches
loop = only(b for b in batches if b isa JuliaBUGS.Model._RepeatedBatch)
@assert loop.rounds == length(x) - 1
println("Plan has ", length(batches), " batches and ", loop.rounds, " complete rounds")
check_gradients(graph, model, x, AutoMooncake(; config=nothing))
check_gradients(graph, model, x, AutoMooncakeForward(; config=nothing))
