module Parser

using MacroTools
using JuliaSyntax
using JuliaSyntax:
    @K_str, @KSet_str, tokenize, untokenize, normalize_identifier, Diagnostic, Token

include("utils.jl")
include("bugs_parser.jl")
include("bugs_macro.jl")

"""
    to_julia_program

Convert a BUGS program to a Julia program.

# Arguments
- `prog::String`: A string containing the BUGS program that needs to be converted.
- `replace_period::Bool=true`: Replace periods with underscores in names. If two distinct
names would become identical, throw `JuliaSyntax.ParseError`. Pass `false` to preserve
dotted names using Julia's `var"..."` syntax.
- `no_enclosure::Bool=false`: A flag to determine the enclosure processing strategy. 
If `true`, the parse will not enforce the requirement that the program body to be enclosed in
"model { ... }". 

"""
function to_julia_program(prog::String, replace_period=true, no_enclosure=false)
    return first(translate(prog, replace_period, no_enclosure))
end

function translate(prog, replace_period, no_enclosure)
    ps = ProcessState(prog, replace_period)
    process_toplevel!(ps, no_enclosure)
    program = to_julia_program(ps)
    return program, JuliaSyntax.parsestmt(Expr, program)
end

export to_julia_program

end
