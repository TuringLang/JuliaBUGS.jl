# BUGS Parser

[`@bugs`](@ref) returns a callable [`BUGSModelDef`](@ref JuliaBUGS.BUGSModelDef). Its `model_def` field holds the Julia `Expr` used by the compiler.

For Julia input, `bugs_top` checks the existing syntax tree. `bugs_block_body` visits every statement in order, using any `LineNumberNode` entries for error locations. `@model` uses the same walker.

## Parsing BUGS strings

`to_julia_program` and `_bugs_string_input` share a translation from BUGS to Julia source. JuliaSyntax parses that source, handling operator precedence and numeric literals. `_bugs_string_input` then rewrites link functions such as `logit(p[i]) <- x` to `p[i] = logistic(x)`.

The parser separates signs from numeric literals and splits `<--` before reading assignments. Thus `x<-1` assigns `1` and `x<--1` assigns `-1`. `process_expression!` requires an operand after each operator. Powers group right and bind more tightly than unary signs, so `-a^b^c` means `-(a^(b^c))`.

By default, `process_variable!` replaces periods with underscores and rejects collisions such as `a.b` and `a_b` within a model. Pass `replace_period=false` to keep both names distinct.

`process_toplevel!` rejects any code after `model { ... }`, with one exception: WinBUGS files often keep data there, so it ignores everything from a `list(` that directly follows the model and warns. With `no_enclosure=true`, a stray closing brace is an error.
