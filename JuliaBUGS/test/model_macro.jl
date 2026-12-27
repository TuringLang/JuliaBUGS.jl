using JuliaBUGS
using JuliaBUGS: @model, @of
using JuliaSyntax: JuliaSyntax

module TestPkg
using Distributions: Normal
test_dist(x, y) = Normal(x, y)
end

custom_transform_for_test(x) = x^2 + 1
group_score(groups; row, column) = only(row * column) + groups[1][2] - 2 * groups[2][1]

#! format: off
module CensoredFromDistributions
using JuliaBUGS: @model
using Distributions
@model function censored_exp((; t, lambda), c)
    t ~ censored(Exponential(1 / lambda), c, nothing)
    lambda ~ Gamma(1, 1)
end
end

module CensoredFromBUGS
using JuliaBUGS: @model
using JuliaBUGS.BUGSPrimitives: censored, dexp, dgamma
@model function censored_exp((; t, lambda), c)
    t ~ censored(dexp(lambda), c, nothing)
    lambda ~ dgamma(1, 1)
end
end

module CensoredAsValue
using JuliaBUGS: @model
using Distributions: Normal
censored = 3
@model function normal_model((; x))
    x ~ Normal(0, 1)
end
end

module ShadowedEquality
using JuliaBUGS: @model
using Distributions: Normal
==(a, b) = false
@model function partly_observed((; x, y))
    for i in 1:2
        x[i] ~ Normal()
    end
    y ~ Normal(x[2], 1)
end
end
#! format: on

@testset "model macro" begin
    @testset "Basic Model Usage" begin
        @testset "Minimal model body" begin
            #! format: off
            @model function minimal_model((; x))
                x ~ Normal(0, 1)
            end
            #! format: on

            model = minimal_model((;))
            @test model isa JuliaBUGS.BUGSModel
        end

        @testset "External type definition" begin
            SeedsParams = @of(
                r = of(Array, Int, 21),
                b = of(Array, 21),
                alpha0 = of(Real),
                alpha1 = of(Real),
                alpha2 = of(Real),
                alpha12 = of(Real),
                tau = of(Real, 0, nothing)
            )

            #! format: off
            @model function seeds2(
                (; r, b, alpha0, alpha1, alpha2, alpha12, tau)::SeedsParams, 
                x1, x2, N, n
            )
                for i in 1:N
                    r[i] ~ dbin(p[i], n[i])
                    b[i] ~ dnorm(0.0, tau)
                    p[i] = logistic(
                        alpha0 + alpha1 * x1[i] + alpha2 * x2[i] + alpha12 * x1[i] * x2[i] + b[i]
                    )
                end
                alpha0 ~ dnorm(0.0, 1.0E-6)
                alpha1 ~ dnorm(0.0, 1.0E-6)
                alpha2 ~ dnorm(0.0, 1.0E-6)
                alpha12 ~ dnorm(0.0, 1.0E-6)
                tau ~ dgamma(0.001, 0.001)
                sigma = 1 / sqrt(tau)
            end
            #! format: on

            data = JuliaBUGS.BUGSExamples.seeds.data

            # Test with empty NamedTuple (no observations)
            m1 = seeds2((;), data.x1, data.x2, data.N, data.n)
            @test m1 isa JuliaBUGS.BUGSModel

            # Test with observations
            m2 = seeds2((r=data.r,), data.x1, data.x2, data.N, data.n)
            @test m2 isa JuliaBUGS.BUGSModel
        end

        @testset "Regular models without of-type validation" begin
            #! format: off
            @model function regular_model((; x, y))
                x ~ Normal(0, 1)
                y ~ Normal(x, 1)
            end
            #! format: on

            # This should work without any validation
            model = regular_model((x=0.5, y=0.5))
            @test model isa JuliaBUGS.BUGSModel

            # Even with "wrong" types, it should fail at compile time due to type checking
            @test_throws Exception regular_model((x="not a number", y=0.5))
        end
    end

    @testset "Of-Type Validation" begin
        # Define some of types for testing
        SimpleOfType = @of(x = of(Real), y = of(Real, 0, 1))
        ArrayOfType = @of(n = of(Int; constant=true), data = of(Array, n, 2))

        @testset "Valid evaluation_env passes validation" begin
            # Model with all required fields
            #! format: off
            @model function valid_model((; x, y)::SimpleOfType)
                x ~ Normal(0, 1)
                y ~ Beta(1, 1)
            end
            #! format: on

            # Providing initial values that satisfy constraints
            model = valid_model((x=0.0, y=0.5))
            @test model isa JuliaBUGS.BUGSModel
            @test haskey(model.evaluation_env, :x)
            @test haskey(model.evaluation_env, :y)
        end

        @testset "Initial parameter validation" begin
            BoundedType = @of(alpha = of(Real, 0, 1), beta = of(Real, 0, nothing))

            #! format: off
            @model function bounded_model((; alpha, beta)::BoundedType)
                alpha ~ Beta(2, 2)
                beta ~ Exponential(1)
            end
            #! format: on

            # Valid initial values
            model = bounded_model((alpha=0.5, beta=1.0))
            @test model isa JuliaBUGS.BUGSModel

            # Initial value outside bounds should fail
            @test_throws ErrorException bounded_model((alpha=1.5, beta=1.0))  # alpha > 1
            @test_throws ErrorException bounded_model((alpha=0.5, beta=-1.0))  # beta < 0

            # Wrong type should fail
            @test_throws ErrorException bounded_model((alpha="not a number", beta=1.0))
        end

        @testset "Array dimension validation" begin
            # Create concrete type with n=3 first
            ConcreteArrayType = of(ArrayOfType; n=3)

            # Model with correct array dimensions
            @model function array_model((; data)::ConcreteArrayType, n)
                for i in 1:n
                    for j in 1:2
                        data[i, j] ~ Normal(0, 1)
                    end
                end
            end

            # This should work with n=3
            model = array_model((data=zeros(3, 2),), 3)
            @test model isa JuliaBUGS.BUGSModel

            # Wrong dimensions should fail
            @test_throws ErrorException array_model((data=zeros(3, 3),), 3)  # wrong second dimension
            @test_throws BoundsError array_model((data=zeros(2, 2),), 3)  # wrong first dimension - BoundsError during compilation
        end

        @testset "Model with deterministic variables" begin
            # Test that computed values are also validated
            ComputedType = @of(
                theta = of(Real, 0, 1), logit_theta = of(Real), n = of(Int; constant=true)
            )

            @model function computed_model((; theta)::ComputedType, n)
                theta ~ Beta(1, 1)
                logit_theta = log(theta / (1 - theta))
            end

            # This should work - the model computes logit_theta
            model = computed_model((theta=0.5,), 10)
            @test model isa JuliaBUGS.BUGSModel
            @test haskey(model.evaluation_env, :theta)
            @test haskey(model.evaluation_env, :logit_theta)
            @test model.evaluation_env.logit_theta ≈ 0.0
        end
    end

    @testset "Error Handling" begin
        # Try leaving out a stochastic variable (tau is used but not declared)
        @test_throws ErrorException begin
            #! format: off
            @model function bad_seeds(
                (; r, b, alpha0, alpha1, alpha2, alpha12
                   # tau is missing
                ), 
                x1, x2, N, n
            )
                for i in 1:N
                    r[i] ~ dbin(p[i], n[i])
                    b[i] ~ dnorm(0.0, tau)  # tau is used here but not declared
                    p[i] = logistic(
                        alpha0 + alpha1 * x1[i] + alpha2 * x2[i] + alpha12 * x1[i] * x2[i] + b[i]
                    )
                end
                alpha0 ~ dnorm(0.0, 1.0E-6)
                alpha1 ~ dnorm(0.0, 1.0E-6)
                alpha2 ~ dnorm(0.0, 1.0E-6)
                alpha12 ~ dnorm(0.0, 1.0E-6)
                tau ~ dgamma(0.001, 0.001)
                sigma = 1 / sqrt(tau)
            end
            #! format: on
        end

        # Try leaving out a constant variable
        @test_throws ErrorException begin
            #! format: off
            @model function bad_seeds2(
                (; r, b, alpha0, alpha1, alpha2, alpha12, tau), 
                x2, N, n  # x1 is missing
            )
                for i in 1:N
                    r[i] ~ dbin(p[i], n[i])
                    b[i] ~ dnorm(0.0, tau)
                    p[i] = logistic(
                        alpha0 + alpha1 * x1[i] + alpha2 * x2[i] + alpha12 * x1[i] * x2[i] + b[i]  # x1 used here
                    )
                end
                alpha0 ~ dnorm(0.0, 1.0E-6)
                alpha1 ~ dnorm(0.0, 1.0E-6)
                alpha2 ~ dnorm(0.0, 1.0E-6)
                alpha12 ~ dnorm(0.0, 1.0E-6)
                tau ~ dgamma(0.001, 0.001)
                sigma = 1 / sqrt(tau)
            end
            #! format: on
        end
        @testset "Inline type annotations rejection" begin
            @test_throws LoadError eval(
                quote
                    #! format: off
                    JuliaBUGS.@model function invalid_inline((; x::Int, y::Float64))
                        x ~ Normal(0, 1)
                        y ~ Normal(0, 1)
                    end
                    #! format: on
                end,
            )

            @test_throws LoadError eval(
                quote
                    #! format: off
                    JuliaBUGS.@model function invalid_inline_of((; x::of(Real), y))
                        x ~ Normal(0, 1)
                        y ~ Normal(0, 1)
                    end
                    #! format: on
                end,
            )
        end

        @testset "Regular Julia struct rejection" begin
            struct RegularStruct
                x::Float64
                y::Float64
            end

            #! format: off
            @model function with_regular_struct((; x, y)::RegularStruct)
                x ~ Normal(0, 1)
                y ~ Normal(0, 1)
            end
            #! format: on

            # Should throw error when trying to create model with non-of type
            @test_throws ErrorException with_regular_struct((x=1.0, y=2.0))
        end

        @testset "Invalid function signatures" begin
            @test_throws LoadError eval(
                quote
                    JuliaBUGS.@model function bad_signature(params, x, y)
                        # Should fail - first arg must be destructuring
                    end
                end,
            )

            @test_throws ArgumentError eval(
                quote
                    JuliaBUGS.@model function no_params()
                        # Should fail - needs at least params argument
                    end
                end,
            )

            @test_throws LoadError eval(
                quote
                    JuliaBUGS.@model function just_number(42, x)
                        # Should fail - first arg must be destructuring
                    end
                end,
            )
        end
    end

    @testset "Function Arguments" begin
        @testset "Function argument patterns" begin
            # Default values without type annotations work
            @model function with_defaults((; x), n=10, sigma=1.0)
                for i in 1:n
                    x ~ Normal(0, sigma)
                end
            end

            model = with_defaults((;))
            @test model isa JuliaBUGS.BUGSModel

            # Test with overriding defaults
            model2 = with_defaults((;), 5, 2.0)
            @test model2 isa JuliaBUGS.BUGSModel

            # Type annotations work when argument is always provided
            @model function with_types((; x), n, sigma::Float64)
                for i in 1:n
                    x ~ Normal(0, sigma)
                end
            end

            model3 = with_types((;), 10, 1.0)
            @test model3 isa JuliaBUGS.BUGSModel

            # Test unsupported argument syntax
            @test_throws ErrorException eval(
                quote
                    #! format: off
                    JuliaBUGS.@model function bad_args((; x), ::Int)
                        x ~ Normal(0, 1)
                    end
                    #! format: on
                end,
            )
        end
    end

    @testset "@model macro uses caller's module" begin
        using JuliaBUGS.BUGSPrimitives: dnorm, dgamma

        @model function test_model((; theta, y))
            theta ~ dnorm(0, 1)
            transformed = custom_transform_for_test(theta)
            y ~ dgamma(transformed, 1)
        end

        model = test_model(NamedTuple())
        @test model isa JuliaBUGS.BUGSModel
    end

    @testset "Qualified names in @model" begin
        # Test that @model macro accepts qualified names
        @model function model_with_qualified((; x))
            x ~ TestPkg.test_dist(0, 1)
        end

        model = model_with_qualified(NamedTuple())
        @test model isa JuliaBUGS.BUGSModel

        # Test with Base functions
        @model function model_with_base((; x, y))
            x ~ dnorm(0, 1)
            y = Base.exp(x)
        end

        model2 = model_with_base(NamedTuple())
        @test model2 isa JuliaBUGS.BUGSModel
    end

    @testset "Inline vectors and matrices track only the referenced indices" begin
        @model function paired((; y, θ, r), shift)
            y[1:2] ~ MvNormal([θ[1], θ[3] + shift], [1 tanh(r); tanh(r) 2])
            for i in 1:3
                θ[i] ~ Normal()
            end
            r ~ Normal()
        end

        y = [0.3, -0.5]
        model = paired((; y), 0.2)
        parents = [@varname(θ[1]), @varname(θ[3]), @varname(r)]
        @test Set(edge_labels(model.g)) == Set((v, @varname(y[1:2])) for v in parents)
        @test JuliaBUGS.generated_quantities(model) == [@varname(θ[2])]
        generated = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        @test !isnothing(generated.log_density_computation_function)
        for (a, b, r) in ((1.0, -2.0, 0.3), (-0.25, 0.75, -0.5))
            values = Dict(zip(parents, (a, b, r)))
            dist = MvNormal([a, b + 0.2], [1 tanh(r); tanh(r) 2])
            expected = sum(logpdf(Normal(), v) for v in (a, b, r)) + logpdf(dist, y)
            for m in (model, generated)
                params = [values[v] for v in JuliaBUGS.model_parameters(m)]
                @test LogDensityProblems.logdensity(m, params) ≈ expected
            end
        end
    end

    @testset "Literals of data are transformed data and resolve indices" begin
        @model function folded((; θ, x, y), a, b)
            for i in 1:3
                θ[i] ~ Normal()
            end
            x = sum([a, b])
            x ~ Normal(θ[sum([1, 1])], 1)
            M = [a b; 0 1]
            y[1:2] ~ MvNormal(M * [θ[2], 1], [1.0 0; 0 1])
        end

        y = [0.4, 1.3]
        model = folded((; y), 2.0, 0.5)
        @test model.evaluation_env.M == [2.0 0.5; 0.0 1.0]
        @test JuliaBUGS.model_parameters(model) == [@varname(θ[2])]
        @test Set(JuliaBUGS.generated_quantities(model)) ==
            Set([@varname(θ[1]), @varname(θ[3])])
        generated = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        @test !isnothing(generated.log_density_computation_function)
        for m in (model, generated), θ in (-0.6, 0.9)
            expected =
                logpdf(Normal(), θ) +
                logpdf(Normal(θ, 1), 2.5) +
                logpdf(MvNormal([2θ + 0.5, 1], [1.0 0; 0 1]), y)
            @test LogDensityProblems.logdensity(m, [θ]) ≈ expected
        end
    end

    @testset "Slice nodes, nested vectors and keyword arguments in caller functions" begin
        #! format: off
        @model function grouped((; x, y), bias)
            x ~ Normal()
            p[1:2] = [x, 2 * x]
            μ = group_score([[0, p[2]], [bias, p[1]]], row=[x 1]; column=[bias; 2])
            y ~ TestPkg.test_dist(μ, 1)
        end
        #! format: on

        model = grouped((; y=0.7), 0.5)
        @test Set(edge_labels(model.g)) == Set([
            (@varname(x), @varname(p[1:2])),
            (@varname(p[1:2]), @varname(μ)),
            (@varname(x), @varname(μ)),
            (@varname(μ), @varname(y)),
        ])
        original = copy(model.evaluation_env.p)
        generated = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        @test !isnothing(generated.log_density_computation_function)
        for m in (model, generated), x in (-0.5, 0.25)
            μ = 2.5 * x + 1
            density(v) = LogDensityProblems.logdensity(m, [v])
            @test density(x) ≈ logpdf(Normal(), x) + logpdf(Normal(μ, 1), 0.7)
            @test ForwardDiff.derivative(density, x) ≈ -x + 2.5 * (0.7 - μ)
        end
        @test model.evaluation_env.p == original
    end

    @testset "A keyword value can be the only path to the observations" begin
        @model function bounded((; z, y), upper)
            z ~ Bernoulli(0.3)
            for i in 1:2
                y[i] ~ truncated(Normal(i, 1); lower=z, upper=upper)
            end
        end

        y = [1.2, 1.9]
        model = bounded((; y), 3.0)
        @test JuliaBUGS.model_parameters(model) == [@varname(z)]
        @test length(JuliaBUGS.model_parameters(bounded((;), 3.0))) == 3
        generated = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        @test !isnothing(generated.log_density_computation_function)
        joint(z) =
            logpdf(Bernoulli(0.3), z) +
            sum(logpdf(truncated(Normal(i, 1), z, 3.0), y[i]) for i in 1:2)
        for m in (model, generated), z in 0:1
            @test LogDensityProblems.logdensity(m, [float(z)]) ≈ joint(z)
        end
        marginalized = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseAutoMarginalization()
        )
        @test LogDensityProblems.logdensity(marginalized, Float64[]) ≈
            logsumexp([joint(0), joint(1)])
    end

    @testset "Julia expressions stay restricted to @model right-hand sides" begin
        #! format: off
        @test_throws "Missing constants in function arguments: bound" @model function missing_bound((; x))
            x ~ truncated(Normal(); lower=bound)
        end
        #! format: on
        for rhs in (:(f(x; scale)), :(f(x; kwargs...)))
            @test_throws "explicit keyword argument" macroexpand(
                @__MODULE__, :(@model function bad((; x))
                    x ~ $rhs
                end)
            )
        end
        #! format: off
        for rhs in (:(sum([0, 10])), :(sum([1 0; 0 1])), :(sum(x, dims=1)), :(sum(x; dims=1)))
        #! format: on
            @test_throws ErrorException macroexpand(@__MODULE__, :(@bugs begin
                y = $rhs
            end))
            program = "model { y <- $rhs }"
            @test_throws JuliaSyntax.ParseError macroexpand(@__MODULE__, :(@bugs($program)))
        end
    end

    @testset "Advanced Usage" begin
        @testset "unflatten usage" begin
            using JuliaBUGS: unflatten

            TestParams = @of(
                mu = of(Real), sigma = of(Real, 0, nothing), data = of(Array, 10)
            )

            # Test unflatten with missing
            params = unflatten(TestParams, missing)
            @test params isa NamedTuple
            @test ismissing(params.mu)
            @test ismissing(params.sigma)
            @test params.data isa Vector{Missing}
            @test length(params.data) == 10

            # Model using unflatten
            @model function unflatten_model((; mu, sigma, data)::TestParams)
                mu ~ Normal(0, 1)
                sigma ~ Exponential(1)
                for i in 1:10
                    data[i] ~ Normal(mu, sigma)
                end
            end

            model = unflatten_model(params)
            @test model isa JuliaBUGS.BUGSModel
        end
        @testset "Constant parameters in of types" begin
            ConstantTest = @of(
                n = of(Int; constant=true),
                m = of(Int; constant=true),
                data = of(Array, n, m),
                mu = of(Real)
            )

            # Use ConcreteType instead of ConstantTest to avoid symbolic dimension issues
            ConcreteType = of(ConstantTest; n=5, m=3)

            @model function const_model((; data, mu)::ConcreteType, n, m)
                mu ~ Normal(0, 1)
                for i in 1:n
                    for j in 1:m
                        data[i, j] ~ Normal(mu, 1)
                    end
                end
            end

            # Constants should be provided as function arguments
            model = const_model((data=zeros(5, 3), mu=0.0), 5, 3)
            @test model isa JuliaBUGS.BUGSModel
        end
        @testset "Parameter extraction from of type instances" begin
            SimpleType = @of(x = of(Real), y = of(Real, 0, 1))

            # Create an of type instance (not a NamedTuple)
            of_instance = of(SimpleType)

            #! format: off
            @model function of_type_model((; x, y)::SimpleType)
                x ~ Normal(0, 1)
                y ~ Beta(1, 1)
            end
            #! format: on

            # Should handle of type instances
            model = of_type_model(of_instance)
            @test model isa JuliaBUGS.BUGSModel
        end
    end
end

@testset "`censored` in `@model` is the one its module sees, in every evaluation mode" begin
    # `t` is observed on the bound, the one place the two meanings differ: the probability
    # mass there for `Distributions.censored`, the density there for BUGS's.
    for (mod, bugs, logt) in (
        (CensoredFromDistributions, false, logcdf(Exponential(1.0), 2.0)),
        (CensoredFromBUGS, true, logpdf(Exponential(1.0), 2.0)),
    )
        model = Base.invokelatest(mod.censored_exp, (; t=2.0), 2.0)
        @test model.g[@varname(t)].is_censored == bugs
        generated = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        expected = logt + logpdf(Gamma(1, 1), 1.0)
        @test Base.invokelatest(LogDensityProblems.logdensity, model, [0.0]) ≈ expected
        @test Base.invokelatest(LogDensityProblems.logdensity, generated, [0.0]) ≈ expected
    end
end

@testset "a module's `censored` that is not a function leaves generated mode working" begin
    model = Base.invokelatest(CensoredAsValue.normal_model, (;))
    generated = JuliaBUGS.set_evaluation_mode(
        model, JuliaBUGS.UseGeneratedLogDensityFunction()
    )
    @test Base.invokelatest(LogDensityProblems.logdensity, generated, [0.5]) ≈
        logpdf(Normal(0, 1), 0.5)
end

@testset "generated loop guards ignore a module's own `==`" begin
    # Generated mode tells the observed `x[1]` from the parameter `x[2]` by loop index.
    model = Base.invokelatest(ShadowedEquality.partly_observed, (; x=[0.3, missing], y=1.0))
    generated = JuliaBUGS.set_evaluation_mode(
        model, JuliaBUGS.UseGeneratedLogDensityFunction()
    )
    @test !isnothing(generated.log_density_computation_function)
    expected = logpdf(Normal(), 0.3) + logpdf(Normal(), -0.4) + logpdf(Normal(-0.4, 1), 1.0)
    for m in (model, generated)
        @test Base.invokelatest(LogDensityProblems.logdensity, m, [-0.4]) ≈ expected
    end
end
