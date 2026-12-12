# Tests for auto-marginalization of discrete finite variables
# This file is included from runtests.jl which provides all necessary imports

using JuliaBUGS: @bugs, compile, settrans, initialize!, getparams
using JuliaBUGS.Model:
    set_evaluation_mode,
    UseAutoMarginalization,
    UseGraph,
    UseGeneratedLogDensityFunction,
    evaluate_with_marginalization_values!!,
    forward_sample_generated_quantities!!

@testset "Auto-Marginalization" begin
    # HMM helper function for ground truth using forward algorithm
    function forward_algorithm_hmm(y, mu1, mu2, sigma, pi, trans)
        T = length(y)
        n_states = 2
        alpha = zeros(n_states, T)

        for s in 1:n_states
            mu_s = s == 1 ? mu1 : mu2
            alpha[s, 1] = log(pi[s]) + logpdf(Normal(mu_s, sigma), y[1])
        end

        for t in 2:T
            for s in 1:n_states
                mu_s = s == 1 ? mu1 : mu2
                log_trans_probs = [
                    alpha[s_prev, t - 1] + log(trans[s_prev, s]) for s_prev in 1:n_states
                ]
                alpha[s, t] =
                    LogExpFunctions.logsumexp(log_trans_probs) +
                    logpdf(Normal(mu_s, sigma), y[t])
            end
        end

        return LogExpFunctions.logsumexp(alpha[:, T])
    end

    @testset "Simple HMM with fixed parameters" begin
        # HMM with fixed emission parameters (no continuous parameters to estimate)
        hmm_fixed_def = @bugs begin
            mu[1] = 0.0
            mu[2] = 5.0
            sigma = 1.0

            trans[1, 1] = 0.7
            trans[1, 2] = 0.3
            trans[2, 1] = 0.4
            trans[2, 2] = 0.6

            pi[1] = 0.5
            pi[2] = 0.5

            z[1] ~ Categorical(pi[1:2])
            for t in 2:T
                p[t, 1] = trans[z[t - 1], 1]
                p[t, 2] = trans[z[t - 1], 2]
                z[t] ~ Categorical(p[t, :])
            end

            for t in 1:T
                y[t] ~ Normal(mu[z[t]], sigma)
            end
        end

        T = 2
        y_obs = [0.1, 4.9]
        data = (T=T, y=y_obs)

        model = compile(hmm_fixed_def, data)
        model = settrans(model, true)
        model = set_evaluation_mode(model, UseAutoMarginalization())

        # No continuous parameters, so empty array
        x_empty = Float64[]
        logp_marginalized = Base.invokelatest(LogDensityProblems.logdensity, model, x_empty)

        # Expected value computed via forward algorithm:
        # forward_algorithm_hmm([0.1, 4.9], 0.0, 5.0, 1.0, [0.5, 0.5], [0.7 0.3; 0.4 0.6])
        expected = forward_algorithm_hmm(
            y_obs, 0.0, 5.0, 1.0, [0.5, 0.5], [0.7 0.3; 0.4 0.6]
        )

        @test isapprox(logp_marginalized, expected; atol=1e-6)
    end

    @testset "HMM with continuous parameters" begin
        # HMM where emission means and variance are parameters to be estimated
        hmm_param_def = @bugs begin
            # Priors for emission parameters
            mu[1] ~ Normal(0, 10)
            mu[2] ~ Normal(5, 10)
            sigma ~ Exponential(1)

            # Fixed transition matrix
            trans[1, 1] = 0.7
            trans[1, 2] = 0.3
            trans[2, 1] = 0.4
            trans[2, 2] = 0.6

            # Initial state probabilities
            pi[1] = 0.5
            pi[2] = 0.5

            # Hidden states (discrete, to be marginalized)
            z[1] ~ Categorical(pi[1:2])
            for t in 2:T
                p[t, 1] = trans[z[t - 1], 1]
                p[t, 2] = trans[z[t - 1], 2]
                z[t] ~ Categorical(p[t, :])
            end

            # Observations
            for t in 1:T
                y[t] ~ Normal(mu[z[t]], sigma)
            end
        end

        @testset "T=$T" for T in [2, 3, 4, 5]
            y_obs = if T == 2
                [0.1, 4.9]
            elseif T == 3
                [0.1, 4.9, 5.1]
            elseif T == 4
                [0.1, 4.9, 5.1, -0.2]
            else  # T == 5
                [0.1, 4.9, 5.1, -0.2, 5.0]
            end

            data = (T=T, y=y_obs)

            model = compile(hmm_param_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Check dimension - should be 3 (sigma, mu[2], mu[1])
            @test LogDensityProblems.dimension(model) == 3

            # Test with specific continuous parameters
            # Order: sigma, mu[2], mu[1] (from sorted_parameters)
            test_params = [0.0, 5.0, 0.0]  # log(sigma)=0 -> sigma=1, mu[2]=5, mu[1]=0

            logp_marginalized = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params
            )

            # Compute expected value using forward algorithm
            pi_vals = [0.5, 0.5]
            trans_mat = [0.7 0.3; 0.4 0.6]
            logp_forward = forward_algorithm_hmm(y_obs, 0.0, 5.0, 1.0, pi_vals, trans_mat)

            # Add prior log probabilities
            prior_logp =
                logpdf(Normal(0, 10), 0.0) +
                logpdf(Normal(5, 10), 5.0) +
                logpdf(Exponential(1), 1.0)
            expected = logp_forward + prior_logp

            @test isapprox(logp_marginalized, expected; atol=1e-10)
        end
    end

    @testset "Marginalization mode consistency" begin
        # Test that UseAutoMarginalization correctly filters parameters
        hmm_def = @bugs begin
            mu[1] ~ Normal(0, 10)
            mu[2] ~ Normal(5, 10)
            sigma ~ Exponential(1)

            trans[1, 1] = 0.7
            trans[1, 2] = 0.3
            trans[2, 1] = 0.4
            trans[2, 2] = 0.6

            pi[1] = 0.5
            pi[2] = 0.5

            z[1] ~ Categorical(pi[1:2])
            for t in 2:T
                p[t, 1] = trans[z[t - 1], 1]
                p[t, 2] = trans[z[t - 1], 2]
                z[t] ~ Categorical(p[t, :])
            end

            for t in 1:T
                y[t] ~ Normal(mu[z[t]], sigma)
            end
        end

        T = 3
        data = (T=T, y=[0.1, 4.9, 5.1])

        # Create model in graph mode
        model_graph = compile(hmm_def, data)
        model_graph = settrans(model_graph, true)
        model_graph = set_evaluation_mode(model_graph, UseGraph())

        # Create model in marginalization mode
        model_marg = compile(hmm_def, data)
        model_marg = settrans(model_marg, true)
        model_marg = set_evaluation_mode(model_marg, UseAutoMarginalization())

        # Graph mode should include discrete parameters
        @test LogDensityProblems.dimension(model_graph) == 6  # z[1:3] + sigma + mu[2] + mu[1]

        # Marginalization mode should only include continuous parameters
        @test LogDensityProblems.dimension(model_marg) == 3  # sigma + mu[2] + mu[1]

        # Check that discrete finite variables are correctly identified
        mc = model_marg.marginalization_cache
        discrete_count = count(==(:discrete_finite), mc.node_types)
        @test discrete_count == 3  # z[1], z[2], z[3]
    end

    @testset "Gaussian Mixture Models" begin
        # Helper function for ground truth mixture likelihood
        function mixture_loglikelihood(y, weights, mus, sigmas)
            n = length(y)
            k = length(weights)
            logp_total = 0.0

            for i in 1:n
                # Log-sum-exp over components for each observation
                log_probs = zeros(k)
                for j in 1:k
                    log_probs[j] = log(weights[j]) + logpdf(Normal(mus[j], sigmas[j]), y[i])
                end
                logp_total += LogExpFunctions.logsumexp(log_probs)
            end

            return logp_total
        end

        @testset "Two-component mixture with fixed weights" begin
            # Simple mixture with fixed mixture weights
            mixture_fixed_def = @bugs begin
                # Fixed mixture weights
                w[1] = 0.3
                w[2] = 0.7

                # Component parameters
                mu[1] ~ Normal(-2, 5)
                mu[2] ~ Normal(2, 5)
                sigma[1] ~ Exponential(1)
                sigma[2] ~ Exponential(1)

                # Component assignments (discrete, to be marginalized)
                for i in 1:N
                    z[i] ~ Categorical(w[1:2])
                    y[i] ~ Normal(mu[z[i]], sigma[z[i]])
                end
            end

            N = 4
            y_obs = [-1.5, 2.3, -2.1, 1.8]
            data = (N=N, y=y_obs)

            model = compile(mixture_fixed_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Should have 4 continuous parameters: sigma[1], sigma[2], mu[2], mu[1]
            @test LogDensityProblems.dimension(model) == 4

            # Test with specific parameters
            # Order: log(sigma[1]), log(sigma[2]), mu[2], mu[1]
            test_params = [0.0, 0.0, 2.0, -2.0]  # sigmas=1, mu[2]=2, mu[1]=-2

            logp_marginalized = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params
            )

            # Compute expected value
            weights = [0.3, 0.7]
            mus = [-2.0, 2.0]
            sigmas = [1.0, 1.0]

            logp_likelihood = mixture_loglikelihood(y_obs, weights, mus, sigmas)
            prior_logp =
                logpdf(Normal(-2, 5), -2.0) +
                logpdf(Normal(2, 5), 2.0) +
                logpdf(Exponential(1), 1.0) +
                logpdf(Exponential(1), 1.0)
            expected = logp_likelihood + prior_logp

            @test isapprox(logp_marginalized, expected; atol=1e-10)
        end

        @testset "Three-component mixture with fixed weights" begin
            # Extend to 3 components with exact verification
            mixture_3comp_def = @bugs begin
                # Fixed mixture weights
                w[1] = 0.2
                w[2] = 0.5
                w[3] = 0.3

                # Component parameters
                mu[1] ~ Normal(-3, 5)
                mu[2] ~ Normal(0, 5)
                mu[3] ~ Normal(3, 5)
                for k in 1:3
                    sigma[k] ~ Exponential(1)
                end

                # Component assignments
                for i in 1:N
                    z[i] ~ Categorical(w[1:3])
                    y[i] ~ Normal(mu[z[i]], sigma[z[i]])
                end
            end

            N = 3
            y_obs = [-2.5, 0.5, 3.2]
            data = (N=N, y=y_obs)

            model = compile(mixture_3comp_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Should have 6 continuous parameters: 3 sigmas + 3 mus
            @test LogDensityProblems.dimension(model) == 6

            # Test with specific parameters
            test_params = [0.0, 0.0, 0.0, 3.0, 0.0, -3.0]
            # log(sigmas)=0 -> all sigmas=1, mu[3]=3, mu[2]=0, mu[1]=-3

            logp_marginalized = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params
            )

            # Compute expected value
            weights = [0.2, 0.5, 0.3]
            mus = [-3.0, 0.0, 3.0]
            sigmas = [1.0, 1.0, 1.0]

            logp_likelihood = mixture_loglikelihood(y_obs, weights, mus, sigmas)
            prior_logp = sum([
                logpdf(Normal(-3, 5), -3.0),
                logpdf(Normal(0, 5), 0.0),
                logpdf(Normal(3, 5), 3.0),
                logpdf(Exponential(1), 1.0),
                logpdf(Exponential(1), 1.0),
                logpdf(Exponential(1), 1.0),
            ])
            expected = logp_likelihood + prior_logp

            @test isapprox(logp_marginalized, expected; atol=1e-10)
        end

        @testset "Label invariance" begin
            # Verify that permuting component labels doesn't change log-density
            # when weights are equal
            mixture_sym_def = @bugs begin
                w[1] = 0.5
                w[2] = 0.5

                mu[1] ~ Normal(0, 10)
                mu[2] ~ Normal(0, 10)
                sigma[1] ~ Exponential(1)
                sigma[2] ~ Exponential(1)

                for i in 1:N
                    z[i] ~ Categorical(w[1:2])
                    y[i] ~ Normal(mu[z[i]], sigma[z[i]])
                end
            end

            N = 4
            y_obs = [1.0, 2.0, -1.0, 3.0]
            data = (N=N, y=y_obs)

            model = compile(mixture_sym_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Test with original ordering
            # Order: log(sigma[1]), log(sigma[2]), mu[2], mu[1]
            params1 = [-0.5, 0.0, 3.0, 1.0]  # sigma[1]=exp(-0.5), sigma[2]=1, mu[2]=3, mu[1]=1
            logp1 = Base.invokelatest(LogDensityProblems.logdensity, model, params1)

            # Test with swapped components (swap mu and sigma values)
            params2 = [0.0, -0.5, 1.0, 3.0]  # sigma[1]=1, sigma[2]=exp(-0.5), mu[2]=1, mu[1]=3
            logp2 = Base.invokelatest(LogDensityProblems.logdensity, model, params2)

            # The log probabilities should be equal due to symmetry
            # (swapping components 1 and 2 completely with equal weights)
            @test isapprox(logp1, logp2; atol=1e-10)
        end

        @testset "Partial observation of z" begin
            # Some z[i] are observed, others are marginalized
            mixture_partial_def = @bugs begin
                w[1] = 0.3
                w[2] = 0.7

                mu[1] ~ Normal(-2, 5)
                mu[2] ~ Normal(2, 5)
                sigma ~ Exponential(1)  # Shared sigma

                for i in 1:N
                    z[i] ~ Categorical(w[1:2])
                    y[i] ~ Normal(mu[z[i]], sigma)
                end
            end

            N = 4
            # Observe z[1] and z[3], marginalize z[2] and z[4]
            data = (N=N, y=[1.0, 2.0, -1.0, 3.0], z=[2, missing, 1, missing])

            model = compile(mixture_partial_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Should have 3 continuous parameters: sigma, mu[2], mu[1]
            # z[2] and z[4] are marginalized out
            @test LogDensityProblems.dimension(model) == 3

            # Test evaluation
            test_params = [0.0, 2.0, -2.0]  # log(sigma)=0->sigma=1, mu[2]=2, mu[1]=-2
            logp = Base.invokelatest(LogDensityProblems.logdensity, model, test_params)

            # Verify it's finite and reasonable
            @test isfinite(logp)
            @test logp < 0

            # Manually compute expected for observed components
            # z[1]=2 -> y[1]=1.0 comes from mu[2]=2
            # z[3]=1 -> y[3]=-1.0 comes from mu[1]=-2
            # z[2] and z[4] are marginalized
            sigma_val = 1.0
            mu_vals = [-2.0, 2.0]
            weights = [0.3, 0.7]

            # Observed parts
            logp_obs = (
                log(weights[2]) +
                logpdf(Normal(mu_vals[2], sigma_val), 1.0) +  # z[1]=2, y[1]=1.0
                log(weights[1]) +
                logpdf(Normal(mu_vals[1], sigma_val), -1.0)   # z[3]=1, y[3]=-1.0
            )

            # Marginalized parts for y[2]=2.0 and y[4]=3.0
            logp_marg2 = LogExpFunctions.logsumexp([
                log(weights[1]) + logpdf(Normal(mu_vals[1], sigma_val), 2.0),
                log(weights[2]) + logpdf(Normal(mu_vals[2], sigma_val), 2.0),
            ])
            logp_marg4 = LogExpFunctions.logsumexp([
                log(weights[1]) + logpdf(Normal(mu_vals[1], sigma_val), 3.0),
                log(weights[2]) + logpdf(Normal(mu_vals[2], sigma_val), 3.0),
            ])

            logp_likelihood = logp_obs + logp_marg2 + logp_marg4
            prior_logp = (
                logpdf(Normal(-2, 5), -2.0) +
                logpdf(Normal(2, 5), 2.0) +
                logpdf(Exponential(1), 1.0)
            )
            expected = logp_likelihood + prior_logp

            @test isapprox(logp, expected; atol=1e-10)
        end

        @testset "Mixture with Dirichlet prior on weights" begin
            # More realistic mixture with learned weights
            mixture_dirichlet_def = @bugs begin
                # Mixture weights with Dirichlet prior
                alpha[1] = 1.0
                alpha[2] = 1.0
                alpha[3] = 1.0
                w[1:3] ~ ddirich(alpha[1:3])

                # Component parameters
                for k in 1:3
                    mu[k] ~ Normal(0, 10)
                    sigma[k] ~ Exponential(1)
                end

                # Component assignments
                for i in 1:N
                    z[i] ~ Categorical(w[1:3])
                    y[i] ~ Normal(mu[z[i]], sigma[z[i]])
                end
            end

            N = 5
            y_obs = [-3.0, 0.1, 2.9, -2.8, 3.1]
            data = (N=N, y=y_obs)

            model = compile(mixture_dirichlet_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Should have 8 continuous parameters:
            # 3 sigmas + 3 mus + 2 transformed weight components (3-1 due to simplex constraint)
            @test LogDensityProblems.dimension(model) == 8

            # Test with specific parameters
            # Simplex transform for weights [0.2, 0.3, 0.5]
            # Using stick-breaking: w1=0.2, w2=0.3, w3=0.5
            # This requires specific transformed values
            w_target = [0.2, 0.3, 0.5]
            # For Dirichlet, use log-ratio transform
            log_ratios = [log(w_target[1] / w_target[3]), log(w_target[2] / w_target[3])]

            test_params = [
                0.0,
                0.0,
                0.0,  # log(sigmas) = 0 -> all sigmas = 1
                3.0,
                0.0,
                -3.0,  # mu[3]=3, mu[2]=0, mu[1]=-3
                log_ratios[1],
                log_ratios[2],  # transformed weights
            ]

            logp_marginalized = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params
            )

            # Verify it's finite and reasonable
            @test isfinite(logp_marginalized)
            @test logp_marginalized < 0  # Should be negative for realistic parameters
        end

        @testset "Hierarchical mixture model" begin
            # Mixture with hierarchical structure on component means
            hierarchical_mixture_def = @bugs begin
                # Hyperpriors
                mu_global ~ Normal(0, 10)
                tau_global ~ Exponential(1)

                # Mixture weights
                w[1] = 0.5
                w[2] = 0.5

                # Component-specific parameters with hierarchical prior
                for k in 1:2
                    mu[k] ~ Normal(mu_global, tau_global)
                    sigma[k] ~ Exponential(1)
                end

                # Data generation
                for i in 1:N
                    z[i] ~ Categorical(w[1:2])
                    y[i] ~ Normal(mu[z[i]], sigma[z[i]])
                end
            end

            N = 6
            y_obs = [1.0, 1.2, 4.8, 5.1, 0.9, 5.0]
            data = (N=N, y=y_obs)

            model = compile(hierarchical_mixture_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            # Should have 6 continuous parameters:
            # mu_global, tau_global, 2 sigmas, 2 mus
            @test LogDensityProblems.dimension(model) == 6

            # Test evaluation with multiple parameter sets
            # Test 1: Parameters that should give reasonable likelihood
            test_params = [3.0, 0.0, 0.0, 0.0, 5.0, 1.0]
            # mu_global=3, log(tau_global)=0->tau=1, log(sigmas)=0->sigmas=1, mu[2]=5, mu[1]=1

            logp_marginalized = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params
            )

            # Verify the result is finite and reasonable
            @test isfinite(logp_marginalized)
            @test logp_marginalized < 0  # Log probability should be negative

            # Test 2: Different parameters - should give different likelihood
            test_params2 = [2.5, -0.5, -0.5, 0.2, 4.5, 0.5]
            logp_marginalized2 = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params2
            )

            @test isfinite(logp_marginalized2)
            @test logp_marginalized2 != logp_marginalized  # Different params should give different results

            # Test 3: Verify multiple evaluations are consistent
            logp_repeat = Base.invokelatest(
                LogDensityProblems.logdensity, model, test_params
            )
            @test logp_repeat == logp_marginalized  # Same params should give same result
        end
    end

    @testset "Edge cases" begin
        @testset "Multivariate discrete variables" begin
            multinomial_def = @bugs begin
                mu ~ dnorm(0, 1)
                c[1:3] ~ dmulti(p[1:3], 1)
                y ~ dnorm(mu + c[1], 1)
            end
            p = [0.2, 0.3, 0.5]
            y = 1.75

            latent = set_evaluation_mode(
                settrans(compile(multinomial_def, (; p, y)), true), UseAutoMarginalization()
            )
            @test latent.evaluation_mode isa UseAutoMarginalization
            @test LogDensityProblems.dimension(latent) == 1
            for mu in (-1.0, 0.25, 2.0)
                likelihood =
                    p[1] * pdf(Normal(mu + 1, 1), y) + (1 - p[1]) * pdf(Normal(mu, 1), y)
                @test LogDensityProblems.logdensity(latent, [mu]) ≈
                    logpdf(Normal(), mu) + log(likelihood)
            end

            # Count ordered pairs of categorical draws: distinct categories contribute twice.
            two_trials = @bugs begin
                c[1:3] ~ dmulti(p[1:3], 2)
                y ~ dnorm(2 * c[1] - c[2], 1)
            end
            model = set_evaluation_mode(
                settrans(compile(two_trials, (; p, y)), true), UseAutoMarginalization()
            )
            mass = Dict{NTuple{3,Int},Float64}()
            for i in 1:3, j in 1:3
                c = ntuple(k -> (i == k) + (j == k), 3)
                mass[c] = get(mass, c, 0.0) + p[i] * p[j] * pdf(Normal(2c[1] - c[2], 1), y)
            end
            @test LogDensityProblems.logdensity(model, Float64[]) ≈ log(sum(values(mass)))
            rng = StableRNG(74)
            draws = [
                Tuple(forward_sample_generated_quantities!!(rng, model).c) for _ in 1:3000
            ]
            @test all(c -> haskey(mass, c), draws)
            for (c, w) in mass
                @test count(==(c), draws) / length(draws) ≈ w / sum(values(mass)) atol =
                    0.03
            end

            @model function two_category_counts((; c, y), n, probs)
                c[1:2] ~ Multinomial(n, probs)
                y ~ Normal(c[1], 1)
            end
            n, obs = 300, 123.25
            latent = set_evaluation_mode(
                two_category_counts((; y=obs), n, [0.4, 0.6]), UseAutoMarginalization()
            )
            @test latent.evaluation_mode isa UseAutoMarginalization
            bin = Binomial(n, 0.4)
            @test LogDensityProblems.logdensity(latent, Float64[]) ≈
                log(sum(pdf(bin, i) * pdf(Normal(i, 1), obs) for i in 0:n))
            observed = set_evaluation_mode(
                two_category_counts((; c=[118, n - 118], y=obs), n, [0.4, 0.6]),
                UseAutoMarginalization(),
            )
            @test observed.evaluation_mode isa UseAutoMarginalization
            @test LogDensityProblems.logdensity(observed, Float64[]) ≈
                logpdf(bin, 118) + logpdf(Normal(118, 1), obs)

            # Degenerate supports: n = 0 trials and K = 1 category.
            @test JuliaBUGS.Model._enumerate_discrete_values(Multinomial(0, [0.3, 0.7])) ==
                [[0, 0]]
            @test JuliaBUGS.Model._enumerate_discrete_values(Multinomial(3, [1.0])) == [[3]]

            # Coupled multinomial chain exercises frontier cache hits with vector keys.
            chain_def = @bugs begin
                c[1, 1:2] ~ dmulti(p0[1:2], 1)
                p1[1] = 0.7 * c[1, 1] + 0.2 * c[1, 2]
                p1[2] = 1 - p1[1]
                c[2, 1:2] ~ dmulti(p1[1:2], 1)
                y[1] ~ dnorm(c[1, 1], 1)
                y[2] ~ dnorm(c[2, 1], 1)
            end
            p0, cy = [0.4, 0.6], [0.8, 0.1]
            chain_model = set_evaluation_mode(
                settrans(compile(chain_def, (; p0, y=cy)), true), UseAutoMarginalization()
            )
            trans = [0.7 0.3; 0.2 0.8]
            chain_total = sum(
                p0[i] *
                pdf(Normal(i == 1, 1), cy[1]) *
                trans[i, j] *
                pdf(Normal(j == 1, 1), cy[2]) for i in 1:2, j in 1:2
            )
            @test LogDensityProblems.logdensity(chain_model, Float64[]) ≈ log(chain_total)

            # Learned probabilities: AD differentiates through logpdf(::Multinomial, val).
            dirichlet_multi_def = @bugs begin
                w[1:3] ~ ddirich(alpha[1:3])
                c[1:3] ~ dmulti(w[1:3], 2)
                y ~ dnorm(c[1] - c[2], 1)
            end
            dm_model = set_evaluation_mode(
                settrans(compile(dirichlet_multi_def, (; alpha=ones(3), y=1.2)), true),
                UseAutoMarginalization(),
            )
            x = [0.3, -0.4]
            lp, grad = LogDensityProblems.logdensity_and_gradient(
                JuliaBUGS.BUGSModelWithGradient(dm_model, AutoForwardDiff()), x
            )
            @test isfinite(lp)
            for j in eachindex(x)
                δ = zeros(length(x))
                δ[j] = 1e-6
                fd =
                    (
                        LogDensityProblems.logdensity(dm_model, x + δ) -
                        LogDensityProblems.logdensity(dm_model, x - δ)
                    ) / 2e-6
                @test grad[j] ≈ fd atol = 1e-5
            end

            # Other multivariate discrete latents still warn and fall back to UseGraph.
            @model function dirichlet_multinomial_model((; c, y), alpha)
                c[1:3] ~ DirichletMultinomial(2, alpha)
                y ~ Normal(c[1], 1)
            end
            dm_fallback = @test_logs(
                (:warn, r"falling back to UseGraph mode"),
                set_evaluation_mode(
                    dirichlet_multinomial_model((; y=0.5), [1.0, 2.0, 3.0]),
                    UseAutoMarginalization(),
                ),
            )
            @test dm_fallback.evaluation_mode isa UseGraph
            dm_observed = set_evaluation_mode(
                dirichlet_multinomial_model((; c=[1, 0, 1], y=0.5), [1.0, 2.0, 3.0]),
                UseAutoMarginalization(),
            )
            @test dm_observed.evaluation_mode isa UseAutoMarginalization
        end

        @testset "Model with no discrete finite variables" begin
            # Simple continuous model - marginalization should work but do nothing special
            continuous_def = @bugs begin
                mu ~ Normal(0, 10)
                sigma ~ Exponential(1)
                for i in 1:N
                    y[i] ~ Normal(mu, sigma)
                end
            end

            N = 3
            data = (N=N, y=[1.0, 2.0, 3.0])

            model = compile(continuous_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            @test LogDensityProblems.dimension(model) == 2  # mu, sigma

            # Should work normally
            test_params = [2.0, 0.0]  # mu=2, log(sigma)=0 -> sigma=1
            logp = Base.invokelatest(LogDensityProblems.logdensity, model, test_params)
            @test isfinite(logp)
        end

        @testset "Model with observed discrete variables" begin
            # Discrete variables that are observed should not be marginalized
            observed_discrete_def = @bugs begin
                p ~ Beta(1, 1)
                for i in 1:N
                    x[i] ~ Bernoulli(p)
                end
            end

            N = 5
            data = (N=N, x=[1, 0, 1, 1, 0])

            model = compile(observed_discrete_def, data)
            model = settrans(model, true)
            model = set_evaluation_mode(model, UseAutoMarginalization())

            @test LogDensityProblems.dimension(model) == 1  # Only p

            # Test evaluation
            test_params = [0.0]  # logit(p) = 0 -> p = 0.5
            logp = Base.invokelatest(LogDensityProblems.logdensity, model, test_params)

            # Expected in transformed space:
            # - Beta(1,1) prior at p=0.5: log(1) = 0
            # - Likelihood: 3 successes and 2 failures with p=0.5: 5*log(0.5)
            # - Log Jacobian for logit transform at p=0.5: log(p*(1-p)) = log(0.25)
            p_val = 0.5
            expected =
                logpdf(Beta(1, 1), p_val) +
                3 * log(p_val) +
                2 * log(1 - p_val) +
                log(p_val * (1 - p_val))  # Jacobian
            @test isapprox(logp, expected; atol=1e-10)
        end
    end

    @testset "Gradient vs finite differences (GMM)" begin
        # Two-component mixture with fixed weights; params: mu[1:2], sigma[1:2]
        mixture_def = @bugs begin
            w[1] = 0.3
            w[2] = 0.7
            mu[1] ~ Normal(-2, 5)
            mu[2] ~ Normal(2, 5)
            sigma[1] ~ Exponential(1)
            sigma[2] ~ Exponential(1)
            for i in 1:N
                z[i] ~ Categorical(w[1:2])
                y[i] ~ Normal(mu[z[i]], sigma[z[i]])
            end
        end

        N = 6
        y = [-1.8, -2.2, 1.9, 2.1, -1.5, 2.4]
        data = (N=N, y=y)
        model = compile(mixture_def, data)
        model = settrans(model, true)
        model = set_evaluation_mode(model, UseAutoMarginalization())

        # Initialize model and extract parameter vector
        initialize!(model, (; mu=[-2.0, 2.0], sigma=[1.1, 0.9]))
        θ = getparams(model)

        # AD gradient via ForwardDiff
        ad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
        val_ad, grad_ad = Base.invokelatest(
            LogDensityProblems.logdensity_and_gradient, ad_model, θ
        )

        # Central finite differences
        function f(θ)
            Base.invokelatest(LogDensityProblems.logdensity, model, θ)
        end
        ϵ = 1e-6
        grad_fd = similar(θ)
        for i in eachindex(θ)
            e = zeros(length(θ))
            e[i] = 1.0
            fp = f(θ .+ ϵ .* e)
            fm = f(θ .- ϵ .* e)
            grad_fd[i] = (fp - fm) / (2ϵ)
        end

        rel_err = maximum(abs.(grad_ad .- grad_fd) ./ (abs.(grad_fd) .+ 1e-8))
        @test isfinite(val_ad)
        @test rel_err < 5e-5
    end

    @testset "Continuous support depends on a marginalized latent" begin
        model_def = @bugs begin
            x ~ Categorical(p[1:2])
            a ~ Uniform(lo[x], hi[x])
            shifted = 2a
            y ~ Normal(shifted, 1)
        end
        data = (p=[0.5, 0.5], lo=[0.0, 2.0], hi=[1.0, 5.0], y=1.5)
        model = set_evaluation_mode(compile(model_def, data), UseAutoMarginalization())
        # Enumerate joint densities in model space, then change variables once per branch.
        branches = [
            settrans(
                set_evaluation_mode(compile(model_def, merge(data, (x=k,))), UseGraph()),
                false,
            ) for k in 1:2
        ]
        function branch_terms(theta)
            return map(1:2) do k
                dist = Uniform(data.lo[k], data.hi[k])
                a, logjac = Bijectors.with_logabsdet_jacobian(
                    Bijectors.inverse(Bijectors.bijector(dist)), theta
                )
                return Base.invokelatest(LogDensityProblems.logdensity, branches[k], [a]) +
                       logjac
            end
        end
        for theta in (-1.0, 0.3, 2.0)
            expected = LogExpFunctions.logsumexp(branch_terms(theta))
            actual = Base.invokelatest(LogDensityProblems.logdensity, model, [theta])
            @test actual ≈ expected
            ad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
            value, grad = Base.invokelatest(
                LogDensityProblems.logdensity_and_gradient, ad_model, [theta]
            )
            eps = 1e-5
            finite_difference =
                (
                    LogExpFunctions.logsumexp(branch_terms(theta + eps)) -
                    LogExpFunctions.logsumexp(branch_terms(theta - eps))
                ) / (2eps)
            @test value ≈ expected
            @test grad[1] ≈ finite_difference atol = 1e-7
        end

        #! format: off
        JuliaBUGS.@model function support_model((; x, a, y), p, lo, hi)
            x ~ Categorical(p[1:2])
            a ~ Uniform(lo[x], hi[x])
            shifted = 2a
            y ~ Normal(shifted, 1)
        end
        #! format: on
        macro_model = set_evaluation_mode(
            support_model((y=data.y,), data.p, data.lo, data.hi), UseAutoMarginalization()
        )
        @test Base.invokelatest(LogDensityProblems.logdensity, macro_model, [0.3]) ≈
            LogExpFunctions.logsumexp(branch_terms(0.3))

        permuted_data = merge(
            data, (p=reverse(data.p), lo=reverse(data.lo), hi=reverse(data.hi))
        )
        permuted = set_evaluation_mode(
            compile(model_def, permuted_data), UseAutoMarginalization()
        )
        @test Base.invokelatest(LogDensityProblems.logdensity, permuted, [0.3]) ≈
            Base.invokelatest(LogDensityProblems.logdensity, model, [0.3])

        # The same frontier is used when recovering latents. Their continuous children
        # must be reconstructed in the sampled branch, without changing linked parameters.
        theta = 0.3
        terms = branch_terms(theta)
        expected = exp.(terms .- LogExpFunctions.logsumexp(terms))
        env, _ = Base.invokelatest(AbstractPPL.evaluate!!, model, [theta])
        rng = StableRNG(569)
        counts = zeros(Int, 2)
        for _ in 1:4000
            recovered = Base.invokelatest(
                forward_sample_generated_quantities!!, rng, model, env
            )
            counts[Int(recovered.x)] += 1
            @test getparams(model, recovered) ≈ [theta]
        end
        @test counts ./ sum(counts) ≈ expected atol = 0.025
    end

    @testset "Transitive support dependencies and identity transforms" begin
        model_def = @bugs begin
            x ~ Categorical(p[1:2])
            a ~ Uniform(lo[x], hi[x])
            lower = 2a
            b ~ Uniform(lower, lower + 1)
            y ~ Normal(b, 1)
        end
        data = (p=[0.4, 0.6], lo=[0.0, 2.0], hi=[1.0, 5.0], y=1.5)
        model = set_evaluation_mode(compile(model_def, data), UseAutoMarginalization())
        theta = [0.3, -0.7]
        terms = map(1:2) do k
            da = Uniform(data.lo[k], data.hi[k])
            a, ja = Bijectors.with_logabsdet_jacobian(
                Bijectors.inverse(Bijectors.bijector(da)), theta[1]
            )
            db = Uniform(2a, 2a + 1)
            b, jb = Bijectors.with_logabsdet_jacobian(
                Bijectors.inverse(Bijectors.bijector(db)), theta[2]
            )
            branch = settrans(
                set_evaluation_mode(compile(model_def, merge(data, (x=k,))), UseGraph()),
                false,
            )
            return Base.invokelatest(LogDensityProblems.logdensity, branch, [a, b]) +
                   ja +
                   jb
        end
        @test Base.invokelatest(LogDensityProblems.logdensity, model, theta) ≈
            LogExpFunctions.logsumexp(terms)

        identity_def = @bugs begin
            x ~ Categorical(p[1:2])
            a ~ Normal(mu[x], 1)
            y ~ Normal(a, 1)
        end
        identity_model = set_evaluation_mode(
            compile(identity_def, (p=[0.4, 0.6], mu=[0.0, 2.0], y=1.5)),
            UseAutoMarginalization(),
        )
        gd = identity_model.graph_evaluation_data
        x_idx = findfirst(==(@varname(x)), gd.sorted_nodes)
        y_idx = findfirst(==(@varname(y)), gd.sorted_nodes)
        # A fixed linked Normal parameter has an identity transform, so its value no
        # longer depends on x. Keep the existing compact frontier for this common case.
        @test x_idx ∉ identity_model.marginalization_cache.minimal_cache_keys[y_idx]
        expected =
            LogExpFunctions.logsumexp([
                log([0.4, 0.6][k]) + logpdf(Normal([0.0, 2.0][k], 1), 0.3) for k in 1:2
            ]) + logpdf(Normal(0.3, 1), 1.5)
        @test Base.invokelatest(LogDensityProblems.logdensity, identity_model, [0.3]) ≈
            expected
    end

    @testset "Log prior/likelihood split and tempering" begin
        simple_def = @bugs begin
            mu ~ Normal(0, 1)
            z ~ Categorical(w[1:K])
            y ~ Normal(mu + delta[z], sigma)
        end

        data = (K=2, w=[0.3, 0.7], delta=[0.0, 2.0], sigma=1.0, y=1.5)

        model = compile(simple_def, data)
        model = settrans(model, true)
        model = set_evaluation_mode(model, UseAutoMarginalization())

        θ = [0.0]  # mu in transformed space (identity bijector)
        _, stats = evaluate_with_marginalization_values!!(model, θ; temperature=0.4)

        expected_logprior = logpdf(Normal(0, 1), 0.0)
        log_weighted = [
            log(data.w[i]) + logpdf(Normal(0.0 + data.delta[i], data.sigma), data.y) for
            i in 1:(data.K)
        ]
        expected_loglik = LogExpFunctions.logsumexp(log_weighted)

        @test isapprox(stats.logprior, expected_logprior; atol=1e-10)
        @test isapprox(stats.loglikelihood, expected_loglik; atol=1e-10)
        @test isapprox(
            stats.tempered_logjoint, expected_logprior + 0.4 * expected_loglik; atol=1e-10
        )

        ad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
        val, grad = Base.invokelatest(
            LogDensityProblems.logdensity_and_gradient, ad_model, θ
        )
        @test isapprox(val, expected_logprior + expected_loglik; atol=1e-10)
        function f_scalar(mu_val)
            Base.invokelatest(LogDensityProblems.logdensity, model, [mu_val])
        end
        ϵ = 1e-6
        fd_grad = (f_scalar(θ[1] + ϵ) - f_scalar(θ[1] - ϵ)) / (2ϵ)
        @test isapprox(grad[1], fd_grad; atol=1e-6)
    end

    @testset "Efficiency smoke: AutoMarg+NUTS vs Graph+AdvancedMH" begin
        # Minimal smoke test to ensure both pipelines run (not a benchmark)
        mixture_def = @bugs begin
            w[1] = 0.3
            w[2] = 0.7
            mu[1] ~ Normal(-2, 5)
            mu[2] ~ Normal(2, 5)
            sigma[1] ~ Exponential(1)
            sigma[2] ~ Exponential(1)
            for i in 1:N
                z[i] ~ Categorical(w[1:2])
                y[i] ~ Normal(mu[z[i]], sigma[z[i]])
            end
        end

        # Use StableRNG for reproducible test data
        rng = StableRNG(42)
        y_data = vcat(rand(rng, Normal(-2, 1), 50), rand(rng, Normal(2, 1), 50))
        data = (N=100, y=y_data)

        # Graph model with continuous MH and exact finite-discrete Gibbs updates.
        model_graph = (m -> (m -> set_evaluation_mode(m, UseGraph()))(settrans(m, true)))(
            compile(mixture_def, data)
        )
        sampler_map = OrderedDict(
            [@varname(mu), @varname(sigma)] => RWMH(4),
            @varname(z) => JuliaBUGS.EnumeratedSampler(),
        )
        gibbs = JuliaBUGS.Gibbs(model_graph, sampler_map)
        chn_graph = AbstractMCMC.sample(
            rng, model_graph, gibbs, 10; progress=false, chain_type=MCMCChains.Chains
        )
        @test length(chn_graph) == 10

        # Auto-marginalized model with small-step NUTS
        model_marg = (
            m -> (m -> set_evaluation_mode(m, UseAutoMarginalization()))(settrans(m, true))
        )(
            compile(mixture_def, data)
        )
        @test LogDensityProblems.dimension(model_marg) <
            LogDensityProblems.dimension(model_graph)

        # Run gradient-based sampling (NUTS) on the auto-marginalized AD-wrapped model
        ad_model = JuliaBUGS.BUGSModelWithGradient(model_marg, AutoForwardDiff())
        D = LogDensityProblems.dimension(model_marg)
        # Initialize near true values for faster convergence
        initialize!(model_marg, (; mu=[-2.0, 2.0], sigma=[1.0, 1.0]))
        θ0 = getparams(model_marg)

        # Short NUTS run with minimal adaptation
        samps = AbstractMCMC.sample(
            rng,
            ad_model,
            NUTS(0.65),
            50;
            progress=false,
            n_adapts=20,
            initial_params=θ0,
            discard_initial=20,
        )
        # Ensure sampling executed without errors and samples are reasonable
        @test !isnothing(samps)
        @test length(samps) == 50

        # Verify samples are in reasonable range (not diverged to infinity)
        for d in samps
            @test isfinite(d.stats.lp)
            for (vn, value) in pairs(d.params)
                @test all(isfinite, value)
            end
        end
    end

    @testset "ReverseDiff gradient compatibility" begin
        # Verify auto-marginalization works with ReverseDiff backend
        mixture_def = @bugs begin
            w[1] = 0.4
            w[2] = 0.6
            mu[1] ~ Normal(-1, 3)
            mu[2] ~ Normal(1, 3)
            sigma ~ Exponential(1)
            for i in 1:N
                z[i] ~ Categorical(w[1:2])
                y[i] ~ Normal(mu[z[i]], sigma)
            end
        end

        data = (N=5, y=[-0.8, 1.2, -1.1, 0.9, 1.5])
        model = compile(mixture_def, data)
        model = settrans(model, true)
        model = set_evaluation_mode(model, UseAutoMarginalization())

        initialize!(model, (; mu=[-1.0, 1.0], sigma=[1.0]))
        θ = getparams(model)

        # ReverseDiff gradient
        ad_model_rd = JuliaBUGS.BUGSModelWithGradient(model, AutoReverseDiff())
        val_rd, grad_rd = Base.invokelatest(
            LogDensityProblems.logdensity_and_gradient, ad_model_rd, θ
        )

        # ForwardDiff gradient for comparison
        ad_model_fd = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
        val_fd, grad_fd = Base.invokelatest(
            LogDensityProblems.logdensity_and_gradient, ad_model_fd, θ
        )

        # Both should give same results
        @test isapprox(val_rd, val_fd; atol=1e-10)
        @test isapprox(grad_rd, grad_fd; atol=1e-8)
    end

    @testset "generated quantities are excluded from the marginalized target" begin
        # A generated quantity has no observed descendants, so its factor
        # integrates/sums to one and the whole generated-quantity block factors out of
        # p(θ, y). The marginalization must skip it: not read it from the parameter
        # vector (it has no slot there) and not marginalize it.

        @testset "no discrete latents: all three modes agree" begin
            # Regression: marginalization used to throw `KeyError: z` on a continuous
            # generated quantity, because the marginalization order included it but the
            # parameter offsets (built over model parameters) did not.
            model_def = @bugs begin
                mu ~ Normal(0, 1)
                y ~ Normal(mu, 1)
                z ~ Normal(mu, 1)        # continuous generated quantity
            end
            model = settrans(compile(model_def, (; y=0.5)), true)
            m_graph = set_evaluation_mode(model, UseGraph())
            m_gen = set_evaluation_mode(model, UseGeneratedLogDensityFunction())
            m_marg = set_evaluation_mode(model, UseAutoMarginalization())

            @test LogDensityProblems.dimension(m_marg) ==
                LogDensityProblems.dimension(m_graph)

            # Compare at matched parameter values (flatten in each model's own order).
            env, _ = Base.invokelatest(AbstractPPL.evaluate!!, StableRNG(1), model)
            lp_graph = Base.invokelatest(
                LogDensityProblems.logdensity, m_graph, getparams(m_graph, env)
            )
            lp_gen = Base.invokelatest(
                LogDensityProblems.logdensity, m_gen, getparams(m_gen, env)
            )
            lp_marg = Base.invokelatest(
                LogDensityProblems.logdensity, m_marg, getparams(m_marg, env)
            )
            @test isapprox(lp_graph, lp_marg; atol=1e-10)
            @test isapprox(lp_gen, lp_marg; atol=1e-10)
        end

        @testset "discrete latent + GQ: marginalized log density unchanged" begin
            # Fixed-parameter HMM (z[1], z[2] marginalized); reference via forward
            # algorithm. Adding a generated quantity -- including one that depends on a
            # marginalized latent (case 3) -- must not change the marginalized target.
            expected = forward_algorithm_hmm(
                [0.1, 4.9], 0.0, 5.0, 1.0, [0.5, 0.5], [0.7 0.3; 0.4 0.6]
            )
            data = (T=2, y=[0.1, 4.9])

            hmm_base = @bugs begin
                mu[1] = 0.0
                mu[2] = 5.0
                sigma = 1.0
                trans[1, 1] = 0.7
                trans[1, 2] = 0.3
                trans[2, 1] = 0.4
                trans[2, 2] = 0.6
                pi[1] = 0.5
                pi[2] = 0.5
                z[1] ~ Categorical(pi[1:2])
                for t in 2:T
                    p[t, 1] = trans[z[t - 1], 1]
                    p[t, 2] = trans[z[t - 1], 2]
                    z[t] ~ Categorical(p[t, :])
                end
                for t in 1:T
                    y[t] ~ Normal(mu[z[t]], sigma)
                end
            end
            hmm_case2 = @bugs begin
                mu[1] = 0.0
                mu[2] = 5.0
                sigma = 1.0
                trans[1, 1] = 0.7
                trans[1, 2] = 0.3
                trans[2, 1] = 0.4
                trans[2, 2] = 0.6
                pi[1] = 0.5
                pi[2] = 0.5
                z[1] ~ Categorical(pi[1:2])
                for t in 2:T
                    p[t, 1] = trans[z[t - 1], 1]
                    p[t, 2] = trans[z[t - 1], 2]
                    z[t] ~ Categorical(p[t, :])
                end
                for t in 1:T
                    y[t] ~ Normal(mu[z[t]], sigma)
                end
                g ~ Normal(0, 1)            # case-2 GQ (no marginalized-discrete ancestor)
            end
            hmm_case3 = @bugs begin
                mu[1] = 0.0
                mu[2] = 5.0
                sigma = 1.0
                trans[1, 1] = 0.7
                trans[1, 2] = 0.3
                trans[2, 1] = 0.4
                trans[2, 2] = 0.6
                pi[1] = 0.5
                pi[2] = 0.5
                z[1] ~ Categorical(pi[1:2])
                for t in 2:T
                    p[t, 1] = trans[z[t - 1], 1]
                    p[t, 2] = trans[z[t - 1], 2]
                    z[t] ~ Categorical(p[t, :])
                end
                for t in 1:T
                    y[t] ~ Normal(mu[z[t]], sigma)
                end
                g ~ Normal(mu[z[1]], 1)     # case-3 GQ (depends on marginalized z[1])
            end

            for model_def in (hmm_base, hmm_case2, hmm_case3)
                model = set_evaluation_mode(
                    settrans(compile(model_def, data), true), UseAutoMarginalization()
                )
                lp = Base.invokelatest(LogDensityProblems.logdensity, model, Float64[])
                @test isapprox(lp, expected; atol=1e-6)
            end
        end
    end

    @testset "recover marginalized latents when forward-sampling GQ (case 3)" begin
        # A generated quantity that depends on a marginalized discrete latent needs a value
        # for that latent. `forward_sample_generated_quantities!!` recovers it by sampling
        # from p(z | θ, y) before forward-sampling the GQ. Use a 2-state, 2-observation HMM
        # with overlapping emissions so the posterior is spread across all states, and check
        # the empirical distribution of the recovered (z[1], z[2]) against the analytic
        # posterior and E[g] against the analytic mixture mean.
        mu = [0.0, 2.0]
        y_obs = [0.7, 1.3]
        pivec = [0.5, 0.5]
        trans = [0.7 0.3; 0.4 0.6]
        W = [
            pivec[i] *
            pdf(Normal(mu[i], 1), y_obs[1]) *
            trans[i, j] *
            pdf(Normal(mu[j], 1), y_obs[2]) for i in 1:2, j in 1:2
        ]
        P = W ./ sum(W)               # analytic p(z[1], z[2] | y)
        pz1 = vec(sum(P; dims=2))     # analytic p(z[1] | y)
        Eg = sum(pz1 .* mu)           # analytic E[g] = E[mu[z[1]]]

        hmm_case3 = @bugs begin
            mu[1] = 0.0
            mu[2] = 2.0
            sigma = 1.0
            trans[1, 1] = 0.7
            trans[1, 2] = 0.3
            trans[2, 1] = 0.4
            trans[2, 2] = 0.6
            pi[1] = 0.5
            pi[2] = 0.5
            z[1] ~ Categorical(pi[1:2])
            for t in 2:T
                p[t, 1] = trans[z[t - 1], 1]
                p[t, 2] = trans[z[t - 1], 2]
                z[t] ~ Categorical(p[t, :])
            end
            for t in 1:T
                y[t] ~ Normal(mu[z[t]], sigma)
            end
            g ~ Normal(mu[z[1]], 1)      # case-3 GQ
        end
        model = set_evaluation_mode(
            settrans(compile(hmm_case3, (T=2, y=y_obs)), true), UseAutoMarginalization()
        )

        N = 20000
        counts = zeros(Int, 2, 2)
        g_sum = 0.0
        for s in 1:N
            env = Base.invokelatest(
                forward_sample_generated_quantities!!, StableRNG(s), model
            )
            z1 = Int(AbstractPPL.getvalue(env, @varname(z[1])))
            z2 = Int(AbstractPPL.getvalue(env, @varname(z[2])))
            counts[z1, z2] += 1
            g_sum += AbstractPPL.getvalue(env, @varname(g))
        end
        P_emp = counts ./ N
        @test maximum(abs.(P_emp .- P)) < 0.02
        @test isapprox(g_sum / N, Eg; atol=0.05)
    end
end
