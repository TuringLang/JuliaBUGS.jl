using Test
using JuliaBUGS
using JuliaBUGS: @bugs, compile, @varname, Gibbs, verify_sampler_map, expand_variables
using ADTypes
using AbstractMCMC
using Random
using OrderedCollections: OrderedDict
using MCMCChains: Chains
using ReverseDiff
using Statistics
using StatsBase: mode

@testset "Gibbs" begin
    @testset "verify_sampler_map" begin
        # Simple model for testing
        model_def = @bugs begin
            α ~ Normal(0, 1)
            β ~ Normal(α, 1)
            γ ~ Normal(β, 1)
            y ~ Normal(γ, 1)
        end
        model = compile(model_def, (; y=1.0))

        @testset "Valid sampler maps" begin
            # All parameters covered with single sampler
            sampler_map = OrderedDict([@varname(α), @varname(β), @varname(γ)] => RWMH(3))
            @test verify_sampler_map(model, sampler_map)

            # Different samplers for different parameters
            sampler_map = OrderedDict(
                [@varname(α)] => RWMH(1), [@varname(β), @varname(γ)] => RWMH(2)
            )
            @test verify_sampler_map(model, sampler_map)

            # Each parameter with its own sampler
            sampler_map = OrderedDict(
                @varname(α) => RWMH(1), @varname(β) => RWMH(1), @varname(γ) => RWMH(1)
            )
            @test verify_sampler_map(model, sampler_map)
        end

        @testset "Invalid sampler maps" begin
            # Missing parameter
            sampler_map = OrderedDict([@varname(α), @varname(β)] => RWMH(2))
            @test_throws ArgumentError verify_sampler_map(model, sampler_map)

            # Extra parameter not in model
            sampler_map = OrderedDict(
                [@varname(α), @varname(β), @varname(γ), @varname(δ)] => RWMH(4)
            )
            @test_throws ArgumentError verify_sampler_map(model, sampler_map)

            # Duplicate coverage
            sampler_map = OrderedDict(
                [@varname(α), @varname(β)] => RWMH(2), [@varname(β), @varname(γ)] => RWMH(2)
            )
            @test_throws ArgumentError verify_sampler_map(model, sampler_map)
        end
    end

    @testset "Subsuming behavior" begin
        # Model with array parameters
        model_def = @bugs begin
            for i in 1:3
                x[i] ~ Normal(0, 1)
            end
            μ ~ Normal(0, 10)
            for i in 1:3
                y[i] ~ Normal(x[i] + μ, 1)
            end
        end
        y_data = [1.0, 2.0, 3.0]
        model = compile(model_def, (; y=y_data))

        @testset "expand_variables" begin
            model_params = model.graph_evaluation_data.sorted_parameters

            # Test expanding x to x[1], x[2], x[3]
            expanded = expand_variables([@varname(x)], model_params)
            @test length(expanded) == 3
            @test @varname(x[1]) in expanded
            @test @varname(x[2]) in expanded
            @test @varname(x[3]) in expanded

            # Test μ stays as is
            expanded = expand_variables([@varname(μ)], model_params)
            @test length(expanded) == 1
            @test @varname(μ) in expanded

            # Test mixed
            expanded = expand_variables([@varname(x), @varname(μ)], model_params)
            @test length(expanded) == 4
            @test @varname(x[1]) in expanded
            @test @varname(x[2]) in expanded
            @test @varname(x[3]) in expanded
            @test @varname(μ) in expanded
        end

        @testset "Subsuming in verify_sampler_map" begin
            # Valid: x covers x[1], x[2], x[3]
            sampler_map = OrderedDict(@varname(x) => RWMH(3), @varname(μ) => RWMH(1))
            @test verify_sampler_map(model, sampler_map)

            # Valid: explicit indexing
            sampler_map = OrderedDict(
                [@varname(x[1]), @varname(x[2]), @varname(x[3])] => RWMH(3),
                @varname(μ) => RWMH(1),
            )
            @test verify_sampler_map(model, sampler_map)

            # Invalid: mixing subsuming and explicit (duplicate coverage)
            sampler_map = OrderedDict(
                @varname(x) => RWMH(3), @varname(x[1]) => RWMH(1), @varname(μ) => RWMH(1)
            )
            @test_throws ArgumentError verify_sampler_map(model, sampler_map)

            # Invalid: partial coverage with subsuming
            # (x[1] and x[2] but not x[3])
            sampler_map = OrderedDict(
                [@varname(x[1]), @varname(x[2])] => RWMH(2), @varname(μ) => RWMH(1)
            )
            @test_throws ArgumentError verify_sampler_map(model, sampler_map)
        end
    end

    @testset "Simple gibbs (legacy test)" begin
        model_def = @bugs begin
            # Likelihood
            for i in 1:N
                y[i] ~ dnorm(mu[i], tau)
                mu[i] = alpha + beta * x[i]
            end

            # Priors
            alpha ~ dnorm(0, 0.01)
            beta ~ dnorm(0, 0.01)
            sigma ~ dunif(0, 10)

            # Precision
            tau = pow(sigma, -2)

            # Generated Quantities for testing purposes
            gen_quant = alpha + beta * sigma
        end

        # ground truth: alpha = 3, beta = 2, sigma = 1
        data = (
            N=10,
            x=[0.0, 1.11, 2.22, 3.33, 4.44, 5.56, 6.67, 7.78, 8.89, 10.0],
            y=[1.58, 4.80, 7.10, 8.86, 11.73, 14.52, 18.22, 18.73, 21.04, 22.93],
        )

        model = compile(model_def, data, (;))

        # single step
        p_s, st_init = Base.invokelatest(
            AbstractMCMC.step,
            Random.default_rng(),
            AbstractMCMC.LogDensityModel(model),
            Gibbs(model, RWMH(1)),
        )

        # following step
        p_s, st = Base.invokelatest(
            AbstractMCMC.step,
            Random.default_rng(),
            AbstractMCMC.LogDensityModel(model),
            Gibbs(model, RWMH(1)),
            st_init,
        )

        # Test that state contains evaluation environment
        @test st isa JuliaBUGS.GibbsState
        @test st.evaluation_env isa NamedTuple
        @test haskey(st.evaluation_env, :alpha)
        @test haskey(st.evaluation_env, :beta)
        @test haskey(st.evaluation_env, :sigma)
    end

    @testset "Gibbs sampling integration" begin
        # Simple hierarchical model
        model_def = @bugs begin
            μ ~ Normal(0, 10)
            τ ~ Gamma(1, 1)
            σ = 1 / sqrt(τ)
            for i in 1:N
                θ[i] ~ Normal(μ, σ)
                y[i] ~ Normal(θ[i], 1)
            end
        end

        N = 5
        y_data = [1.0, 1.5, 2.0, 2.5, 3.0]
        model = compile(model_def, (; N=N, y=y_data))

        @testset "Basic Gibbs construction" begin
            # Using same sampler for all parameters
            gibbs = Gibbs(model, RWMH(1))
            @test length(gibbs.sampler_map) ==
                length(model.graph_evaluation_data.sorted_parameters)

            # Using specific sampler map
            sampler_map = OrderedDict(
                @varname(μ) => RWMH(1),
                @varname(τ) => RWMH(1),
                @varname(θ) => RWMH(5),  # Subsumes θ[1], ..., θ[5]
            )
            gibbs = Gibbs(model, sampler_map)
            @test gibbs isa Gibbs
            @test length(gibbs.sampler_map) == 3
        end

        @testset "Gibbs sampling runs" begin
            sampler_map = OrderedDict(
                @varname(μ) => RWMH(1), @varname(τ) => RWMH(1), @varname(θ) => RWMH(5)
            )
            gibbs = Gibbs(model, sampler_map)

            # Test that sampling runs without error
            rng = Random.MersenneTwister(123)
            chain = Base.invokelatest(
                sample, rng, model, gibbs, 100; progress=false, chain_type=Chains
            )

            @test chain isa AbstractMCMC.AbstractChains
            @test size(chain, 1) == 100  # Number of samples
            @test size(chain, 2) == 8    # μ, τ, θ[1:5], and lp
            # `Gibbs` reports no statistics of its own, so the model's log density stands in.
            @test chain.name_map[:internals] == [:lp]
            @test all(isfinite, vec(chain[:lp].data))

            draws = Base.invokelatest(
                sample,
                Random.MersenneTwister(123),
                model,
                gibbs,
                2;
                adtype=AutoReverseDiff(),
                progress=false,
            )
            @test length(draws) == 2
        end
    end

    @testset "Gibbs correctness tests" begin
        @testset "Conjugate Normal-Normal model" begin
            # Model: y ~ Normal(μ, 1), μ ~ Normal(0, 1)
            # Posterior: μ | y ~ Normal(y/2, 1/√2)
            model_def = @bugs begin
                μ ~ Normal(0, 1)
                y ~ Normal(μ, 1)
            end

            y_obs = 2.0
            model = compile(model_def, (; y=y_obs))

            rng = Random.MersenneTwister(42)
            gibbs = Gibbs(model, RWMH(1))
            chain = Base.invokelatest(
                sample,
                rng,
                model,
                gibbs,
                50000;
                progress=false,
                chain_type=Chains,
                discard_initial=10000,
            )

            # Extract μ samples
            μ_samples = vec(chain[:μ].data)

            # Theoretical posterior
            posterior_mean = y_obs / 2
            posterior_std = 1 / sqrt(2)

            # Test convergence to correct posterior
            @test mean(μ_samples) ≈ posterior_mean atol = 0.4
            @test std(μ_samples) ≈ posterior_std atol = 0.2
        end

        @testset "Linear regression convergence" begin
            # Use the regression model with known ground truth
            model_def = @bugs begin
                # Likelihood
                for i in 1:N
                    y[i] ~ dnorm(mu[i], tau)
                    mu[i] = alpha + beta * x[i]
                end

                # Priors - use reasonable priors for better mixing
                alpha ~ dnorm(0, 0.1)     # Prior std = sqrt(1/0.1) ≈ 3.16
                beta ~ dnorm(0, 0.1)      # Prior std = sqrt(1/0.1) ≈ 3.16
                tau ~ dgamma(1, 1)        # More informative prior
            end

            # Generate data from known parameters
            true_alpha = 3.0
            true_beta = 2.0
            true_sigma = 1.0

            Random.seed!(123)
            N = 30  # Fewer points for faster sampling
            x_data = collect(range(0, 10; length=N))
            y_data = true_alpha .+ true_beta .* x_data .+ randn(N) .* true_sigma

            data = (N=N, x=x_data, y=y_data)

            # Initialize near reasonable values for better mixing
            inits = (; alpha=0.0, beta=0.0, tau=1.0)
            model = compile(model_def, data, inits)

            rng = Random.MersenneTwister(42)
            gibbs = Gibbs(model, RWMH(1))
            chain = Base.invokelatest(
                sample,
                rng,
                model,
                gibbs,
                20000;
                progress=false,
                chain_type=Chains,
                discard_initial=5000,
            )

            # Test convergence to approximate true parameters
            @test mean(chain[:alpha]) ≈ true_alpha atol = 0.5
            @test mean(chain[:beta]) ≈ true_beta atol = 0.3
            @test mean(1 ./ sqrt.(chain[:tau])) ≈ true_sigma atol = 0.3
        end

        @testset "Compare Gibbs with HMC" begin
            # Simple model where both samplers should work well
            model_def = @bugs begin
                μ ~ Normal(0, 2)
                σ ~ truncated(Normal(1, 0.5), 0, Inf)
                for i in 1:N
                    y[i] ~ Normal(μ, σ)
                end
            end

            N = 20
            Random.seed!(456)
            true_μ = 1.5
            true_σ = 0.8
            y_data = true_μ .+ randn(N) .* true_σ

            model = compile(model_def, (; N=N, y=y_data))

            # Sample with Gibbs
            rng1 = Random.MersenneTwister(789)
            gibbs = Gibbs(model, RWMH(1))
            chain_gibbs = Base.invokelatest(
                sample,
                rng1,
                model,
                gibbs,
                5000;
                progress=false,
                chain_type=Chains,
                discard_initial=1000,
            )

            # Sample with HMC (would need AdvancedHMC)
            # This test would verify that both samplers produce similar posterior distributions

            # For now, just test that Gibbs gives reasonable results
            μ_mean_gibbs = mean(chain_gibbs[:μ])
            σ_mean_gibbs = mean(chain_gibbs[:σ])

            # Should be close to MLE estimates
            mle_μ = mean(y_data)
            @test μ_mean_gibbs ≈ mle_μ atol = 0.1
            @test σ_mean_gibbs > 0.5 && σ_mean_gibbs < 1.5  # Reasonable range
        end

        @testset "Gibbs with mixed samplers" begin
            # Test using different samplers for different parameters
            model_def = @bugs begin
                # Continuous parameters
                μ ~ Normal(0, 10)
                σ ~ truncated(Normal(1, 1), 0, Inf)

                # Discrete parameter 
                k ~ Categorical(probs[:])

                # Observations
                for i in 1:N
                    y[i] ~ Normal(μ + k, σ)
                end
            end

            N = 30
            Random.seed!(321)
            true_μ = 1.0
            true_k = 2
            true_σ = 0.5
            y_data = true_μ .+ true_k .+ randn(N) .* true_σ
            probs = [0.3, 0.3, 0.4]

            model = compile(model_def, (; N=N, y=y_data, probs=probs))

            sampler_map = OrderedDict(
                @varname(k) => JuliaBUGS.EnumeratedSampler(),
                [@varname(μ), @varname(σ)] => RWMH(2),
            )
            gibbs = Gibbs(model, sampler_map)

            rng = Random.MersenneTwister(999)
            chain = Base.invokelatest(
                sample,
                rng,
                model,
                gibbs,
                3000;
                progress=false,
                chain_type=Chains,
                discard_initial=500,
            )

            # Check that we recover reasonable values
            @test mean(chain[:μ] .+ chain[:k]) ≈ mean(y_data) atol = 0.2
            @test mode(Int.(vec(chain[:k].data))) == true_k  # Most frequent value should be true k
        end

        @testset "Conditioning correctness" begin
            # Test that Gibbs respects conditioning and only updates the right variables
            model_def = @bugs begin
                a ~ Normal(0, 1)
                b ~ Normal(a, 1)
                c ~ Normal(b, 1)
                y ~ Normal(c, 0.1)
            end

            y_obs = 1.5
            model = compile(model_def, (; y=y_obs))

            # Test different conditioning patterns
            @testset "Update only a" begin
                sampler_map = OrderedDict(
                    @varname(a) => RWMH(1), [@varname(b), @varname(c)] => RWMH(2)
                )
                gibbs = Gibbs(model, sampler_map)

                # Initialize with specific values
                initial_params = (; a=0.5, b=1.0, c=1.5)
                model_init = JuliaBUGS.initialize!(model, initial_params)

                # Take one step
                rng = Random.MersenneTwister(123)
                env1, state = Base.invokelatest(
                    AbstractMCMC.step, rng, AbstractMCMC.LogDensityModel(model_init), gibbs
                )
                env2, _ = Base.invokelatest(
                    AbstractMCMC.step,
                    rng,
                    AbstractMCMC.LogDensityModel(model_init),
                    gibbs,
                    state,
                )

                # When updating a, b and c should remain fixed in that sub-step
                # But they might change in the next sub-step
                # This is a bit tricky to test without looking at internals

                # At least verify that all parameters can change
                @test env2.a != initial_params.a ||
                    env2.b != initial_params.b ||
                    env2.c != initial_params.c
            end
        end
    end

    @testset "Gibbs with complex models" begin
        # Model with both scalar and array parameters
        model_def = @bugs begin
            # Hyperparameters
            α ~ Gamma(1, 1)
            β ~ Gamma(1, 1)

            # Group means
            for j in 1:J
                μ[j] ~ Normal(0, 10)
            end

            # Individual effects
            for i in 1:N
                group[i] = group_id[i]
                θ[i] ~ Normal(μ[group[i]], 1)
                y[i] ~ Normal(θ[i], 1)
            end
        end

        J = 3
        N = 9
        group_id = [1, 1, 1, 2, 2, 2, 3, 3, 3]
        y_data = randn(N) .+ [0, 0, 0, 1, 1, 1, 2, 2, 2]

        model = compile(model_def, (; J=J, N=N, group_id=group_id, y=y_data))

        @testset "Complex model sampler map" begin
            # α and β are generated quantities (unused in the likelihood) and are
            # correctly excluded from model_parameters, so they don't need samplers.
            # Test various ways to specify the sampler map
            sampler_map1 = OrderedDict(@varname(μ) => RWMH(3), @varname(θ) => RWMH(N))
            @test verify_sampler_map(model, sampler_map1)

            # More granular specification
            sampler_map2 = OrderedDict(
                [@varname(μ[1]), @varname(μ[2]), @varname(μ[3])] => RWMH(3),
                [@varname(θ[i]) for i in 1:N] => RWMH(N),
            )
            @test verify_sampler_map(model, sampler_map2)
        end
    end

    @testset "Exact finite discrete blocks" begin
        array_model_def = @bugs begin
            for i in 1:3
                k[i] ~ dbern(0.5)
            end
        end
        array_model = compile(array_model_def, (;), (; k=zeros(Int, 3)))
        array_gibbs = Gibbs(
            array_model, OrderedDict(@varname(k) => JuliaBUGS.EnumeratedSampler())
        )
        logdensitymodel = AbstractMCMC.LogDensityModel(array_model)
        rng = StableRNG(2027)
        _, state = Base.invokelatest(AbstractMCMC.step, rng, logdensitymodel, array_gibbs)
        draws = NamedTuple[]
        for _ in 1:10
            draw, state = Base.invokelatest(
                AbstractMCMC.step, rng, logdensitymodel, array_gibbs, state
            )
            push!(draws, draw)
        end
        @test allunique(objectid(draw.k) for draw in draws)

        scalar_model_def = @bugs begin
            k ~ dbern(0.5)
        end
        scalar_model = JuliaBUGS.settrans(compile(scalar_model_def, (;), (; k=0)), false)
        scalar_gibbs = Gibbs(scalar_model, RWMH(1))
        logdensitymodel = AbstractMCMC.LogDensityModel(scalar_model)
        _, state = Base.invokelatest(AbstractMCMC.step, rng, logdensitymodel, scalar_gibbs)
        draw, _ = Base.invokelatest(
            AbstractMCMC.step, rng, logdensitymodel, scalar_gibbs, state
        )
        @test draw.k in (0, 1)
        @test !scalar_model.transformed
    end

    @testset "Gibbs with AdvancedHMC/AdvancedMH integration" begin
        using AdvancedHMC: HMC, NUTS
        using AdvancedMH: RWMH, StaticMH
        using Distributions: Product, fill

        @testset "Multivariate discrete blocks reject continuous samplers" begin
            @model function dm_block_model((; counts, y), alpha)
                counts[1:3] ~ DirichletMultinomial(2, alpha)
                y ~ Normal(counts[1], 1)
            end
            model = dm_block_model((; y=0.0), [1.0, 2.0, 3.0])

            @test_throws r"AdvancedHMC cannot update discrete Gibbs variables" Gibbs(
                model, (NUTS(0.65), ADTypes.AutoForwardDiff())
            )
            @test_throws r"SliceSampling cannot update discrete Gibbs variables" Gibbs(
                model, SliceSampling.SliceSteppingOut(1.0)
            )
        end

        @testset "Multinomial blocks use EnumeratedSampler in Gibbs" begin
            p, y = [0.2, 0.3, 0.5], 1.75
            model_def = @bugs begin
                c[1:3] ~ dmulti(p[1:3], 2)
                y ~ dnorm(2 * c[1] - c[2], 1)
            end
            model = compile(model_def, (; p, y, c=Vector{Union{Missing,Int}}(missing, 3)))
            gibbs = Gibbs(model, (NUTS(0.65), ADTypes.AutoForwardDiff()))
            @test only(values(gibbs.sampler_map)) isa JuliaBUGS.EnumeratedSampler

            draws = AbstractMCMC.sample(
                StableRNG(76), model, gibbs, 2000; discard_initial=100, progress=false
            )
            mass = Dict{NTuple{3,Int},Float64}()
            for i in 1:3, j in 1:3
                c = ntuple(k -> (i == k) + (j == k), 3)
                mass[c] = get(mass, c, 0.0) + p[i] * p[j] * pdf(Normal(2c[1] - c[2], 1), y)
            end
            sampled = [Tuple(draw.params[@varname(c[1:3])]) for draw in draws]
            for (c, w) in mass
                @test count(==(c), sampled) / length(sampled) ≈ w / sum(values(mass)) atol =
                    0.04
            end
        end

        @testset "Collapsed Gibbs with UseAutoMarginalization" begin
            p, y = [0.2, 0.3, 0.5], 1.75
            def = @bugs begin
                mu ~ dnorm(0, 1)
                b ~ dnorm(0, 1)
                c[1:3] ~ dmulti(p[1:3], 1)
                y ~ dnorm(mu + b + c[1], 1)
            end
            data = (; p, y, c=Vector{Union{Missing,Int}}(missing, 3))
            marg_model = JuliaBUGS.set_evaluation_mode(
                JuliaBUGS.settrans(compile(def, data, (; mu=0.0, b=0.0)), true),
                JuliaBUGS.UseAutoMarginalization(),
            )

            @test_throws r"marginalized out under UseAutoMarginalization" Gibbs(
                marg_model,
                OrderedDict(
                    @varname(mu) => (HMC(0.4, 5), ADTypes.AutoForwardDiff()),
                    @varname(b) => SliceSampling.SliceSteppingOut(1.0),
                    @varname(c) => JuliaBUGS.EnumeratedSampler(),
                ),
            )
            all_discrete_def = @bugs begin
                c[1:3] ~ dmulti(p[1:3], 1)
                y ~ dnorm(c[1], 1)
            end
            all_discrete = JuliaBUGS.set_evaluation_mode(
                JuliaBUGS.settrans(compile(all_discrete_def, (; p, y)), true),
                JuliaBUGS.UseAutoMarginalization(),
            )
            @test_throws r"no continuous parameters" Gibbs(all_discrete, RWMH(1))
            @test Set(
                keys(Gibbs(marg_model, SliceSampling.SliceSteppingOut(1.0)).sampler_map)
            ) == Set([[@varname(mu)], [@varname(b)]])

            gibbs = Gibbs(
                marg_model,
                OrderedDict(
                    @varname(mu) => (HMC(0.4, 5), ADTypes.AutoForwardDiff()),
                    @varname(b) => SliceSampling.SliceSteppingOut(1.0),
                ),
            )
            _, init_state = AbstractMCMC.step(
                StableRNG(85), AbstractMCMC.LogDensityModel(marg_model), gibbs
            )
            @test all(
                cm ->
                    cm.evaluation_mode isa JuliaBUGS.UseAutoMarginalization &&
                    LogDensityProblems.dimension(cm) == 1,
                values(init_state.cached_conditioned_models),
            )

            draws = AbstractMCMC.sample(
                StableRNG(85), marg_model, gibbs, 1000; discard_initial=200, progress=false
            )
            # Conditional on c[1], E[mu | c, y] = E[b | c, y] = (y - c[1]) / 3, Var = 2/3.
            weights = [p[i] * pdf(Normal(i == 1, sqrt(3)), y) for i in 1:3]
            q = first(weights) / sum(weights)
            mus = [draw.params[@varname(mu)] for draw in draws]
            bs = [draw.params[@varname(b)] for draw in draws]
            counts = [draw.params[@varname(c[1:3])] for draw in draws]
            @test mean(mus) ≈ (y - q) / 3 atol = 0.13
            @test mean(bs) ≈ (y - q) / 3 atol = 0.13
            @test var(mus) ≈ 2 / 3 + q * (1 - q) / 9 atol = 0.15
            @test all(c -> insupport(Multinomial(1, p), c) && eltype(c) == Int, counts)
            @test mean(first, counts) ≈ q atol = 0.07
            @test draws[1].stats.lp ≈ LogDensityProblems.logdensity(
                marg_model, [draws[1].params[@varname(mu)], draws[1].params[@varname(b)]]
            )
        end

        @testset "Gradient-based samplers with AD backends" begin
            model_def = @bugs begin
                μ ~ Normal(0, 10)
                σ ~ truncated(Normal(1, 1), 0, Inf)
                for i in 1:N
                    y[i] ~ Normal(μ, σ)
                end
            end

            N = 20
            y_data = randn(N) .+ 2.0
            model = compile(model_def, (; N=N, y=y_data))

            @testset "HMC/NUTS requires explicit AD backend" begin
                sampler_map_invalid = OrderedDict(
                    @varname(μ) => HMC(0.01, 10),  # Missing AD backend
                    @varname(σ) => RWMH(1),
                )
                @test_throws ArgumentError Gibbs(model, sampler_map_invalid)

                sampler_map_nuts = OrderedDict(
                    @varname(μ) => NUTS(0.65),  # Missing AD backend
                    @varname(σ) => RWMH(1),
                )
                @test_throws ArgumentError Gibbs(model, sampler_map_nuts)
            end

            @testset "Different AD backends" begin
                # Test with ForwardDiff (should work for small models)
                sampler_map2 = OrderedDict(
                    @varname(μ) => (HMC(0.01, 10), ADTypes.AutoForwardDiff()),
                    @varname(σ) => (NUTS(0.65), ADTypes.AutoReverseDiff()),
                )
                gibbs2 = Gibbs(model, sampler_map2)
                single_site_gibbs = Gibbs(model, (HMC(0.01, 10), ADTypes.AutoForwardDiff()))
                @test length(single_site_gibbs.sampler_map) ==
                    length(model.graph_evaluation_data.model_parameters)

                rng = Random.MersenneTwister(456)
                chain2 = Base.invokelatest(
                    sample, rng, model, gibbs2, 50; progress=false, chain_type=Chains
                )

                @test chain2 isa AbstractMCMC.AbstractChains
                @test size(chain2, 1) == 50

                # Check that samples are reasonable
                μ_samples = vec(chain2[:μ].data)
                σ_samples = vec(chain2[:σ].data)
                @test all(isfinite, μ_samples)
                @test all(isfinite, σ_samples)
                @test all(σ_samples .> 0)  # σ should be positive
            end
        end

        @testset "Mixed samplers (HMC + AdvancedMH)" begin
            # Model with continuous and discrete parameters
            model_def = @bugs begin
                # Continuous parameters
                μ ~ Normal(0, 10)
                log_σ ~ Normal(0, 1)
                σ = exp(log_σ)

                # Discrete parameter
                k ~ Categorical(p[:])

                # Likelihood
                for i in 1:N
                    y[i] ~ Normal(μ + k * 0.5, σ)
                end
            end

            N = 30
            p_data = [0.3, 0.4, 0.3]
            y_data = randn(N) .+ 1.5
            model = compile(model_def, (; N=N, p=p_data, y=y_data))

            sampler_map = OrderedDict(
                [@varname(μ), @varname(log_σ)] => (HMC(0.1, 10), ADTypes.AutoReverseDiff()),  # Larger step size
                @varname(k) => JuliaBUGS.EnumeratedSampler(),
            )
            gibbs = Gibbs(model, sampler_map)

            # Initialize with reasonable values
            init_params = (; μ=mean(y_data), log_σ=0.0, k=2)
            model_init = initialize!(model, init_params)

            rng = Random.MersenneTwister(789)
            chain = Base.invokelatest(
                sample,
                rng,
                model_init,
                gibbs,
                1000;
                progress=false,
                chain_type=Chains,
                discard_initial=200,
            )

            @test chain isa AbstractMCMC.AbstractChains
            @test size(chain, 1) == 1000  # discard_initial is handled in post-processing
            @test size(chain, 2) == 4  # μ, log_σ, k, lp

            # Check that discrete parameter takes valid values
            k_samples = Int.(vec(chain[:k].data))
            @test all(k -> k in 1:3, k_samples)

            # Check numerical correctness
            μ_samples = vec(chain[:μ].data)
            log_σ_samples = vec(chain[:log_σ].data)
            # Just check that parameters are in reasonable ranges
            @test mean(μ_samples) > -1 && mean(μ_samples) < 4  # Wider range for μ
            @test mean(exp.(log_σ_samples)) > 0.1 && mean(exp.(log_σ_samples)) < 3  # Wider range for σ
        end

        @testset "Continuous blocks target their full conditionals: $adtype" for adtype in (
            ADTypes.AutoForwardDiff(), ADTypes.AutoMooncake(; config=nothing)
        )
            model_def = @bugs begin
                x ~ Normal(0, 1)
                y ~ Normal(x, 1)
                z ~ Normal(y, 1)
            end
            model = compile(model_def, (; z=1.0), (; x=0.0, y=0.0))
            gibbs = Gibbs(
                model,
                OrderedDict(
                    @varname(x) => (HMC(0.2, 5), adtype),
                    @varname(y) => RWMH([Normal(0, 0.8)]),
                ),
            )
            chain = sample(
                StableRNG(24601),
                model,
                gibbs,
                8_000;
                discard_initial=1_000,
                chain_type=Chains,
                progress=false,
            )

            @test mean(chain[:x]) ≈ 1 / 3 atol = 0.06
            @test mean(chain[:y]) ≈ 2 / 3 atol = 0.06
        end

        @testset "Graph-mode Mooncake preparation is reused across Gibbs sweeps" begin
            model_def = @bugs begin
                x ~ Normal(0, 1)
                for i in 1:2
                    n[i] ~ dpois(exp(x))
                    y[i] ~ dnorm(n[i], 1)
                end
            end
            model = compile(model_def, (; y=[2.0, 5.0]), (; x=0.0, n=[1, 4]))
            adtype = ADTypes.AutoMooncake(; config=nothing)
            x_block = [@varname(x)]
            gibbs = Gibbs(
                model,
                OrderedDict(
                    @varname(x) => (HMC(0.2, 5), adtype),
                    @varname(n) => StaticMH([Poisson(2), Poisson(5)]),
                ),
            )
            lmodel = AbstractMCMC.LogDensityModel(model)

            _, state0 = AbstractMCMC.step(StableRNG(101), lmodel, gibbs)
            _, other0 = AbstractMCMC.step(StableRNG(102), lmodel, gibbs)
            @test isempty(state0.gradient_models)
            @test state0.gradient_models !== other0.gradient_models

            _, state1 = AbstractMCMC.step(StableRNG(101), lmodel, gibbs, state0)
            @test haskey(state1.gradient_models, x_block)
            cached_prep = state1.gradient_models[x_block].prep

            _, state2 = AbstractMCMC.step(StableRNG(101), lmodel, gibbs, state1)
            @test state2.gradient_models[x_block].prep === cached_prep

            # Swapping evaluation_env on the reused preparation must match a fresh one.
            updated_n = convert(typeof(state1.evaluation_env.n), [6, 1])
            updated_env = merge(state1.evaluation_env, (; n=updated_n))
            updated_cond = JuliaBUGS.BUGSModel(
                state1.cached_conditioned_models[x_block]; evaluation_env=updated_env
            )
            reused = JuliaBUGS.BUGSModelWithGradient(adtype, cached_prep, updated_cond)
            fresh = JuliaBUGS.BUGSModelWithGradient(updated_cond, adtype)
            q = [0.75]
            lp_reused, g_reused = LogDensityProblems.logdensity_and_gradient(reused, q)
            lp_fresh, g_fresh = LogDensityProblems.logdensity_and_gradient(fresh, q)
            @test lp_reused ≈ lp_fresh
            @test g_reused ≈ g_fresh
            @test g_reused[1] ≈ -q[1] + sum(updated_env.n) - 2 * exp(q[1])

            # MH hands a scalar back as an integer when it accepts and as a float when
            # it rejects; neither may change the types the preparation was built for.
            scalar_def = @bugs begin
                x ~ Normal(0, 1)
                n ~ dpois(exp(x))
                y ~ dnorm(n, 1)
            end
            scalar_model = compile(scalar_def, (; y=2.0), (; x=0.0, n=1))
            scalar_gibbs = Gibbs(
                scalar_model,
                OrderedDict(
                    @varname(x) => (HMC(0.2, 5), adtype),
                    @varname(n) => StaticMH([Poisson(2)]),
                ),
            )
            scalar_lmodel = AbstractMCMC.LogDensityModel(scalar_model)
            rng = StableRNG(103)
            _, state = AbstractMCMC.step(rng, scalar_lmodel, scalar_gibbs)
            preps, n_values = Any[], Int[]
            for _ in 1:30
                _, state = AbstractMCMC.step(rng, scalar_lmodel, scalar_gibbs, state)
                push!(preps, state.gradient_models[x_block].prep)
                push!(n_values, state.evaluation_env.n)
            end
            @test all(prep -> prep === first(preps), preps)
            # Both outcomes occurred: n moved on some sweeps and kept its value on others.
            @test 1 < length(unique(n_values)) < length(n_values)
        end

        @testset "Finite discrete blocks use exact Gibbs updates" begin
            model_def = @bugs begin
                k ~ Bernoulli(0.5)
                y ~ Bernoulli(0.1 + 0.8 * k)
            end
            model = compile(model_def, (; y=1), (; k=0))
            gibbs = Gibbs(
                model, OrderedDict(@varname(k) => (HMC(0.1, 5), ADTypes.AutoForwardDiff()))
            )
            @test only(values(gibbs.sampler_map)) isa JuliaBUGS.EnumeratedSampler
        end
    end

    @testset "AdvancedMH samplers" begin
        model_def = @bugs begin
            α ~ Beta(2, 2)
            β ~ Normal(0, 1)
            for i in 1:N
                y[i] ~ Normal(α + β * x[i], 1)
            end
        end

        N = 20
        x_data = collect(range(-1, 1; length=N))
        y_data = 0.5 .+ 0.3 .* x_data .+ 0.1 .* randn(N)
        model = compile(model_def, (; N=N, x=x_data, y=y_data))

        # Use AdvancedMH samplers
        # For scalar parameters, we need to use StaticMH with vectorized proposal
        # to work with LogDensityProblems interface
        sampler_map = OrderedDict(
            @varname(α) => RWMH(1),
            @varname(β) => StaticMH([Normal(0, 0.1)]),  # Single scalar proposal
        )
        gibbs = Gibbs(model, sampler_map)

        rng = StableRNG(1234)
        chain = Base.invokelatest(
            sample, rng, model, gibbs, 1000; progress=false, chain_type=Chains
        )

        @test chain isa AbstractMCMC.AbstractChains
        @test size(chain, 1) == 1000
        @test size(chain, 2) == 3  # α, β and lp

        # Check bounds for α (should be in [0, 1])
        α_samples = vec(chain[:α].data)
        @test all(0 .<= α_samples .<= 1)
        # This is a short integration run, so only check a broad posterior range.
        @test mean(α_samples) > 0.2 && mean(α_samples) < 0.8
    end

    @testset "RWMH with scalar proposals" begin
        # Test that demonstrates how to use RWMH with scalar parameters
        model_def = @bugs begin
            μ ~ Normal(0, 10)
            σ ~ truncated(Normal(1, 1), 0, Inf)
            for i in 1:N
                y[i] ~ Normal(μ, σ)
            end
        end

        N = 10
        y_data = randn(N) .+ 2.0
        model = compile(model_def, (; N=N, y=y_data))

        sampler_map = OrderedDict(
            @varname(μ) => StaticMH([Normal(0, 0.5)]),  # Scalar proposal
            @varname(σ) => RWMH([Normal(0, 0.1)]),  # Random walk proposal
        )
        gibbs = Gibbs(model, sampler_map)

        rng = Random.MersenneTwister(123)
        chain = Base.invokelatest(
            sample, rng, model, gibbs, 200; progress=false, chain_type=Chains
        )

        @test chain isa AbstractMCMC.AbstractChains
        @test size(chain, 1) == 200
        @test size(chain, 2) == 3  # μ, σ and lp

        # Just check that samples are reasonable
        μ_samples = vec(chain[:μ].data)
        σ_samples = vec(chain[:σ].data)
        @test all(isfinite, μ_samples)
        @test all(isfinite, σ_samples)
        @test all(σ_samples .> 0)  # σ should be positive
    end

    @testset "HMC/NUTS posterior correctness" begin
        # Test that HMC within Gibbs produces correct posterior
        # Using a simple hierarchical model with known posterior properties

        model_def = @bugs begin
            # Hyperprior
            τ ~ Gamma(2, 1)  # shape=2, rate=1
            σ = 1 / sqrt(τ)

            # Overall mean
            μ ~ Normal(0, 10)

            # Group means
            for j in 1:J
                θ[j] ~ Normal(μ, σ)
            end

            # Observations - flatten to avoid nested arrays
            for i in 1:N
                y[i] ~ Normal(θ[group[i]], 1)
            end
        end

        # Generate synthetic data
        Random.seed!(123)
        J = 3
        n_per_group = [10, 12, 8]
        N = sum(n_per_group)
        true_μ = 2.0
        true_σ = 0.5
        true_θ = true_μ .+ randn(J) .* true_σ

        # Create group assignment and flatten data
        group = Int[]
        y_data = Float64[]
        for j in 1:J
            append!(group, fill(j, n_per_group[j]))
            append!(y_data, true_θ[j] .+ randn(n_per_group[j]))
        end

        model = compile(model_def, (; J=J, N=N, group=group, y=y_data))

        @testset "NUTS within Gibbs" begin
            sampler_map = OrderedDict(
                [@varname(μ), @varname(τ)] => (NUTS(0.65), ADTypes.AutoReverseDiff()),
                @varname(θ) => RWMH(J),
            )
            gibbs = Gibbs(model, sampler_map)

            # Initialize with reasonable values for better convergence
            init_params = (; μ=2.0, τ=4.0, θ=fill(2.0, J))
            model_init = initialize!(model, init_params)

            rng = Random.MersenneTwister(789)
            chain = Base.invokelatest(
                sample,
                rng,
                model_init,
                gibbs,
                5000;
                progress=false,
                chain_type=Chains,
                discard_initial=2000,
            )

            # Check convergence to true parameters
            μ_samples = vec(chain[:μ].data)
            τ_samples = vec(chain[:τ].data)
            σ_samples = 1 ./ sqrt.(τ_samples)

            # Posterior mean should be close to true values
            @test mean(μ_samples) ≈ true_μ atol = 1.0
            @test mean(σ_samples) ≈ true_σ atol = 1.0

            for j in 1:J
                θj_samples = vec(chain[Symbol("θ[$j]")].data)
                # Should be close to group means
                group_j_data = y_data[group .== j]
                @test mean(θj_samples) ≈ mean(group_j_data) atol = 1.0
            end
        end
    end

    @testset "State preservation behavior" begin
        # Test that HMC/NUTS states ARE preserved across Gibbs iterations
        # and updated when parameters change

        using AdvancedHMC: HMC

        model_def = @bugs begin
            α ~ Normal(0, 1)
            β ~ Normal(0, 1)
            γ ~ Normal(0, 1)
            for i in 1:N
                y[i] ~ Normal(α + β * x[i] + γ * x[i]^2, 1)
            end
        end

        N = 10
        x_data = randn(N)
        y_data = randn(N)
        model = compile(model_def, (; N=N, x=x_data, y=y_data))

        # Create a custom Gibbs state to inspect sub_states
        sampler_map = OrderedDict(
            @varname(α) => (HMC(0.01, 5), ADTypes.AutoReverseDiff()),
            @varname(β) => RWMH(1),
            @varname(γ) => (HMC(0.01, 5), ADTypes.AutoReverseDiff()),
        )
        gibbs = Gibbs(model, sampler_map)

        rng = Random.MersenneTwister(123)

        # Manually step through to inspect states
        logdensitymodel = AbstractMCMC.LogDensityModel(model)
        val, state = Base.invokelatest(AbstractMCMC.step, rng, logdensitymodel, gibbs)

        # Initial state should have empty sub_states
        @test isempty(state.sub_states)

        val, state = Base.invokelatest(
            AbstractMCMC.step, rng, logdensitymodel, gibbs, state
        )
        @test state.sub_states[[@varname(α)]].i == 1
        @test state.sub_states[[@varname(γ)]].i == 1

        for _ in 1:2
            val, state = Base.invokelatest(
                AbstractMCMC.step, rng, logdensitymodel, gibbs, state
            )
        end

        # After stepping, HMC samplers should have preserved states
        # Check that gradient-based samplers (α and γ) have preserved states
        @test haskey(state.sub_states, [@varname(α)])
        @test haskey(state.sub_states, [@varname(γ)])
        @test haskey(state.sub_states, [@varname(β)])

        # Verify that the sampler still works correctly
        chain = Base.invokelatest(sample, rng, model, gibbs, 100; progress=false)
        @test length(chain) == 100
    end
end
