# Check a named event chain by chain: how often each chain was inside it, how
# many times it went in, and how long it stayed. Uses only Base, so it also
# works on indicators computed from ordinary `sample` output:
#
#     include("examples/lapwing_event.jl")
#     event_runs([d.params[@varname(Na[2])] < 401.71 for d in draws])
#
# On the CSVs written by lapwing_geometry.jl:
#
#     julia examples/lapwing_event.jl results original 401.71

"""
    event_runs(inside)

Summarize one chain's visits to an event. `inside[k]` says whether draw `k` was
in the event. `entries` counts moves from outside to inside, so a chain that
starts inside and never leaves has none. `longest` is the longest run of
consecutive draws inside.
"""
function event_runs(inside)
    entries = longest = run = 0
    previous = true # a chain that starts inside has not entered
    for now in inside
        entries += now && !previous
        run = now ? run + 1 : 0
        longest = max(longest, run)
        previous = now
    end
    return (; share=count(inside) / length(inside), entries, longest)
end

function read_columns(path, wanted, n)
    lines = readlines(path)
    0 < n < length(lines) ||
        throw(ArgumentError("Requested $n draws, but $path has $(length(lines) - 1)"))
    header = split(first(lines), ',')
    columns = [something(findfirst(==(w), header)) for w in wanted]
    rows = lines[2:(n + 1)]
    return [[split(row, ',')[c] for row in rows] for c in columns]
end

# Events are `variable < cutoff`. The last column uses `min_trial_a2`, the
# smallest year-two adult value at any position the transition evaluated.
function lapwing_event(dir, arm, cutoff; variable="Na[2]", n=400)
    println("$arm: $variable < $cutoff, first $n retained draws per chain")
    println("chain\tshare\tentries\tlongest\tdiv\tdiv_returned_inside\ttried_nonpositive")
    for chain in 1:4
        (x,) = read_columns(joinpath(dir, "draws-$arm-$chain.csv"), [variable], n)
        inside = parse.(Float64, x) .< cutoff
        div, lowest = read_columns(
            joinpath(dir, "events-$arm-$chain.csv"), ["div", "min_trial_a2"], n
        )
        divergent = div .== "1"
        s = event_runs(inside)
        println(
            join(
                (
                    chain,
                    round(s.share; digits=4),
                    s.entries,
                    s.longest,
                    count(divergent),
                    count(divergent .& inside),
                    count(<=(0), parse.(Float64, lowest)),
                ),
                '\t',
            ),
        )
        if allequal(inside)
            println("  chain $chain: MCSE is not estimable from a constant trace")
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    2 <= length(ARGS) <= 4 || error(
        "Usage: lapwing_event.jl <results-dir> <original|logsum|innovation> [cutoff=401.71] [draws=400]",
    )
    lapwing_event(
        ARGS[1],
        ARGS[2],
        length(ARGS) >= 3 ? parse(Float64, ARGS[3]) : 401.71;
        n=length(ARGS) == 4 ? parse(Int, ARGS[4]) : 400,
    )
end
