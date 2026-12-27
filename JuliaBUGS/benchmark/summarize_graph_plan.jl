# Read the CSV emitted by graph_plan.jl. Pass multiple files to combine
# disjoint model sets measured with the same backend. Use --unpaired
# when the two modes were measured in separate processes.
using Statistics: median, mean
using Printf: @printf, @sprintf

function timings(paths)
    fields = "model,mode,dimension,round,density_ns,density_bytes,gradient_ns,gradient_bytes,setup_seconds,first_gradient_seconds,backend"
    records = Dict{Tuple{String,String,Int},NamedTuple}()
    models = String[]
    backends = Set{String}()
    for path in paths
        open(path) do io
            readline(io) == fields || error("Unexpected benchmark header in $path")
            for row in eachline(io)
                col = split(row, ',')
                length(col) == 11 || error("Incomplete row in $path")
                name, mode = String.(col[1:2])
                round = parse(Int, col[4])
                key = (name, mode, round)
                haskey(records, key) && error("Duplicate timing $key")
                name in models || push!(models, name)
                push!(backends, col[end])
                records[key] = (
                    dim=parse(Int, col[3]),
                    density=parse(Float64, col[5]),
                    time=parse(Float64, col[7]),
                    bytes=parse(Float64, col[8]),
                )
            end
        end
    end
    length(backends) == 1 || error("Supply data from exactly one AD backend")
    rounds = sort!(unique(k[3] for k in keys(records)))
    isempty(rounds) && error("No samples")
    rounds == 1:last(rounds) || error("Missing round number")
    for m in models
        modes = ["source", "plan"]
        any(r -> haskey(records, (m, "graph", r)), rounds) && push!(modes, "graph")
        dim = records[(m, "plan", 1)].dim
        for k in modes, r in rounds
            haskey(records, (m, k, r)) || error("Missing $k round $r for $m")
            v = records[(m, k, r)]
            v.dim == dim || error("Incompatible dimensions for $m")
            all(t -> isfinite(t) && t > 0, (v.time, v.density)) ||
                error("Nonpositive or invalid timing")
        end
    end
    return records, models, rounds, only(backends)
end

function comparison(data, names, rounds, baseline; paired=true)
    value(m, k, r, f) = getproperty(data[(m, k, r)], f)
    stat(m, k, f) = median([value(m, k, r, f) for r in rounds])
    ratio(m, f) = stat(m, baseline, f) / stat(m, "plan", f)
    # A change in host load can move both modes at once. Pairing by
    # round and taking the median can then differ from dividing medians.
    within(m) =
        median([value(m, baseline, r, :time) / value(m, "plan", r, :time) for r in rounds])
    wins(m) = count(r -> value(m, "plan", r, :time) < value(m, baseline, r, :time), rounds)
    geomean(v) = exp(mean(log, v))
    title = uppercasefirst(baseline)
    extra = paired ? " Median paired ratio | Wins |" : ""
    println("| Model | $title μs | Plan μs | $title / plan |$extra $title B | Plan B |")
    println("|---|---:|---:|---:|", paired ? "---:|---:|" : "", "---:|---:|")
    for name in names
        cells = if paired
            @sprintf(" %.3f× | %d/%d |", within(name), wins(name), length(rounds))
        else
            ""
        end
        @printf(
            "| %s | %.3f | %.3f | %.3f× |%s %.0f | %.0f |\n",
            name,
            stat(name, baseline, :time) / 1000,
            stat(name, "plan", :time) / 1000,
            ratio(name, :time),
            cells,
            stat(name, baseline, :bytes),
            stat(name, "plan", :bytes)
        )
    end
    function group(models)
        println(length(models), " models")
        for field in (:time, :density)
            ratios = ratio.(models, field)
            @printf(
                "%-8s geometric mean %.5f×, median %.5f×, lower plan median %d/%d\n",
                string(field),
                geomean(ratios),
                median(ratios),
                count(>(1), ratios),
                length(models)
            )
        end
        if paired
            @printf(
                "Geometric mean of per-model median paired ratios %.5f×\n",
                geomean(within.(models))
            )
            println(
                "Paired gradient wins ",
                sum(wins, models),
                "/",
                length(models) * length(rounds),
            )
        end
        if all(
            name -> stat(name, baseline, :bytes) > 0 && stat(name, "plan", :bytes) > 0,
            models,
        )
            @printf(
                "Geometric mean gradient allocation reduction %.3f%%\n",
                100 * (1 - 1 / geomean(ratio.(models, :bytes)))
            )
        end
    end
    group(names)
    shared = ["schools", "orange_trees_multivariate", "jaws", "birats"]
    if issubset(shared, names) && length(names) > length(shared)
        println("Excluding the four shared multivariate normal examples")
        group(setdiff(names, shared))
    end
end

function summarize(args)
    paths = filter(!=("--unpaired"), args)
    paired = "--unpaired" ∉ args
    data, names, rounds, backend = timings(paths)
    println(backend, " over ", length(rounds), " rounds")
    comparison(data, names, rounds, "source"; paired)
    graph_names = filter(m -> haskey(data, (m, "graph", 1)), names)
    if !isempty(graph_names)
        println("\nOrdinary graph compared with the plan")
        comparison(data, graph_names, rounds, "graph"; paired)
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    summarize(ARGS)
end
