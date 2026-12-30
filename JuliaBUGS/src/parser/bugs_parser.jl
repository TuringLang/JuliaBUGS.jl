const WHITELIST = KSet"Whitespace Comment NewlineWs for in , { } ( ) [ ] : ; ~ < - = + * / ^ . Identifier Bool Integer Float"
const JULIA_RESERVED_WORDS_W_O_FOR = KSet"baremodule begin break catch const continue do export elseif end finally function global if import let local macro module quote return struct try using where while"

is_name_part(k) = k ∈ KSet"Identifier Bool" || k ∈ JULIA_RESERVED_WORDS_W_O_FOR

mutable struct ProcessState
    token_vec::Vector{Token}
    current_index::Int
    text::String
    output::Vector{String}
    original_names::Union{Nothing,Dict{String,String}}
end

function ProcessState(text::String, replace_period=true)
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
        tokens, 1, text, String[], replace_period ? Dict{String,String}() : nothing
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

function consume!(ps::ProcessState, substitute=peek_raw(ps))
    push!(ps.output, substitute)
    ps.current_index += 1
    return nothing
end

function process_trivia!(ps::ProcessState, skip_newline=true)
    while peek(ps) ∈ KSet"Whitespace Comment" || (skip_newline && peek(ps) == K"NewlineWs")
        consume!(ps)
    end
end

# Within a statement, Julia can read a newline as a row separator in an
# index or a sign as a standalone function. Keep line breaks between statements.
function process_inline_trivia!(ps::ProcessState)
    while peek(ps) ∈ KSet"Whitespace Comment NewlineWs"
        consume!(ps, peek(ps) == K"Whitespace" ? peek_raw(ps) : " ")
    end
end

function expect!(ps::ProcessState, expected, substitute=expected)
    process_inline_trivia!(ps)
    peek_raw(ps) == expected || parse_error(ps, "Expecting '$expected'")
    return consume!(ps, substitute)
end

function process_toplevel!(ps::ProcessState, no_enclosure=false)
    process_trivia!(ps)
    if no_enclosure
        push!(ps.output, "begin ")
    else
        expect!(ps, "model", "")
        process_trivia!(ps)
        expect!(ps, "{", "begin ")
    end
    process_statements!(ps)
    if no_enclosure
        push!(ps.output, "\nend") # do not let a final line comment hide the closing keyword
    else
        expect!(ps, "}", " end")
        process_trivia!(ps)
        # WinBUGS files often keep data and initial values after the model.
        if peek_raw(ps) == "list" && peek(ps, 2) == K"("
            @warn "Ignoring the data after the model, from the first `list(` to the end of the text. Pass data and initial values as `NamedTuple`s instead."
            return nothing
        end
    end
    peek(ps) == K"EndMarker" ||
        parse_error(ps, "Unexpected token '$(peek_raw(ps))' after model body")
    return nothing
end

function process_statements!(ps::ProcessState)
    process_trivia!(ps)
    while peek(ps) == K"for" || is_name_part(peek(ps))
        peek(ps) == K"for" ? process_for!(ps) : process_assignment!(ps)
        process_trivia!(ps, false)
        if peek(ps) == K";"
            consume!(ps)
        elseif peek(ps) == K"for" || is_name_part(peek(ps))
            push!(ps.output, ";") # adjacent statements on the same line
        end
        process_trivia!(ps)
    end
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
    process_inline_trivia!(ps)
    if peek(ps) == K"~"
        isnothing(inverse) ||
            parse_error(ps, "Link functions are not supported on the left of `~`")
        consume!(ps)
        return process_tilde_rhs!(ps)
    elseif peek(ps) == K"="
        consume!(ps)
    elseif peek(ps) == K"<" && peek(ps, 2) == K"-"
        consume!(ps, "=")
        ps.current_index += 1
    else
        parse_error(ps, "Expecting ~, <- or = after a variable or link function")
    end
    return process_expression!(ps)
end

function process_for!(ps::ProcessState)
    consume!(ps)
    expect!(ps, "(", "  ")
    variable = process_variable!(ps)
    variable isa Symbol || parse_error(ps, "Loop variable must be a scalar")
    expect!(ps, "in")
    process_expression!(ps)
    expect!(ps, ":")
    process_expression!(ps)
    expect!(ps, ")", " ")
    expect!(ps, "{", " ")
    process_statements!(ps)
    return expect!(ps, "}", " end")
end

# Check BUGS operands and statement boundaries. JuliaSyntax groups the operators.
function process_expression!(ps::ProcessState)
    while true
        process_operand!(ps)
        n = 1
        while peek(ps, n) ∈ KSet"Whitespace Comment NewlineWs"
            n += 1
        end
        k = peek(ps, n)
        k ∈ KSet"+ - * / ^" || return nothing
        process_inline_trivia!(ps)
        consume!(ps)
        # In Julia `a[i -1]` is concatenation, not subtraction.
        n > 1 && peek(ps) ∉ KSet"Whitespace NewlineWs" && push!(ps.output, " ")
    end
end

function process_operand!(ps::ProcessState)
    process_inline_trivia!(ps)
    while peek(ps) ∈ KSet"+ -"
        consume!(ps)
        process_inline_trivia!(ps)
    end
    k = peek(ps)
    if k ∈ KSet"Integer Float"
        return consume!(ps)
    elseif k == K"("
        consume!(ps)
        process_expression!(ps)
        return expect!(ps, ")")
    elseif is_name_part(k)
        variable = process_variable!(ps)
        peek(ps) == K"(" && return process_call!(ps, variable)
        return nothing
    end
    parse_error(
        ps, "Expecting a number, variable, function call or parenthesized expression"
    )
end

function process_call!(ps::ProcessState, name)
    name isa Symbol || parse_error(ps, "Expecting a function name")
    peek(ps) == K"(" || parse_error(ps, "Expecting '(' immediately after the function name")
    consume!(ps)
    process_trivia!(ps)
    while peek(ps) != K")"
        process_expression!(ps)
        process_trivia!(ps)
        peek(ps) == K"," || break
        consume!(ps)
        process_trivia!(ps)
    end
    return expect!(ps, ")")
end

function process_tilde_rhs!(ps::ProcessState)
    start = length(ps.output) + 1
    process_call!(ps, process_variable!(ps))
    process_trivia!(ps, false)
    peek_raw(ps) in ("T", "C") || return nothing
    n = 2
    while peek(ps, n) ∈ KSet"Whitespace Comment NewlineWs"
        n += 1
    end
    peek(ps, n) == K"(" || return nothing # T or C can start the next assignment
    wrapper = peek_raw(ps) == "C" ? :censored : :truncated
    consume!(ps, "")
    expect!(ps, "(", "")
    insert!(ps.output, start, " $wrapper(")
    push!(ps.output, ", ")
    for delimiter in (",", ")")
        process_trivia!(ps)
        if peek_raw(ps) == delimiter
            push!(ps.output, "nothing")
        else
            process_expression!(ps)
        end
        expect!(ps, delimiter)
    end
end

function process_variable!(ps::ProcessState)
    process_inline_trivia!(ps)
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
    push!(ps.output, quote_name ? "var\"$name\"" : output)
    return peek(ps) == K"[" ? process_indexing!(ps) : Symbol(key)
end

function process_indexing!(ps::ProcessState)
    expect!(ps, "[")
    while true
        process_inline_trivia!(ps)
        if peek(ps) ∈ KSet", ]"
            push!(ps.output, ":")
        elseif peek(ps) == K":"
            consume!(ps)
        else
            process_expression!(ps)
            # Julia reads `a[1 :2]` as horizontal concatenation.
            separated = peek(ps) != K":"
            process_inline_trivia!(ps)
            if peek(ps) == K":"
                consume!(ps, separated ? ": " : ":")
                process_expression!(ps)
            end
        end
        process_inline_trivia!(ps)
        peek(ps) == K"," || break
        consume!(ps)
    end
    return expect!(ps, "]")
end

to_julia_program(ps::ProcessState) = join(ps.output)
