# Standalone experiment on platforms supporting @cfunction with closures.
# julia --threads=1 --project=benchmark benchmark/graph_plan_abi.jl [pumps rats ...]
include("graph_plan.jl")
using JuliaBUGS.AbstractPPL: value_and_gradient!!

# Only called synchronously by the Julia code below. The caller roots both
# buffers for the duration of the call. Keep a Vector of the exact type used
# to prepare Mooncake, and never lend cache-owned storage to the caller.
struct GradientCallback{P}
    prep::P
    input::Vector{Cdouble}
end

function (f::GradientCallback)(src::Ptr{Cdouble}, dst::Ptr{Cdouble}, n::Csize_t)::Cdouble
    try
        x = f.input
        (n == length(x) && src != C_NULL && dst != C_NULL) || return NaN
        GC.@preserve x unsafe_copyto!(pointer(x), src, length(x))
        lp, g = value_and_gradient!!(f.prep, x)
        (g isa Vector{Cdouble} && length(g) == n) || return NaN
        GC.@preserve g unsafe_copyto!(dst, pointer(g), length(g))
        return lp
    catch
        # Exceptions cannot propagate across the C boundary. Validation
        # below rejects NaNs on every input used in this benchmark.
        return NaN
    end
end

function call_gradient(handle, x::Vector{Cdouble}, out::Vector{Cdouble})
    @assert length(x) == length(out)
    GC.@preserve handle x out begin
        entry = Base.unsafe_convert(Ptr{Cvoid}, handle)
        return ccall(
            entry,
            Cdouble,
            (Ptr{Cdouble}, Ptr{Cdouble}, Csize_t),
            pointer(x),
            pointer(out),
            length(x),
        )
    end
end

function time_gradient(f::F, x, out) where {F}
    f(x, out)
    sample = median(Chairmarks.@be $f($x, $out) seconds = 0.12)
    return sample.time * 1e6, sample.bytes
end

function compare_gradient_abi(name, target, x)
    prep = target.prep
    out = similar(x)
    callback = GradientCallback(prep, similar(x))
    handle = @cfunction($callback, Cdouble, (Ptr{Cdouble}, Ptr{Cdouble}, Csize_t))
    native(q, dest) = call_gradient(handle, q, dest)
    api(q, _) = LogDensityProblems.logdensity_and_gradient(target, q)
    cache(q, _) = value_and_gradient!!(prep, q)
    function inplace(q, dest)
        lp, g = value_and_gradient!!(prep, q)
        copyto!(dest, g)
        return lp
    end

    for i in 1:12
        q = x .+ 0.001 .* sin.(i .* eachindex(x))
        original = copy(q)
        lp, g = api(q, out)
        @assert isfinite(lp) && all(isfinite, g)
        @assert inplace(q, out) ≈ lp && out ≈ g
        fill!(out, NaN)
        @assert native(q, out) ≈ lp && out ≈ g
        v, b = cache(q, out)
        @assert v ≈ lp && b ≈ g && q == original && !Base.mightalias(g, b)
        i % 4 == 0 && GC.gc()
    end
    cases = Any[(:public, api), (:cache, cache), (:inplace, inplace), (:native, native)]
    results = Dict(k => Tuple{Float64,Float64}[] for (k, _) in cases)
    for i in 1:8
        for (label, f) in circshift(cases, i - 1)
            push!(results[label], time_gradient(f, x, out))
        end
    end
    for (label, _) in cases
        runs = results[label]
        println(join((name, label, median(first.(runs)), median(last.(runs))), ','))
    end
    flush(stdout)
end

function run_gradient_abi(args)
    BLAS.set_num_threads(1)
    println("model,entry,microseconds,bytes")
    selected = isempty(args) ? (:pumps, :rats, :plate, :lsat, :recurrence) : Symbol.(args)
    for name in selected
        Random.seed!(123)
        m = JuliaBUGS.set_evaluation_mode(benchmark_model(name), JuliaBUGS.UseGraphPlan())
        target = JuliaBUGS.BUGSModelWithGradient(m, AutoMooncake(; config=nothing))
        Base.invokelatest(compare_gradient_abi, name, target, JuliaBUGS.getparams(m))
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    run_gradient_abi(ARGS)
end
