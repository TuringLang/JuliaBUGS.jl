# BUGS Parser

[`@bugs`](@ref) returns a callable [`BUGSModelDef`](@ref JuliaBUGS.BUGSModelDef). Its `model_def` field holds the Julia `Expr` used by the compiler.

For Julia input, `bugs_top` checks the existing syntax tree. `bugs_block_body` visits every statement in order, using any `LineNumberNode` entries for error locations. `@model` uses the same walker.

## Parsing BUGS strings

`_bugs_string_input` builds the syntax tree directly from [JuliaSyntax tokens](https://julialang.github.io/JuliaSyntax.jl/dev/api/#JuliaSyntax.tokenize). For example, `logit(p[i]) <- x` becomes `p[i] = logistic(x)`. Only `to_julia_program` requests a text translation.

The parser separates signs from numeric literals and splits `<--` before reading assignments. Thus `x<-1` assigns `1` and `x<--1` assigns `-1`. `process_expression!` requires an operand after each operator. Powers group right and bind more tightly than unary signs, so `-a^b^c` means `-(a^(b^c))`.

By default, `process_variable!` replaces periods with underscores and rejects collisions such as `a.b` and `a_b` within a model. Pass `replace_period=false` to keep both names distinct.

`process_toplevel!` requires the entire input to be consumed. Only whitespace and comments may follow `model { ... }`. With `no_enclosure=true`, a stray closing brace is an error. The parser reports syntax errors at the original token or at the end of the input.
