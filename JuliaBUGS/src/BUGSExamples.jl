"""
    BUGSExamples

The classic BUGS examples, read from the `BUGSExamples/` directory that ships with the package.

Each example is a folder holding `example.toml`, the original program as `model.bugs`, and `data.json`, `inits.json`, `inits_alternative.json`, and `reference.json` where the example has them.
The package reads examples that are neither blocked nor lazy when it loads.
`VOLUME_1`, `VOLUME_2`, and `VOLUME_3` hold the examples of each volume as `NamedTuple`s, and every example is also bound by its key, so `VOLUME_1.rats` and `rats` are the same [`Example`](@ref).

Examples marked `blocked` in `example.toml` cannot compile yet, and examples marked `lazy` are too large to read at load time.
Neither is in the `VOLUME_N` tuples.
Both can be read explicitly with [`load`](@ref) and are shown by [`list`](@ref).
"""
module BUGSExamples

using TOML
using JSON
using OrderedCollections: OrderedDict
using JuliaBUGS: JuliaBUGS

"""
    Example

One BUGS example.
`model_def` is the parsed program, the expression held by the `BUGSModelDef` that `@bugs` would return, and `original_syntax_program` is the program text it was parsed from.
`data`, `inits`, and `inits_alternative` are `NamedTuple`s, empty when the example has none.
`reference_results` is a `NamedTuple` of the summaries published with the example, or `nothing`.
"""
struct Example{DNT<:NamedTuple,INT<:NamedTuple,INT2<:NamedTuple,RNT}
    name::String
    model_def::Expr
    original_syntax_program::String
    data::DNT
    inits::INT
    inits_alternative::INT2
    reference_results::RNT
end

function Example(name, model_def::JuliaBUGS.BUGSModelDef, rest...)
    return Example(name, model_def.model_def, rest...)
end

struct Entry
    volume::Symbol
    key::Symbol
    name::String
    blocked::Union{Nothing,String}
    lazy::Bool
end

# Looked up on every use rather than stored, so a relocated depot still finds the files.
root() = joinpath(pkgdir(JuliaBUGS), "BUGSExamples")
folder(e::Entry) = joinpath(root(), string(e.volume), string(e.key))

const ORDER = Dict(
    :volume_1 => (
        :rats,
        :pumps,
        :dogs,
        :seeds,
        :surgical_simple,
        :surgical_realistic,
        :magnesium,
        :salm,
        :equiv,
        :dyes,
        :stacks,
        :epil,
        :blockers,
        :oxford,
        :lsat,
        :bones,
        :inhalers,
        :mice,
        :kidney,
        :leuk,
        :leukfr,
    ),
    :volume_2 => (
        :dugongs,
        :orange_trees,
        :orange_trees_multivariate,
        :biopsies,
        :eyes,
        :hearts,
        :air,
        :cervix,
        :jaws,
        :birats,
        :schools,
        :ice,
        :beetles,
        :alligators,
        :endo,
        :stagnant,
        :asia,
    ),
    :volume_3 => (
        :camel,
        :eye_tracking,
        :fire,
        :circle,
        :hollow_square,
        :parallelogram,
        :ring,
        :square_minus_circle,
        :hepatitis,
        :hepatitis_me,
        :hips1,
        :hips2,
        :hips3,
        :hips4,
        :jama,
        :pig_weights,
        :bayes_factors,
        :st_veit_klinglberg,
    ),
)

# A precompilation dependency, so an edited example file in a checkout rebuilds the cache.
function tracked(path::AbstractString)
    Base.include_dependency(path)
    return path
end

read_toml(path) = TOML.parsefile(tracked(path))
read_json(path) = JSON.parsefile(tracked(path); dicttype=OrderedDict{String,Any})

from_json(x::AbstractDict) =
    NamedTuple{Tuple(Symbol.(keys(x)))}(Tuple(from_json.(values(x))))
from_json(::Nothing) = missing
from_json(x) = x

# Nested arrays are rows: `[[1, 2], [3, 4]]` is the matrix `[1 2; 3 4]`.
function from_json(x::AbstractVector)
    if !isempty(x) && all(e -> e isa AbstractVector, x)
        rows = map(from_json, x)
        allequal(map(size, rows)) || error("ragged array: $(map(size, rows))")
        return promote_elements(stack(rows; dims=1))
    end
    return promote_elements(map(from_json, x))
end

# One element type, as in a Julia array literal, so `[1, 2.5]` is a `Vector{Float64}`.
function promote_elements(x::AbstractArray)
    isempty(x) && return x
    return convert(AbstractArray{mapreduce(typeof, promote_type, x)}, x)
end

function read_optional(path)
    isfile(path) || return nothing
    return from_json(read_json(path))
end

"""
    load(dir::AbstractString)

Read the example stored in the directory `dir`.
"""
function load(dir::AbstractString)
    tracked(dir)
    meta = read_toml(joinpath(dir, "example.toml"))
    program = read(tracked(joinpath(dir, "model.bugs")), String)
    model_def = JuliaBUGS.BUGSModelDef(program; replace_period=false)
    data = something(read_optional(joinpath(dir, "data.json")), NamedTuple())
    inits = something(read_optional(joinpath(dir, "inits.json")), NamedTuple())
    inits_alternative = something(
        read_optional(joinpath(dir, "inits_alternative.json")), NamedTuple()
    )
    reference_results = read_optional(joinpath(dir, "reference.json"))
    return Example(
        meta["name"], model_def, program, data, inits, inits_alternative, reference_results
    )
end

# Every folder holding an `example.toml`, as entries in each volume's order.
function entries(root::AbstractString)
    out = Entry[]
    for volume in filter(startswith("volume_"), readdir(tracked(root)))
        volume_dir = tracked(joinpath(root, volume))
        order = get(ORDER, Symbol(volume), ())
        keys = sort(
            filter(
                key -> isfile(joinpath(volume_dir, key, "example.toml")),
                readdir(volume_dir),
            );
            by=key -> (something(findfirst(==(Symbol(key)), order), typemax(Int)), key),
        )
        for key in keys
            meta = read_toml(joinpath(volume_dir, key, "example.toml"))
            push!(
                out,
                Entry(
                    Symbol(volume),
                    Symbol(key),
                    meta["name"],
                    get(meta, "blocked", nothing),
                    get(meta, "lazy", false),
                ),
            )
        end
    end
    repeated = [k for k in unique(e.key for e in out) if count(e -> e.key === k, out) > 1]
    isempty(repeated) || error("keys used in more than one volume: $(join(repeated, ", "))")
    return out
end

const ENTRIES = entries(root())

function entry(volume::Symbol, key::Symbol)
    i = findfirst(e -> e.volume === volume && e.key === key, ENTRIES)
    i === nothing && error("no example $key in $volume")
    return ENTRIES[i]
end

function entry(key::Symbol)
    i = findfirst(e -> e.key === key, ENTRIES)
    i === nothing && error("no example $key")
    return ENTRIES[i]
end

"""
    load(key::Symbol)
    load(volume::Symbol, key::Symbol)

Read an example by key, including the blocked and lazy ones that `VOLUME_N` leave out.
"""
load(key::Symbol) = load(folder(entry(key)))
load(volume::Symbol, key::Symbol) = load(folder(entry(volume, key)))

const VOLUMES = let groups = OrderedDict{Symbol,Vector{Pair{Symbol,Example}}}()
    for e in ENTRIES
        (e.blocked === nothing && !e.lazy) || continue
        push!(get!(groups, e.volume, Pair{Symbol,Example}[]), e.key => load(folder(e)))
    end
    NamedTuple{Tuple(keys(groups))}(Tuple((; group...) for group in values(groups)))
end

for (volume, examples) in pairs(VOLUMES)
    @eval const $(Symbol(uppercase(string(volume)))) = $examples
    for (key, example) in pairs(examples)
        @eval const $key = $example
    end
end

# The names these examples had before they were stored as files.
const vol_1 = VOLUME_1
const vol_2 = VOLUME_2
const ice = load(:volume_2, :ice)

"""
    volumes()

The examples that load with the package, as a `NamedTuple` of `NamedTuple`s keyed by volume.
`volumes().volume_1` is `VOLUME_1`.
"""
volumes() = VOLUMES

"""
    list([io::IO=stdout])

Print every example on disk, grouped by volume, marking the blocked and lazy ones.
"""
function list(io::IO=stdout)
    for volume in unique(e.volume for e in ENTRIES)
        println(io, replace(titlecase(string(volume)), "_" => " "))
        for e in filter(e -> e.volume === volume, ENTRIES)
            note = if e.blocked !== nothing
                "  [blocked: $(e.blocked)]"
            elseif e.lazy
                "  [load on demand]"
            else
                ""
            end
            println(io, "  ", rpad(e.key, 26), e.name, note)
        end
    end
    return nothing
end

end
