@testset "AdvancedHMC" begin
    @testset "sample prepares AD models in function scope" begin
        @model function normal_location_hmc((; y, mu), sigma, N)
            mu ~ Normal(0, 10)
            for i in 1:N
                y[i] ~ Normal(mu, sigma)
            end
        end

        function run_sampling(args...)
            model = normal_location_hmc((; y=[1.2, 0.9, 1.4]), 1.0, 3)
            callback_models = Any[]
            function callback(
                rng, sampled_model, sampler, transition, state, iteration; kwargs...
            )
                return push!(callback_models, sampled_model.logdensity)
            end
            draws = AbstractMCMC.sample(
                StableRNG(1234),
                model,
                HMC(0.1, 2),
                args...;
                adtype=AutoReverseDiff(; compile=false),
                callback,
                n_adapts=0,
                progress=false,
            )
            return draws, callback_models
        end

        draws, callback_models = run_sampling(3)
        is_ad_model =
            m -> m isa JuliaBUGS.BUGSModelWithGradient && m.adtype isa AutoReverseDiff

        @test length(draws) == length(callback_models) == 3
        @test all(is_ad_model, callback_models)

        chains, callback_models = run_sampling(MCMCSerial(), 2, 2)
        @test length(chains) == 2
        @test all(chain -> length(chain) == 2, chains)
        @test length(callback_models) == 4
        @test all(is_ad_model, callback_models)

        caught = try
            AbstractMCMC.sample(
                StableRNG(1234),
                normal_location_hmc((; y=[1.2, 0.9, 1.4]), 1.0, 3),
                HMC(0.1, 2),
                1;
                n_adapts=0,
                progress=false,
            )
            nothing
        catch exception
            exception
        end
        @test caught isa ArgumentError
        @test occursin("adtype", sprint(showerror, caught))
    end

    @testset "sample starts from the given values" begin
        # The step size is too small to leave the start.
        function starts(model; adtype=AutoReverseDiff(; compile=false))
            chains = AbstractMCMC.sample(
                StableRNG(1234),
                model,
                HMC(1e-8, 1),
                MCMCSerial(),
                1,
                2;
                adtype,
                n_adapts=0,
                progress=false,
            )
            return [only(chain).params for chain in chains]
        end

        model_def = @bugs begin
            x ~ dnorm(0, 1.0E-6)
            y ~ dnorm(x, 1)
        end
        inits = (; x=50.0)
        for model in
            (compile(model_def, (;), inits), initialize!(compile(model_def, (;)), inits))
            a, b = starts(model)
            @test a[@varname(x)] ≈ b[@varname(x)] ≈ 50
            @test a[@varname(y)] != b[@varname(y)]
            @test all(params -> abs(params[@varname(y)]) < 2, (a, b))
        end

        # The prior of `x` only exists for `a > 1`, which most draws are not.
        dependent = @bugs begin
            a ~ dnorm(10, 1)
            x ~ dnorm(0, a - 1)
        end
        @test length(starts(compile(dependent, (;)))) == 2

        # `y` is impossible at `x = -1`. At `x = 0` it is possible, and only ForwardDiff fails.
        model_def = @bugs begin
            x ~ dnorm(0, 1)
            p[1] = -x
            p[2] = 1 + x
            y ~ dcat(p[1:2])
        end
        @test_throws "Give other initial values" starts(
            compile(model_def, (; y=2), (; x=-1.0))
        )
        @test_throws "try another `adtype`" starts(
            compile(model_def, (; y=2), (; x=0.0)); adtype=AutoForwardDiff()
        )
    end

    @testset "Generation of parameter names" begin
        model_def = @bugs begin
            x[1:2] ~ dmnorm(mu[:], sigma[:, :])
            x[3] ~ dnorm(0, 1)
            y = x[1] + x[3]
        end
        data = (mu=[0, 0], sigma=[1 0; 0 1])
        ad_model = compile(model_def, data; adtype=AutoReverseDiff(; compile=true))
        n_samples, n_adapts = 10, 0
        D = LogDensityProblems.dimension(ad_model)
        initial_θ = rand(D)
        samples_and_stats = Base.invokelatest(
            AbstractMCMC.sample,
            StableRNG(1234),
            ad_model,
            NUTS(0.8),
            n_samples;
            progress=false,
            chain_type=Chains,
            n_adapts=n_adapts,
            initial_params=initial_θ,
            discard_initial=n_adapts,
        )

        @test samples_and_stats.name_map.parameters ==
            [Symbol("x[3]"), Symbol("x[1:2][1]"), Symbol("x[1:2][2]"), :y]
    end

    @testset "Inference results on examples: $example" for example in
                                                           [:seeds, :rats, :stacks]
        (; model_def, data, inits, inits_alternative, reference_results) = Base.getfield(
            JuliaBUGS.BUGSExamples, example
        )
        # Seeds omits the random effects from its primary initial values. Otherwise
        # compile draws them before the sampler's StableRNG takes effect.
        initial_values = merge(inits_alternative, inits)
        ad_model = JuliaBUGS.compile(
            model_def, data, initial_values; adtype=AutoReverseDiff(; compile=true)
        )

        # Seeds' alpha1 has a mean close to zero relative to its posterior spread.
        n_samples = example === :seeds ? 5000 : 1000
        n_adapts = 1000
        initial_θ = Base.invokelatest(JuliaBUGS.getparams, ad_model.base_model)

        samples_and_stats = Base.invokelatest(
            AbstractMCMC.sample,
            StableRNG(1234),
            ad_model,
            NUTS(0.8),
            n_samples;
            progress=false,
            chain_type=Chains,
            n_adapts=n_adapts,
            initial_params=initial_θ,
            discard_initial=n_adapts,
        )

        @testset "$example: $var" for var in keys(reference_results)
            @test summarize(samples_and_stats)[var].nt.mean[1] ≈ reference_results[var].mean rtol =
                0.3
            @test summarize(samples_and_stats)[var].nt.std[1] ≈ reference_results[var].std rtol =
                0.3
        end
    end
end
