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
        function sample_starts(model; adtype=AutoReverseDiff(; compile=false))
            starts = Vector{Float64}[]
            function callback(rng, model, sampler, transition, state, iteration; kwargs...)
                return iteration == 1 && push!(starts, sort(transition.z.θ))
            end
            AbstractMCMC.sample(
                StableRNG(1234),
                model,
                HMC(1e-8, 1),
                MCMCSerial(),
                3,
                3;
                adtype,
                callback,
                n_adapts=0,
                progress=false,
            )
            return starts
        end

        model_def = @bugs begin
            for i in 1:2
                x[i] ~ dnorm(0, 1.0E-6)
                y[i] ~ dnorm(x[i], 1)
            end
        end
        data = (; y=[1.0, 2.0])
        inits = (; x=[50.0, missing])
        for model in
            (compile(model_def, data, inits), initialize!(compile(model_def, data), inits))
            starts = sample_starts(model)
            @test last.(starts) ≈ fill(50.0, 3)
            @test allunique(first.(starts))
            @test all(x -> abs(x) < 2, first.(starts))
        end

        # The prior of `x` only exists for `a > 1`, which most draws are not.
        dependent = @bugs begin
            a ~ dnorm(10, 1)
            x ~ dnorm(0, a - 1)
            y ~ dnorm(x, 1)
        end
        @test length(sample_starts(compile(dependent, (; y=1.0)))) == 3

        bounded = @bugs begin
            a ~ dunif(0, 1)
            y ~ dunif(0, a)
        end
        @test_throws "Give other initial values" sample_starts(
            compile(bounded, (; y=0.5), (; a=0.3))
        )

        # At `x = 0`, ForwardDiff rejects the negative derivative of `p[1]` with a
        # `DomainError` and the asymmetric derivative of `S` with a `PosDefException`.
        zero_probability = @bugs begin
            x ~ dnorm(0, 1)
            p[1] = -x
            p[2] = 1 + x
            y ~ dcat(p[1:2])
        end
        asymmetric = @bugs begin
            x ~ dnorm(0, 1)
            S[1, 1] = 1
            S[1, 2] = x
            S[2, 1] = -x
            S[2, 2] = 1
            y[1:2] ~ MvNormal(mu[1:2], S[1:2, 1:2])
        end
        for (model_def, data) in
            ((zero_probability, (; y=2)), (asymmetric, (; y=[1.0, 2.0], mu=[0.0, 0.0])))
            @test_throws "try another `adtype`" sample_starts(
                compile(model_def, data, (; x=0.0)); adtype=AutoForwardDiff()
            )
        end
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
