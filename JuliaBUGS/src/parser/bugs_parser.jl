const WHITELIST = KSet"Whitespace Comment NewlineWs for in , { } ( ) [ ] : ; ~ < - = + * / ^ . Identifier Bool Integer Float"
const JULIA_RESERVED_WORDS_W_O_FOR = KSet"baremodule begin break catch const continue do export elseif end finally function global if import let local macro module quote return struct try using where while"

is_name_part(k) = k ∈ KSet"Identifier Bool" || k ∈ JULIA_RESERVED_WORDS_W_O_FOR

mutable struct ProcessState
    token_vec::Vector{Token}
    current_index::Int
    text::String
    # Only the public text translator needs a copy of the spelling and trivia.
    output::Union{Nothing,Vector{String}}
    original_names::Union{Nothing,Dict{String,String}}
end

function ProcessState(text::String, replace_period=true; emit_text=true)
    tokens = Token[]
    for t in tokenize(text; operators_as_identifiers=false)
        k = kind(t)
        # JuliaSyntax inserts zero-width errors while parsing non-Julia syntax.
        k == K"error" && isempty(t.range) && continue
        # A suffixed Julia operator such as +₁ has kind `+` but different semantics.
        JuliaSyntax.is_suffixed(t) &&
            parse_error(text, t.range, "Unsupported operator $(untokenize(t, text))")
        # Expose every sign to the grammar, including the one in `<-1` and
        # both in `<--x`. Preserve byte offsets; never splice the input mid-parse.
        i = first(t.range)
        if k == K"<--"
            for (j, op) in zip(t.range, (K"<", K"-", K"-"))
                push!(
                    tokens, Token(JuliaSyntax.SyntaxHead(op, JuliaSyntax.EMPTY_FLAGS), j:j)
                )
            end
        elseif k ∈ KSet"Integer Float" && text[i] in ('+', '-', '−')
            op = text[i] == '+' ? K"+" : K"-"
            j = nextind(text, i)
            push!(
                tokens,
                Token(JuliaSyntax.SyntaxHead(op, JuliaSyntax.EMPTY_FLAGS), i:(j - 1)),
            )
            push!(tokens, Token(t.head, j:last(t.range)))
        elseif k ∈ WHITELIST || k ∈ JULIA_RESERVED_WORDS_W_O_FOR
            push!(tokens, t)
        else
            parse_error(text, t.range, "Unexpected token $k")
        end
    end
    return ProcessState(
        tokens,
        1,
        text,
        emit_text ? String[] : nothing,
        replace_period ? Dict{String,String}() : nothing,
    )
end

function parse_error(text, range, msg)
    diagnostic = Diagnostic(first(range), last(range), :error, msg)
    throw(JuliaSyntax.ParseError(JuliaSyntax.SourceFile(text), [diagnostic], :none))
end

function parse_error(ps::ProcessState, msg)
    n = ncodeunits(ps.text)
    range = peek(ps) == K"EndMarker" ? ((n + 1):n) : ps.token_vec[ps.current_index].range
    return parse_error(ps.text, range, msg)
end

function peek(ps::ProcessState, n=1)
    i = ps.current_index + n - 1
    return i > length(ps.token_vec) ? K"EndMarker" : kind(ps.token_vec[i])
end

function peek_raw(ps::ProcessState)
    return if peek(ps) == K"EndMarker"
        "EOF"
    else
        untokenize(ps.token_vec[ps.current_index], ps.text)
    end
end

function emit!(ps::ProcessState, text)
    isnothing(ps.output) || push!(ps.output, text)
    return nothing
end

function consume!(ps::ProcessState, substitute=nothing)
    if !isnothing(ps.output)
        emit!(ps, isnothing(substitute) ? peek_raw(ps) : substitute)
    end
    ps.current_index += 1
    return nothing
end

function process_trivia!(ps::ProcessState, skip_newline=true)
    while peek(ps) ∈ KSet"Whitespace Comment" || (skip_newline && peek(ps) == K"NewlineWs")
        consume!(ps)
    end
end

function expect!(ps::ProcessState, expected, substitute=nothing)
    process_trivia!(ps)
    peek_raw(ps) == expected || parse_error(ps, "Expecting '$expected'")
    return consume!(ps, substitute)
end

function process_toplevel!(ps::ProcessState, no_enclosure=false)
    if no_enclosure
        emit!(ps, "begin ")
    else
        expect!(ps, "model", "")
        expect!(ps, "{", "begin ")
    end
    body = process_statements!(ps)
    if no_enclosure
        emit!(ps, "\nend") # do not let a final line comment hide the closing keyword
    else
        expect!(ps, "}", " end")
        process_trivia!(ps)
    end
    peek(ps) == K"EndMarker" ||
        parse_error(ps, "Unexpected token '$(peek_raw(ps))' after model body")
    return body
end

function process_statements!(ps::ProcessState)
    body = Expr(:block)
    process_trivia!(ps)
    while peek(ps) == K"for" || is_name_part(peek(ps))
        push!(body.args, peek(ps) == K"for" ? process_for!(ps) : process_assignment!(ps))
        process_trivia!(ps, false)
        if peek(ps) == K";"
            consume!(ps)
        elseif peek(ps) == K"for" || is_name_part(peek(ps))
            emit!(ps, ";") # adjacent statements on the same line
        end
        process_trivia!(ps)
    end
    return body
end

function process_assignment!(ps::ProcessState)
    lhs = process_variable!(ps)
    inverse = nothing
    if peek(ps) == K"("
        inverse = inverse_link(lhs)
        isnothing(inverse) && parse_error(ps, "Link function `$lhs` is not supported")
        consume!(ps)
        lhs = process_variable!(ps)
        expect!(ps, ")")
    end
    process_trivia!(ps)
    if peek(ps) == K"~"
        isnothing(inverse) ||
            error("Link functions on the LHS of a `~` are not supported: $lhs")
        consume!(ps)
        return Expr(:call, :~, lhs, process_tilde_rhs!(ps))
    elseif peek(ps) == K"="
        consume!(ps)
    elseif peek(ps) == K"<" && peek(ps, 2) == K"-"
        consume!(ps, "=")
        consume!(ps, "")
    else
        parse_error(ps, "Expecting ~, <- or = after a variable or link function")
    end
    rhs = process_expression!(ps)
    return Expr(:(=), lhs, isnothing(inverse) ? rhs : Expr(:call, inverse, rhs))
end

function process_for!(ps::ProcessState)
    consume!(ps)
    expect!(ps, "(", "  ")
    variable = process_variable!(ps)
    variable isa Symbol || parse_error(ps, "Loop variable must be a scalar")
    expect!(ps, "in")
    lower = process_expression!(ps)
    expect!(ps, ":")
    upper = process_expression!(ps)
    expect!(ps, ")", " ")
    expect!(ps, "{", " ")
    body = process_statements!(ps)
    expect!(ps, "}", " end")
    return Expr(:for, Expr(:(=), variable, Expr(:call, :(:), lower, upper)), body)
end

# Precedence climbing. Only powers bind inside a prefix sign. A power's
# right operand may itself be a power; all other binary operators group left.
function process_expression!(ps::ProcessState, minimum=1)
    lhs = process_operand!(ps)
    previous = nothing
    while true
        n = 1
        newline = false
        while peek(ps, n) ∈ KSet"Whitespace Comment NewlineWs"
            newline |= peek(ps, n) == K"NewlineWs"
            n += 1
        end
        k = peek(ps, n)
        precedence = if k ∈ KSet"+ -"
            1
        elseif k ∈ KSet"* /"
            2
        elseif k == K"^"
            3
        else
            0
        end
        precedence < minimum && return lhs
        op = Symbol(string(k))
        # In the text translation, move a continuation operator before a line
        # comment/newline. Dropping the newline would comment out the operand.
        if newline
            emit!(ps, " $op ")
            process_trivia!(ps)
            consume!(ps, "")
        else
            process_trivia!(ps)
            # In Julia `a[i -1]` is concatenation, not subtraction.
            consume!(
                ps, n > 1 && peek(ps, 2) ∉ KSet"Whitespace NewlineWs" ? "$op " : nothing
            )
        end
        rhs = process_expression!(ps, k == K"^" ? precedence : precedence + 1)
        if previous == k && k ∈ KSet"+ *"
            push!(lhs.args, rhs) # Julia represents unparenthesized + and * chains as n-ary calls
        else
            lhs = Expr(:call, op, lhs, rhs)
        end
        previous = k
    end
end

function process_operand!(ps::ProcessState)
    process_trivia!(ps)
    k = peek(ps)
    if k ∈ KSet"+ -"
        consume!(ps)
        adjacent_number = peek(ps) ∈ KSet"Integer Float"
        # Julia treats a sign alone at the end of a line as a function value.
        wrap = !isnothing(ps.output) && peek(ps) ∈ KSet"Whitespace Comment NewlineWs"
        wrap && emit!(ps, "(")
        operand = process_expression!(ps, 3)
        wrap && emit!(ps, ")")
        if adjacent_number && operand isa Number
            value = k == K"-" ? -operand : operand
            # The magnitude of typemin(Int) needs a wider type until the sign is applied.
            if value isa Integer && typemin(Int) <= value <= typemax(Int)
                return Int(value)
            end
            return value
        end
        return Expr(:call, Symbol(string(k)), operand)
    elseif k ∈ KSet"Integer Float"
        range = ps.token_vec[ps.current_index].range
        if k == K"Integer"
            value = JuliaSyntax.parse_int_literal(peek_raw(ps))
        else
            value, status = JuliaSyntax.parse_float_literal(
                Float64, ps.text, first(range), last(range) + 1
            )
            if status == :underflow && iszero(value)
                parse_error(ps, "Floating-point literal underflows to zero")
            end
        end
        consume!(ps)
        return value
    elseif k == K"("
        consume!(ps)
        expr = process_expression!(ps)
        expect!(ps, ")")
        return expr
    elseif is_name_part(k)
        variable = process_variable!(ps)
        return peek(ps) == K"(" ? process_call!(ps, variable) : variable
    end
    parse_error(
        ps, "Expecting a number, variable, function call or parenthesized expression"
    )
end

function process_call!(ps::ProcessState, name)
    name isa Symbol || parse_error(ps, "Expecting a function name")
    peek(ps) == K"(" || parse_error(ps, "Expecting '(' immediately after the function name")
    consume!(ps)
    call = Expr(:call, name == :step ? :_step : name)
    process_trivia!(ps)
    while peek(ps) != K")"
        push!(call.args, process_expression!(ps))
        process_trivia!(ps)
        peek(ps) == K"," || break
        consume!(ps)
        process_trivia!(ps)
    end
    expect!(ps, ")")
    return call
end

function process_tilde_rhs!(ps::ProcessState)
    start = isnothing(ps.output) ? 0 : length(ps.output) + 1
    dist = process_call!(ps, process_variable!(ps))
    process_trivia!(ps, false)
    peek_raw(ps) in ("T", "C") || return dist
    n = 2
    while peek(ps, n) ∈ KSet"Whitespace Comment NewlineWs"
        n += 1
    end
    peek(ps, n) == K"(" || return dist # T or C can start the next assignment
    wrapper = peek_raw(ps) == "C" ? :censored : :truncated
    consume!(ps, "")
    expect!(ps, "(", "")
    isnothing(ps.output) || insert!(ps.output, start, " $wrapper(")
    emit!(ps, ", ")
    call = Expr(:call, wrapper, dist)
    for delimiter in (",", ")")
        process_trivia!(ps)
        if peek_raw(ps) == delimiter
            emit!(ps, "nothing")
            push!(call.args, :nothing)
        else
            push!(call.args, process_expression!(ps))
        end
        expect!(ps, delimiter)
    end
    return call
end

function process_variable!(ps::ProcessState)
    process_trivia!(ps)
    is_name_part(peek(ps)) || parse_error(ps, "Expecting a variable name")
    token = ps.token_vec[ps.current_index]
    ps.current_index += 1
    dotted = peek(ps) == K"."
    while peek(ps) == K"."
        is_name_part(peek(ps, 2)) || parse_error(ps, "Expected a name after '.'")
        ps.current_index += 2
    end
    low = first(token.range)
    high = last(ps.token_vec[ps.current_index - 1].range)
    name = ps.text[low:thisind(ps.text, high)]
    replace_period = !isnothing(ps.original_names)
    output = dotted && replace_period ? replace(name, '.' => '_') : name
    key = normalize_identifier(output)
    if replace_period && occursin('_', output)
        previous = get!(ps.original_names, key, name)
        if previous != name && normalize_identifier(previous) != normalize_identifier(name)
            parse_error(
                ps.text,
                low:high,
                "`$previous` and `$name` both translate to `$key`. Rename one or pass `replace_period=false` to preserve periods.",
            )
        end
    end
    quote_name = dotted ? !replace_period : kind(token) != K"Identifier"
    emit!(ps, quote_name ? "var\"$name\"" : output)
    variable = Symbol(key)
    return peek(ps) == K"[" ? process_indexing!(ps, variable) : variable
end

function process_indexing!(ps::ProcessState, variable)
    ref = Expr(:ref, variable)
    expect!(ps, "[")
    while true
        process_trivia!(ps)
        if peek(ps) ∈ KSet", ]"
            emit!(ps, ":")
            push!(ref.args, :(:))
        elseif peek(ps) == K":"
            consume!(ps)
            push!(ref.args, :(:))
        else
            index = process_expression!(ps)
            process_trivia!(ps)
            if peek(ps) == K":"
                consume!(ps)
                index = Expr(:call, :(:), index, process_expression!(ps))
            end
            push!(ref.args, index)
        end
        process_trivia!(ps)
        peek(ps) == K"," || break
        consume!(ps)
    end
    expect!(ps, "]")
    return ref
end

to_julia_program(ps::ProcessState) = join(ps.output)
