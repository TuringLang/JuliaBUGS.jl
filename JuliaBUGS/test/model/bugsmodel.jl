using JuliaBUGS.Model:
    BUGSModel,
    condition,
    decondition,
    parameters,
    variables,
    model_parameters,
    generated_quantities,
    variable_type,
    getparams,
    settrans,
    set_evaluation_mode,
    UseGeneratedLogDensityFunction,
    UseGraph,
    VariableType,
    Observation,
    ModelParameter,
    TransformedParameter,
    GeneratedQuantity

@testset "Compile Vol.1 BUGS Examples" begin
    for model_name in keys(JuliaBUGS.BUGSExamples.VOLUME_1)
        (; model_def, data, inits) = JuliaBUGS.BUGSExamples.VOLUME_1[model_name]
        model = compile(model_def, data, inits)
    end
end

@testset "dot call" begin
    model_def = @bugs begin
        x[1:2] ~ product_distribution(fill(Normal(0, 1), 2))
    end
    model = compile(model_def, (;))
    @test model.evaluation_env.x isa Vector{Float64}
end

@testset "Model compilation metadata can be deep-copied" begin
    model_def = @bugs begin
        x ~ dnorm(0, 1)
    end
    model = compile(model_def, (;))
    copied = deepcopy(model)

    @test copied.compile_options === model.compile_options
end

@model function world_age_model((; x))
    x ~ Normal(0, 1)
end

const world_age_bugs_model = @bugs begin
    x ~ dnorm(0, 1)
end

const world_age_string_model = @bugs("model { x ~ dnorm(0, 1) }")

function evaluate_function_scoped_models()
    raw_model_def = MacroTools.rmlines(:(
        begin
            x ~ Normal(0, 1)
        end
    ))
    models = (
        world_age_model((;)),
        world_age_bugs_model((;), (; x=0.0)),
        world_age_string_model((;), (; x=0.0)),
        compile(
            raw_model_def, (;), (; x=0.0); skip_validation=true, eval_module=@__MODULE__
        ),
    )
    return map(models) do model
        parameters = [0.0]
        graph_logdensity = LogDensityProblems.logdensity(model, parameters)
        generated_model = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
        generated_logdensity = LogDensityProblems.logdensity(generated_model, parameters)
        return graph_logdensity, generated_logdensity
    end
end

@testset "Function-scoped models are world-age safe" begin
    expected = logpdf(Normal(), 0.0)
    for (graph_logdensity, generated_logdensity) in evaluate_function_scoped_models()
        @test graph_logdensity ≈ expected
        @test generated_logdensity ≈ expected
    end
end

@testset "Model Interface Functions" begin
    @testset "parameters and variables" begin
        model_def = @bugs begin
            mu ~ Normal(0, 10)
            sigma ~ Gamma(1, 1)
            for i in 1:3
                x[i] ~ Normal(mu, sigma)
            end
            mean_x = mean(x[:])
            y ~ Normal(mean_x, 1)
        end

        model = compile(model_def, (; y=2.5))

        # Test parameters function
        params = parameters(model)
        @test length(params) == 5  # mu, sigma, x[1], x[2], x[3]
        @test @varname(mu) in params
        @test @varname(sigma) in params
        @test @varname(x[1]) in params
        @test @varname(x[2]) in params
        @test @varname(x[3]) in params
        @test @varname(y) ∉ params  # observed
        @test @varname(mean_x) ∉ params  # deterministic

        # Test variables function
        vars = variables(model)
        @test length(vars) == 7  # mu, sigma, x[1], x[2], x[3], mean_x, y
        @test @varname(mu) in vars
        @test @varname(sigma) in vars
        @test @varname(mean_x) in vars
        @test @varname(y) in vars

        # Test with conditioned model
        model_cond = condition(model, (; mu=0.5))
        params_cond = parameters(model_cond)
        @test length(params_cond) == 4  # sigma, x[1], x[2], x[3]
        @test @varname(mu) ∉ params_cond
        @test @varname(sigma) in params_cond

        # Test warning when conditioning on already observed variable
        model_cond_warn = @test_logs(
            (
                :warn,
                "y is already observed, conditioning on it may not have the expected effect",
            ),
            condition(model, (; y=3.0))
        )
        @test parameters(model_cond_warn) == parameters(model)  # No change in parameters

        # Test warning when conditioning with subsumption
        model_subsume = @test_logs(
            (
                :warn,
                "Variable x does not exist in the model. Conditioning on subsumed variables instead: x[1], x[2], x[3]",
            ),
            condition(model, Dict(@varname(x) => [1.0, 2.0, 3.0]))
        )
        @test length(parameters(model_subsume)) == 2  # Only mu and sigma remain
    end

    @testset "VariableType classification" begin
        # Model with all four variable types
        model_def = @bugs begin
            mu ~ Normal(0, 10)
            sigma ~ Gamma(1, 1)
            for i in 1:3
                x[i] ~ Normal(mu, sigma)
            end
            mean_x = mean(x[:])
            y ~ Normal(mean_x, 1)
        end

        model = compile(model_def, (; y=2.5))

        # Test variable_type accessor
        @test variable_type(model, @varname(mu)) == ModelParameter
        @test variable_type(model, @varname(sigma)) == ModelParameter
        @test variable_type(model, @varname(x[1])) == ModelParameter
        @test variable_type(model, @varname(mean_x)) == TransformedParameter
        @test variable_type(model, @varname(y)) == Observation

        # variable_type should error on nonexistent variables
        @test_throws ArgumentError variable_type(model, @varname(nonexistent))

        # Model with a stochastic generated quantity
        model_def_gq = @bugs begin
            mu ~ Normal(0, 1)
            y ~ Normal(mu, 1)
            z ~ Normal(mu, 1)  # no observation depends on z
        end

        model_gq = compile(model_def_gq, (; y=1.0))

        @test variable_type(model_gq, @varname(mu)) == ModelParameter
        @test variable_type(model_gq, @varname(y)) == Observation
        @test variable_type(model_gq, @varname(z)) == GeneratedQuantity

        @test @varname(mu) in model_parameters(model_gq)
        @test @varname(z) ∉ model_parameters(model_gq)
        @test @varname(z) in generated_quantities(model_gq)

        # Missing-data interpolation that influences observed likelihood
        # should remain a model parameter.
        model_def_missing = @bugs begin
            x ~ Normal(0, 1)
            y ~ Normal(x, 1)
            z ~ Normal(y, 1)
        end
        model_missing = compile(model_def_missing, (; y=missing, z=1.0))

        @test variable_type(model_missing, @varname(y)) == ModelParameter
        @test @varname(y) in model_parameters(model_missing)
        @test @varname(y) ∉ generated_quantities(model_missing)

        # Unobserved stochastic node with no observed descendants
        model_def_post = @bugs begin
            θ ~ Normal(0, 1)
            y ~ Normal(θ, 1)
            z ~ Normal(θ, 1)
        end
        model_post = compile(model_def_post, (; y=1.0))

        @test variable_type(model_post, @varname(z)) == GeneratedQuantity
        @test @varname(z) ∉ model_parameters(model_post)
        @test @varname(z) in generated_quantities(model_post)

        # Deterministic node with no observed descendants
        model_def_det_gq = @bugs begin
            mu ~ Normal(0, 1)
            y ~ Normal(mu, 1)
            pred = mu + 1.0
        end
        model_det_gq = compile(model_def_det_gq, (; y=1.0))

        @test variable_type(model_det_gq, @varname(pred)) == GeneratedQuantity
        @test @varname(pred) in generated_quantities(model_det_gq)
    end

    @testset "Classification invariants" begin
        model_def = @bugs begin
            mu ~ Normal(0, 10)
            sigma ~ Gamma(1, 1)
            for i in 1:3
                x[i] ~ Normal(mu, sigma)
            end
            mean_x = mean(x[:])
            y ~ Normal(mean_x, 1)
            z ~ Normal(mu, 1)
            pred = mu + sigma
        end

        model = compile(model_def, (; y=2.5))
        mp = model_parameters(model)
        gq = generated_quantities(model)

        # model_parameters and generated_quantities are disjoint
        @test isempty(intersect(Set(mp), Set(gq)))

        # Every unobserved stochastic node is in exactly one partition
        for vn in parameters(model)
            @test (vn in mp) ⊻ (vn in gq)
        end

        # Deterministic nodes with no observed descendants are in generated_quantities
        @test @varname(pred) in gq

        # TransformedParameters are in neither
        @test @varname(mean_x) ∉ mp
        @test @varname(mean_x) ∉ gq
    end

    @testset "MCMC partition excludes generated quantities" begin
        # mu drives the likelihood (model parameter); z is a stochastic generated
        # quantity (no observed descendant); pred is a deterministic generated quantity.
        model_def = @bugs begin
            mu ~ Normal(0, 1)
            y ~ Normal(mu, 1)
            z ~ Normal(mu, 1)
            pred = mu + 1.0
        end
        model = compile(model_def, (; y=0.5))

        # Only the model parameter enters the MCMC parameter vector.
        @test model_parameters(model) == [@varname(mu)]
        @test @varname(z) in generated_quantities(model)
        @test @varname(pred) in generated_quantities(model)
        @test LogDensityProblems.dimension(model) == 1
        @test length(getparams(model)) == 1

        # `parameters` (all unobserved stochastic) still includes the stochastic GQ, so
        # it now legitimately differs in length from the MCMC dimension.
        @test @varname(z) in parameters(model)
        @test length(parameters(model)) != LogDensityProblems.dimension(model)

        # The dimension fast path agrees with the precomputed length field.
        @test LogDensityProblems.dimension(model) == model.transformed_param_length

        x = getparams(model)
        env, logp = AbstractPPL.evaluate!!(model, x)
        model_env = JuliaBUGS.Accessors.@set model.evaluation_env = env

        # GQ-exclusion invariant: the MCMC target equals the full joint minus the
        # generated-quantity prior terms.
        _, ld_excl = JuliaBUGS.Model.evaluate_with_env!!(
            model_env; transformed=model.transformed, include_generated_quantities=false
        )
        _, ld_incl = JuliaBUGS.Model.evaluate_with_env!!(
            model_env; transformed=model.transformed, include_generated_quantities=true
        )
        z_logp = logpdf(
            Normal(AbstractPPL.getvalue(env, @varname(mu)), 1),
            AbstractPPL.getvalue(env, @varname(z)),
        )
        @test ld_incl.logprior - ld_excl.logprior ≈ z_logp
        @test logp ≈ ld_excl.logprior + ld_excl.loglikelihood

        # Regression for the env/rng acceptance inconsistency: the ancestral proposal
        # and the env recompute use the same GQ policy, so they agree on the same env.
        rng = StableRNG(123)
        env_rng, ld_rng = JuliaBUGS.Model.evaluate_with_rng!!(
            rng, model; transformed=model.transformed
        )
        model_rng = JuliaBUGS.Accessors.@set model.evaluation_env = env_rng
        _, ld_rng_env = JuliaBUGS.Model.evaluate_with_env!!(
            model_rng; transformed=model.transformed, include_generated_quantities=false
        )
        @test ld_rng.tempered_logjoint ≈ ld_rng_env.tempered_logjoint
    end

    @testset "initialize!" begin
        model_def = @bugs begin
            a ~ Normal(0, 1)
            b ~ Normal(a, 1)
            c = a + b
            d ~ Normal(c, 1)
        end

        model = compile(model_def, (; d=3.0))

        @testset "NamedTuple initialization" begin
            # Initialize with specific values
            model_init = initialize!(model, (; a=1.0, b=2.0))
            @test model_init.evaluation_env.a ≈ 1.0
            @test model_init.evaluation_env.b ≈ 2.0
            @test model_init.evaluation_env.c ≈ 3.0  # computed from a + b

            # Partial initialization (missing values are sampled)
            model_partial = initialize!(model, (; a=0.5))
            @test model_partial.evaluation_env.a ≈ 0.5
            @test isa(model_partial.evaluation_env.b, Float64)  # sampled

            # Empty initialization (all sampled)
            model_empty = initialize!(model, (;))
            @test isa(model_empty.evaluation_env.a, Float64)
            @test isa(model_empty.evaluation_env.b, Float64)
        end

        @testset "Vector initialization" begin
            # Initialize with parameter vector
            params = [1.5, 2.5]  # [a, b]
            model_vec = initialize!(model, params)
            @test model_vec.evaluation_env.a ≈ 1.5
            @test model_vec.evaluation_env.b ≈ 2.5

            # Test with transformed parameters
            model_trans = settrans(model, true)
            # For Normal(0,1), transform is identity
            model_vec_trans = initialize!(model_trans, params)
            @test model_vec_trans.evaluation_env.a ≈ 1.5
            @test model_vec_trans.evaluation_env.b ≈ 2.5
        end

        @testset "Array parameters" begin
            model_def = @bugs begin
                for i in 1:3
                    theta[i] ~ Normal(0, 1)
                end
                y ~ Normal(sum(theta[:]), 1)
            end

            model = compile(model_def, (; y=1.0))

            # Initialize with array
            model_init = initialize!(model, (; theta=[1.0, 2.0, 3.0]))
            @test model_init.evaluation_env.theta == [1.0, 2.0, 3.0]

            # Initialize with vector (parameter order may vary)
            params = [0.5, 1.5, 2.5]
            model_vec = initialize!(model, params)
            @test Set(model_vec.evaluation_env.theta) == Set([0.5, 1.5, 2.5])
        end

        @testset "integer initial values of a continuous node" begin
            model_def = @bugs begin
                beta[1] = 0
                for k in 2:3
                    beta[k] ~ dnorm(0, 1)
                end
                y ~ dnorm(beta[2] + beta[3], 1)
            end
            inits = (; beta=[missing, 0, 0])
            for model in (
                compile(model_def, (; y=1.0), inits),
                initialize!(compile(model_def, (; y=1.0)), inits),
            )
                @test model.evaluation_env.beta == [0.0, 0.0, 0.0]
                @test eltype(model.evaluation_env.beta) == Float64
                generated = JuliaBUGS.set_evaluation_mode(
                    model, JuliaBUGS.UseGeneratedLogDensityFunction()
                )
                x = Base.invokelatest(getparams, generated) .+ 0.25
                @test isfinite(
                    Base.invokelatest(LogDensityProblems.logdensity, generated, x)
                )
            end
        end

        @testset "values drawn from dbern" begin
            model_def = @bugs begin
                z ~ dbern(0.3)
                for i in 1:3
                    w[i] ~ dbern(0.5)
                end
                x ~ dnorm(z + sum(w[]), 1)
            end
            model = compile(model_def, (; x=0.5))

            draw = rand(StableRNG(1), model)
            model_init = initialize!(model, draw)
            @test model_init.evaluation_env.z == draw.z
            @test model_init.evaluation_env.w == draw.w

            for z in (false, true), w in ([true, false, true], [false, true, false])
                model_init = initialize!(model, (; z=z, w=w))
                @test model_init.evaluation_env.z == z
                @test model_init.evaluation_env.w == w
            end
        end

        @testset "initial values with missing entries" begin
            model_def = @bugs begin
                for i in 1:2
                    p[i, 1:2] ~ ddirich(alpha[1:2])
                    y[i, 1:2] ~ dmulti(p[i, 1:2], 3)
                end
            end
            data = (; alpha=[1.0, 1.0], y=[1 2; 2 1])
            inits = (; p=[missing missing; 0.3 0.7])
            for model in (
                compile(model_def, data, inits),
                initialize!(compile(model_def, data), inits),
            )
                p = model.evaluation_env.p
                @test eltype(p) == Float64
                @test p[2, :] == [0.3, 0.7]
                @test sum(p[1, :]) ≈ 1
            end
        end
    end

    @testset "getparams" begin
        model_def = @bugs begin
            mu ~ Normal(0, 10)
            tau ~ Gamma(1, 1)
            for i in 1:3
                x[i] ~ Normal(mu, tau)
            end
        end

        model = compile(model_def, (;))
        model = initialize!(model, (; mu=1.0, tau=2.0, x=[1.5, 2.5, 3.5]))

        @testset "Vector extraction" begin
            # Check parameter order first
            param_names = parameters(model)

            # Default is transformed mode
            params = Base.invokelatest(getparams, model)
            @test length(params) == 5

            # Get params as dict to check order-independent
            params_dict = Base.invokelatest(getparams, Dict, model)
            @test params_dict[@varname(mu)] ≈ 1.0
            @test params_dict[@varname(tau)] ≈ log(2.0)
            @test params_dict[@varname(x[1])] ≈ 1.5

            # Untransformed parameters
            model_untrans = settrans(model, false)
            params_untrans = Base.invokelatest(getparams, model_untrans)
            params_dict_untrans = Base.invokelatest(getparams, Dict, model_untrans)
            @test length(params_untrans) == 5
            @test params_dict_untrans[@varname(mu)] ≈ 1.0
            @test params_dict_untrans[@varname(tau)] ≈ 2.0
            @test params_dict_untrans[@varname(x[1])] ≈ 1.5
        end

        @testset "Dictionary extraction" begin
            # Default is transformed
            params_dict = Base.invokelatest(getparams, Dict, model)
            @test params_dict[@varname(mu)] ≈ 1.0
            @test params_dict[@varname(tau)] ≈ log(2.0)  # transformed
            @test params_dict[@varname(x[1])] ≈ 1.5

            # Untransformed
            model_untrans = settrans(model, false)
            params_dict_untrans = Base.invokelatest(getparams, Dict, model_untrans)
            @test params_dict_untrans[@varname(mu)] ≈ 1.0
            @test params_dict_untrans[@varname(tau)] ≈ 2.0  # untransformed

            # Different dict type
            using OrderedCollections
            params_ordered = Base.invokelatest(getparams, OrderedDict, model)
            @test params_ordered isa OrderedDict
            @test params_ordered[@varname(mu)] ≈ 1.0
        end

        @testset "With conditioned model" begin
            model_cond = condition(model, (; mu=0.5))

            # Only unconditioned parameters (default transformed)
            params = Base.invokelatest(getparams, model_cond)
            @test length(params) == 4  # tau, x[1:3]
            @test params[1] ≈ log(2.0)  # tau transformed
            @test params[2:4] == [1.5, 2.5, 3.5]

            params_dict = Base.invokelatest(getparams, Dict, model_cond)
            @test !haskey(params_dict, @varname(mu))
            @test params_dict[@varname(tau)] ≈ log(2.0)  # transformed
        end
    end

    @testset "settrans" begin
        model_def = @bugs begin
            a ~ Normal(0, 1)
            b ~ Gamma(1, 1)
            c ~ Beta(1, 1)
        end

        model = compile(model_def, (;))

        # Default is transformed
        @test model.transformed == true

        # Switch to untransformed
        model_untrans = settrans(model, false)
        @test model_untrans.transformed == false
        @test model.transformed == true  # original unchanged

        # Switch back using default
        model_trans = settrans(model_untrans)
        @test model_trans.transformed == true

        # Test parameter length consistency
        @test model.untransformed_param_length == 3
        @test model.transformed_param_length == 3  # all scalars

        @testset "Interaction with evaluation mode" begin
            # Can't use untransformed with generated function
            model_gen = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
            @test_throws ErrorException settrans(model_gen, false)

            # But can with graph mode
            model_graph = set_evaluation_mode(model, UseGraph())
            model_untrans = settrans(model_graph, false)
            @test model_untrans.transformed == false
        end
    end

    @testset "set_evaluation_mode" begin
        model_def = @bugs begin
            x ~ Normal(0, 1)
            y ~ Normal(x, 1)
            z ~ Normal(y, 1)
        end

        model = compile(model_def, (; z=2.5))

        # Default is UseGraph
        @test model.evaluation_mode isa UseGraph

        @testset "Switching modes" begin
            # Switch to generated function
            model_gen = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
            @test model_gen.evaluation_mode isa UseGeneratedLogDensityFunction
            @test model.evaluation_mode isa UseGraph  # original unchanged

            # Switch back to graph
            model_graph = set_evaluation_mode(model_gen, UseGraph())
            @test model_graph.evaluation_mode isa UseGraph
        end

        @testset "Generated function availability" begin
            # With lazy generation, all compiled models start without a generated function
            model = compile(model_def, (; z=2.5))
            @test isnothing(model.log_density_computation_function)
            @test model.evaluation_mode isa UseGraph

            # When setting to UseGeneratedLogDensityFunction, the function is generated on-demand
            model_gen_mode = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
            @test !isnothing(model_gen_mode.log_density_computation_function)
            @test model_gen_mode.evaluation_mode isa UseGeneratedLogDensityFunction
        end

        @testset "Interaction with transformed" begin
            # Can't use generated function with untransformed
            model_untrans = settrans(model, false)
            @test_throws ErrorException set_evaluation_mode(
                model_untrans, UseGeneratedLogDensityFunction()
            )
        end

        @testset "Performance difference" begin
            # Both modes should give same result
            model_gen = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
            model_graph = set_evaluation_mode(model, UseGraph())

            params = [0.5, 1.0]  # x, y
            logp_gen = Base.invokelatest(LogDensityProblems.logdensity, model_gen, params)
            logp_graph = Base.invokelatest(
                LogDensityProblems.logdensity, model_graph, params
            )

            @test logp_gen ≈ logp_graph
        end
    end

    @testset "Integration tests" begin
        @testset "Full workflow" begin
            # Define model
            model_def = @bugs begin
                mu ~ Normal(0, 10)
                sigma ~ Gamma(1, 1)
                for i in 1:5
                    y[i] ~ Normal(mu, sigma)
                end
            end

            # Compile with data
            data = (; y=[1.0, 2.0, 1.5, 2.5, 1.8])
            model = compile(model_def, data)

            # Check basic properties
            @test length(parameters(model)) == 2
            @test length(variables(model)) == 7

            # Initialize
            model = initialize!(model, (; mu=1.5, sigma=0.5))

            # Get parameters (default transformed)
            params = Base.invokelatest(getparams, model)
            @test length(params) == 2
            params_dict = Base.invokelatest(getparams, Dict, model)
            @test params_dict[@varname(mu)] ≈ 1.5  # mu (identity transform)
            @test params_dict[@varname(sigma)] ≈ log(0.5)  # sigma (log transformed)

            # Condition on mu
            model_cond = condition(model, (; mu=2.0))
            @test length(parameters(model_cond)) == 1
            @test parameters(model_cond) == [@varname(sigma)]

            # Switch to untransformed
            model_untrans = settrans(model_cond, false)
            params_untrans = Base.invokelatest(getparams, model_untrans)
            @test length(params_untrans) == 1
            @test params_untrans[1] ≈ 0.5

            # Decondition
            model_decond = decondition(model_cond)
            @test length(parameters(model_decond)) == 2
            @test Set(parameters(model_decond)) == Set([@varname(mu), @varname(sigma)])
        end

        @testset "Model show method" begin
            model_def = @bugs begin
                alpha ~ Normal(0, 1)
                beta[1] ~ Normal(0, 1)
                beta[2] ~ Normal(0, 1)
                sigma ~ Gamma(1, 1)
            end

            model = compile(model_def, (;))

            # Test that show doesn't error
            io = IOBuffer()
            show(io, model)
            output = String(take!(io))

            @test occursin("BUGSModel", output)
            @test occursin("Model parameters:", output)
            @test occursin("alpha", output)
            @test occursin("beta", output)
            @test occursin("sigma", output)
            @test occursin("Variable sizes and types:", output)
        end
    end
end

@testset "rand draws from the prior" begin
    model_def = @bugs begin
        mu ~ dnorm(0, 1)
        for i in 1:N
            y[i] ~ dnorm(mu, 1)
        end
        doubled = 2 * mu
    end
    model = compile(model_def, (N=3, y=[1.2, 0.8, 1.5]), (; mu=0.0))

    draw = rand(StableRNG(7), model)
    @test draw isa NamedTuple
    @test keys(draw) == keys(model.evaluation_env)

    # Observed data stays fixed, deterministic nodes are recomputed from the draw.
    @test draw.y == [1.2, 0.8, 1.5]
    @test draw.doubled == 2 * draw.mu

    @test rand(StableRNG(7), model).mu == draw.mu
    @test rand(StableRNG(8), model).mu != draw.mu
    @test rand(model) isa NamedTuple

    # Draws are independent copies, not views into the model's environment.
    a, b = rand(StableRNG(1), model), rand(StableRNG(2), model)
    @test a.mu != b.mu
    @test model.evaluation_env.mu == 0.0

    many = rand(StableRNG(3), model, 5)
    @test many isa Vector
    @test length(many) == 5
    @test allunique(d.mu for d in many)
end
