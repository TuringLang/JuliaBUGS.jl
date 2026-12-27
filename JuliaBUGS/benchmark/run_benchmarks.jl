include("benchmark.jl")

examples_to_benchmark = [
    :rats, :pumps, :bones, :oxford, :epil, :lsat, :schools, :beetles, :air
]

# Run Stan benchmarks (suppress stderr for download messages)
stan_results = redirect_stderr(devnull) do
    benchmark_Stan_models(examples_to_benchmark)
end

# Create JuliaBUGS models (suppress stderr for warnings)
juliabugs_models = redirect_stderr(devnull) do
    [_create_JuliaBUGS_model(name) for name in examples_to_benchmark]
end

# Run JuliaBUGS benchmarks
generated_results = OrderedDict{Symbol,BenchmarkResult}()
plan_results = OrderedDict{Symbol,BenchmarkResult}()
fwddiff_results = OrderedDict{Symbol,BenchmarkResult}()
mooncake = AutoMooncake(; config=nothing)
for (name, model) in zip(examples_to_benchmark, juliabugs_models)
    @info "Benchmarking JuliaBUGS" name
    generated_results[name] = benchmark_JuliaBUGS_model(
        model, JuliaBUGS.UseGeneratedLogDensityFunction, mooncake
    )
    plan_results[name] = benchmark_JuliaBUGS_model(model, JuliaBUGS.UseGraphPlan, mooncake)
    fwddiff_results[name] = benchmark_JuliaBUGS_model(
        model, JuliaBUGS.UseGraph, AutoForwardDiff()
    )
end

# Write markdown directly to file (not stdout)
output_file = get(ENV, "BENCHMARK_OUTPUT", "benchmark_results.md")
open(output_file, "w") do io
    println(io, "## Benchmark Results\n")
    cpu_info = first(Sys.cpu_info())
    os_info = Sys.KERNEL
    println(io, "**Julia $(VERSION)** on $(cpu_info.model) ($(os_info))\n")
    println(io, "LD = log density. ∇ = log density + gradient. Times are warm medians.\n")
    println(
        io,
        "Generated and GraphPlan use reverse-mode Mooncake. ForwardDiff uses the ordinary graph.\n",
    )
    println(io, "### JuliaBUGS vs Stan\n")
    println(
        io,
        "JuliaBUGS time / Stan time (lower is better). Parameter counts show Stan / JuliaBUGS when they differ.\n",
    )
    println(
        io,
        "| Model | # Params | Generated LD | GraphPlan LD | Generated ∇ | GraphPlan ∇ | ForwardDiff ∇ |",
    )
    println(
        io,
        "|:------|---------:|-------------:|-------------:|------------:|------------:|--------------:|",
    )
    ratios = map(examples_to_benchmark) do name
        stan = stan_results[name]
        generated = generated_results[name]
        plan = plan_results[name]
        params = stan.dim == plan.dim ? string(plan.dim) : "$(stan.dim) / $(plan.dim)"
        stan_ld, stan_grad = extract_median_time(stan)
        generated_ld, generated_grad = extract_median_time(generated)
        plan_ld, plan_grad = extract_median_time(plan)
        _, fwddiff_grad = extract_median_time(fwddiff_results[name])
        @printf(
            io,
            "| %s | %s | %.2f× | %.2f× | %.2f× | %.2f× | %.2f× |\n",
            name,
            params,
            generated_ld / stan_ld,
            plan_ld / stan_ld,
            generated_grad / stan_grad,
            plan_grad / stan_grad,
            fwddiff_grad / stan_grad
        )
        generated_bytes = Chairmarks.median(generated.density_and_gradient_time).bytes
        plan_bytes = Chairmarks.median(plan.density_and_gradient_time).bytes
        return (
            ld=generated_ld / plan_ld,
            grad=generated_grad / plan_grad,
            bytes=iszero(generated_bytes) ? missing : plan_bytes / generated_bytes,
        )
    end
    println(
        io,
        "\n*Note: Stan benchmarks use hand-optimized Stan models, not direct BUGS translations. Comparison is illustrative only.*",
    )

    println(io, "\n### GraphPlan vs source generation\n")
    println(io, "Speedup = generated time / GraphPlan time. Above 1× favors GraphPlan.\n")
    println(io, "| Model | LD speedup | ∇ speedup | ∇ allocated bytes saved |")
    println(io, "|:------|-----------:|----------:|------------------------:|")
    function print_ratio(name, ld, grad, bytes)
        saved = ismissing(bytes) ? "N/A" : @sprintf("%.1f%%", 100 * (1 - bytes))
        @printf(io, "| %s | %.2f× | %.2f× | %s |\n", name, ld, grad, saved)
    end
    for (name, ratio) in zip(examples_to_benchmark, ratios)
        print_ratio(name, ratio.ld, ratio.grad, ratio.bytes)
    end
    # Aggregate byte ratios before converting them to percentage savings.
    geomean(f) = prod(f, ratios)^(1 / length(ratios))
    print_ratio(
        "**Geometric mean**",
        geomean(r -> r.ld),
        geomean(r -> r.grad),
        geomean(r -> r.bytes),
    )
end
