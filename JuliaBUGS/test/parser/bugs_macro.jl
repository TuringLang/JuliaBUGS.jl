using JuliaBUGS: @bugs_primitive, compile
using JuliaBUGS.BUGSPrimitives: dgamma

@testset "bugs macro with Julia AST" begin
    @testset "Single index with empty brackets" begin
        @test (@bugs begin
            a ~ f(x[])
        end).model_def == MacroTools.@q begin
            a ~ f(x[:])
        end
    end

    @testset "Implicit indexing on LHS" begin
        @test_throws ErrorException JuliaBUGS.Parser.bugs_top(
            :(
                begin
                    x[] ~ dmnorm(a[1:2], Σ[1:2, 1:2])
                end
            ), LineNumberNode(1)
        )
    end

    @testset "Indexing with expression" begin
        @bugs begin
            x[a[1] + 1, b] ~ dnorm(c[f(b[2])], 1)
        end
    end

    @testset "Indexing with ranges" begin
        @bugs begin
            x[a[1]:b[2], c[3]:d[4]] = f(a[1]:b[2], c[3]:d[4])
        end

        @bugs begin
            x[(f(a[1] + 1) + 1):b[2]] ~ dnorm(0, 1)
        end
    end

    @testset "Expressions on the RHS" begin
        @bugs begin
            a ~ dnorm(x[1] + 1, 1)
        end

        @bugs begin
            a ~ dnorm(f(x[a[1]], 1), 1)
        end

        @bugs begin
            a = f(g(x[a[1] + 1] + h(y, 2, x[1])))
        end
    end

    @testset "For loop" begin
        @bugs begin
            for i in 1:N
                Y[i] ~ dnorm(μ[i], τ)
                μ[i] = α + β * (x[i] - x̄)
            end
        end

        # expression as loop bound
        @bugs for i in 1:(N + 1)
            x[i] ~ dnorm(0, 1)
        end

        # tensor as loop bound
        @bugs for i in 1:a[1]
            x[i] ~ dnorm(0, 1)
        end
    end

    @testset "Multiple statements on the same line" begin
        ex = @bugs (x[1] = 1; y[1] ~ dnorm(0, 1))
        @test ex.model_def == MacroTools.@q begin
            x[1] = 1
            y[1] ~ dnorm(0, 1)
        end
    end

    @testset "Line markers are optional in generated blocks" begin
        block = MacroTools.@q begin
            a = 1
            for i in 1:N
                b[i] = a + i
                y[i] ~ dnorm(b[i], 1)
            end
        end
        @test JuliaBUGS.Parser.bugs_top(deepcopy(block)) == block
        @test JuliaBUGS.Parser.bugs_top(Expr(:block)) == Expr(:block)
        invalid = Expr(:block, LineNumberNode(1), LineNumberNode(2), :(x = 1), :(x + 2))
        @test_throws "Invalid statement at $(LineNumberNode(2))" JuliaBUGS.Parser.bugs_top(
            invalid
        )
    end

    @testset "Disallowed syntax" begin
        # link function
        @test_throws ErrorException JuliaBUGS.Parser.bugs_top(
            :(
                begin
                    log(x) = a + 1
                end
            ), LineNumberNode(1)
        )

        # link function in stochastic assignment
        @test_throws ErrorException JuliaBUGS.Parser.bugs_top(
            :(
                begin
                    log(x) ~ dnorm(0, 1)
                end
            ), LineNumberNode(1)
        )

        # nested indexing
        @test_throws ErrorException JuliaBUGS.Parser.bugs_top(
            :(x[1] = y[1][1]), LineNumberNode(1)
        )
    end
end

@testset "warn deviance, cumulative, and density" begin
    model_1 = MacroTools.@q begin
        a ~ dnorm(0, 1)
        b = density(a, 1)
    end

    @test_logs (
        :warn,
        """`cumulative` and `density` functions are not supported in JuliaBUGS (aligned with MultiBUGS). These functions will be treated as user-defined functions. 
 Users can use `cdf` and `pdf` function from `Distributions.jl` to achieve the same functionality.""",
    ) begin
        JuliaBUGS.Parser.warn_cumulative_density_deviance(model_1)
    end

    model_2 = MacroTools.@q begin
        a ~ dnorm(0, 1)
        b = cumulative(a, 1)
    end

    @test_logs (
        :warn,
        """`cumulative` and `density` functions are not supported in JuliaBUGS (aligned with MultiBUGS). These functions will be treated as user-defined functions. 
 Users can use `cdf` and `pdf` function from `Distributions.jl` to achieve the same functionality.""",
    ) begin
        JuliaBUGS.Parser.warn_cumulative_density_deviance(model_2)
    end

    model_3 = MacroTools.@q begin
        a ~ dnorm(0, 1)
        b = deviance(a, 1)
    end

    @test_logs (
        :warn,
        """`deviance` function is not supported in JuliaBUGS. It will be treated as a user-defined function.""",
    ) begin
        JuliaBUGS.Parser.warn_cumulative_density_deviance(model_3)
    end
end

@testset "@bugs_primitive Tests" begin
    @testset "@bugs_primitive registration" begin
        special_func(x) = x * 3
        @bugs_primitive special_func

        bugs_expr = @bugs begin
            x ~ dnorm(0, 1)
            y = special_func(x)
        end
        model = compile(bugs_expr, NamedTuple())
        @test model isa JuliaBUGS.BUGSModel

        @test isdefined(JuliaBUGS, :special_func)
        @test JuliaBUGS.special_func(5) == 15
    end

    @testset "@bugs_primitive with multiple functions" begin
        func1(x) = x + 10
        func2(x, y) = x * y
        func3(x) = sqrt(abs(x))

        @bugs_primitive func1 func2 func3

        bugs_expr = @bugs begin
            a ~ dnorm(0, 1)
            b = func1(a)
            c = func2(a, b)
            d = func3(c)
        end
        model = compile(bugs_expr, NamedTuple())
        @test model isa JuliaBUGS.BUGSModel
    end
end

@testset "Import Behavior Tests" begin
    @testset "@bugs macro uses restricted module" begin
        bugs_expr = @bugs begin
            x ~ dnorm(0, 1)
            y = exp(x)
            z ~ dgamma(1, 1)
        end
        model = compile(bugs_expr, NamedTuple())
        @test model isa JuliaBUGS.BUGSModel

        my_func(x) = x + 100
        bugs_expr = @bugs begin
            x ~ dnorm(0, 1)
            y = my_func(x)
        end
        @test_throws ErrorException compile(bugs_expr, NamedTuple())

        @bugs_primitive my_func
        model2 = compile(bugs_expr, NamedTuple())
        @test model2 isa JuliaBUGS.BUGSModel

        bugs_expr = @bugs begin
            a ~ dnorm(0, 1)
            b = log(abs(a))
            c = pow(a, 2)
            d = sin(a) + cos(a)
            e = logit(0.5)
            f = phi(a)
        end
        model = compile(bugs_expr, NamedTuple())
        @test model isa JuliaBUGS.BUGSModel
    end

    @testset "Unregistered functions in @bugs" begin
        # Test that unregistered functions throw errors during validation
        unregistered_func(x) = x * 5

        bugs_expr = @bugs begin
            x ~ dnorm(0, 1)
            y = unregistered_func(x)
        end
        @test_throws ErrorException compile(bugs_expr, NamedTuple())

        # Test that error message contains expected guidance
        try
            compile(bugs_expr, NamedTuple())
        catch e
            @test occursin("not allowed in @bugs", e.msg)
            @test occursin("@bugs_primitive", e.msg)
        end

        # Test that Base functions like Base.exp work since exp is in allowlist
        bugs_expr2 = @bugs begin
            x ~ dnorm(0, 1)
            y = exp(x)  # This should work because exp is in the allowlist
        end
        model = compile(bugs_expr2, NamedTuple())
        @test model isa JuliaBUGS.BUGSModel
    end

    @testset "BUGS `T(,)` and `C(,)` compile without manual registration" begin
        # The string parser rewrites `T(l, u)` / `C(l, u)` to `truncated` / `censored`;
        # both must be in the default allowlist, or no program using them compiles.
        @test :truncated in JuliaBUGS.BUGS_ALLOWED_FUNCTIONS
        @test :censored in JuliaBUGS.BUGS_ALLOWED_FUNCTIONS

        truncated_def = @bugs("model { x ~ dnorm(0, 1)T(0, ) }")
        model = compile(truncated_def, NamedTuple())
        @test model isa JuliaBUGS.BUGSModel
        @test model.evaluation_env.x > 0

        censored_def = @bugs("model { y ~ dnorm(0, 1)C(, c) }")
        model = compile(censored_def, (c=0.5,))
        @test model isa JuliaBUGS.BUGSModel
        @test model.evaluation_env.y <= 0.5
    end

    # BUGS reads `t ~ dexp(lambda)C(c, )` with `t` missing as "t exceeds c". The missing
    # value is a parameter carrying the untruncated density above `c`, so integrating it
    # out leaves the survival probability exp(-lambda c).
    @testset "a missing value censored by C() carries the censored likelihood" begin
        def = @bugs("model { t ~ dexp(lambda)C(c, ) }")
        model = compile(def, (; lambda=0.7, c=2.0, t=missing))
        @test JuliaBUGS.parameters(model) == [@varname(t)]

        model = JuliaBUGS.settrans(model, false)
        density(t) = exp(Base.invokelatest(LogDensityProblems.logdensity, model, [t]))
        @test Base.invokelatest(LogDensityProblems.logdensity, model, [1.0]) == -Inf
        grid = range(2.0, 60.0; length=100_001)
        integral =
            (sum(density, grid) - (density(first(grid)) + density(last(grid))) / 2) *
            step(grid)
        @test integral ≈ exp(-0.7 * 2.0) rtol = 1e-6

        # Nothing observed depends on `t`, yet it must stay in the target.
        def = @bugs(
            "model { t ~ dexp(lambda)C(c, )\n lambda ~ dgamma(1, 1)\n y ~ dnorm(lambda, 1) }"
        )
        model = compile(def, (; c=2.0, t=missing, y=1.0))
        @test isempty(model.graph_evaluation_data.generated_quantities)
        @test LogDensityProblems.dimension(model) == 2
    end

    @testset "`censored` in a model means BUGS `C()`, outside it `Distributions.censored`" begin
        @test censored === Distributions.censored

        data = (; lambda=0.7, c=2.0, t=missing)
        from_string = compile(@bugs("model { t ~ dexp(lambda)C(c, ) }"), data)
        from_julia = compile((@bugs begin
            t ~ censored(dexp(lambda), c, nothing)
        end), data)
        ld(model, t) = Base.invokelatest(
            LogDensityProblems.logdensity, JuliaBUGS.settrans(model, false), [t]
        )
        @test ld(from_julia, 3.0) ==
            ld(from_string, 3.0) ==
            logpdf(Exponential(1 / 0.7), 3.0)
        @test ld(from_julia, 2.0) == logpdf(Exponential(1 / 0.7), 2.0)
    end

    @testset "Qualified names in @bugs" begin
        # Test that qualified names are rejected in @bugs
        bugs_expr = @bugs begin
            x ~ dnorm(0, 1)
            y = Base.exp(x)
        end
        @test_throws ErrorException compile(bugs_expr, NamedTuple())

        try
            compile(bugs_expr, NamedTuple())
        catch e
            @test occursin("Qualified function names are not supported in @bugs", e.msg)
            @test occursin("Base.exp", e.msg)
        end
    end
end

@testset "BUGSModelDef: @bugs returns a callable model definition (issue #383)" begin
    model_def = @bugs begin
        x ~ dnorm(0, 1)
        y ~ dnorm(x, 1)
    end

    # `@bugs` / `@bugs"..."` return a callable wrapper, not a bare `Expr`
    @test model_def isa JuliaBUGS.BUGSModelDef
    @test model_def.model_def isa Expr

    # calling it compiles: `model_def(data)` is equivalent to `compile(model_def, data)`
    @test model_def((; y=1.0)) isa JuliaBUGS.BUGSModel
    @test compile(model_def, (; y=1.0)) isa JuliaBUGS.BUGSModel  # back-compat
    @test model_def() isa JuliaBUGS.BUGSModel                     # no data: all latent

    # string form behaves identically
    model_str = @bugs("""
        model {
            x ~ dnorm(0, 1)
        }
    """)
    @test model_str isa JuliaBUGS.BUGSModelDef
    @test model_str((;)) isa JuliaBUGS.BUGSModel
end

@testset "BUGSModelDef prints as the @bugs block that defines it" begin
    model_def = @bugs begin
        for var"i.y" in 1:N
            y[var"i.y"] ~ dnorm(mu, var"tau.y")
        end
        mu ~ dnorm(0, 1.0e-6)
    end
    @test repr(MIME"text/plain"(), model_def) == """
        @bugs begin
            for var"i.y" in 1:N
                y[var"i.y"] ~ dnorm(mu, var"tau.y")
            end
            mu ~ dnorm(0, 1.0e-6)
        end"""

    examples = merge(JuliaBUGS.BUGSExamples.VOLUME_1, JuliaBUGS.BUGSExamples.VOLUME_2)
    @testset "$name" for (name, example) in pairs(examples)
        printed = repr(MIME"text/plain"(), JuliaBUGS.BUGSModelDef(example.model_def))
        @test Core.eval(@__MODULE__, Meta.parse(printed)).model_def == example.model_def
    end
end
