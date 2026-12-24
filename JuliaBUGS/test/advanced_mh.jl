using AdvancedMH:
    AbstractTransition, Ensemble, RWMH, RobustAdaptiveMetropolis, StaticMH, StretchProposal
using ADTypes: AutoForwardDiff
using JuliaBUGS: @model, EnumeratedSampler, Gibbs, gibbs_internal

@testset "AdvancedMH" begin
    @testset "RWMH targets a constrained posterior" begin
        @model function beta_bernoulli((; p, y), N)
            p ~ Beta(2, 2)
            for i in 1:N
                y[i] ~ Bernoulli(p)
            end
        end

        model = beta_bernoulli((; y=zeros(Int, 10)), 10)
        sampler = RWMH([Normal(0, 0.8)])
        draws = sample(
            StableRNG(2026),
            model,
            sampler,
            30_000;
            initial_params=JuliaBUGS.getparams(model),
            discard_initial=5_000,
            progress=false,
        )

        posterior_mean = 2 / 14
        @test mean(d.params[@varname(p)] for d in draws) ≈ posterior_mean atol = 0.015
        @test all(d -> keys(d.stats) == (:lp, :accepted), draws)
    end

    @testset "Gibbs advances AdvancedMH on the first sweep" begin
        model_def = @bugs begin
            mu ~ Normal(0, 1)
            y ~ Normal(mu - mu, 1)
        end
        model = compile(model_def, (; y=0.0), (; mu=10.0))
        sampler = StaticMH([Normal(0, 1)])

        env, state = gibbs_internal(StableRNG(11), model, sampler)
        @test state isa AbstractTransition
        @test state.params == JuliaBUGS.getparams(model, env)
        @test state.accepted
        @test env.mu != 10.0

        next_env, next_state = gibbs_internal(StableRNG(12), model, sampler, state)
        @test next_state isa AbstractTransition
        @test next_state.params == JuliaBUGS.getparams(model, next_env)
    end

    @testset "Rejected MH steps preserve the last accepted count" begin
        model_def = @bugs begin
            n ~ dpois(1)
            y ~ Normal(n, 0.01)
        end
        mh = StaticMH([Poisson(1)])
        # This seed proposes 2 then 1. Only a proposal matching y is accepted.
        large = 2^53 + 1
        for (initial, y, sampler, expected) in (
            (Int32(0), 0.0, mh, Int32(0)),
            (large, Float64(large), (mh, 2), large),
            (0, 2.0, (mh, 2), 2),
        )
            model = compile(model_def, (; y), (; n=initial))
            gibbs = Gibbs(model, sampler)
            lmodel = AbstractMCMC.LogDensityModel(model)
            rng = StableRNG(2)
            _, state = AbstractMCMC.step(rng, lmodel, gibbs)
            env, state = AbstractMCMC.step(rng, lmodel, gibbs, state)
            @test !only(values(state.sub_states)).accepted
            @test env.n === expected
        end
    end

    @testset "StaticMH supports discrete parameters" begin
        model_def = @bugs begin
            k ~ Categorical(prior)
            for i in 1:N
                y[i] ~ Normal(means[k], 0.1)
            end
        end
        model = compile(
            model_def, (; prior=[0.2, 0.3, 0.5], means=[-1.0, 0.0, 1.0], N=20, y=ones(20))
        )
        sampler = StaticMH([Categorical([0.2, 0.3, 0.5])])
        draws = sample(
            StableRNG(13),
            model,
            sampler,
            1_000;
            initial_params=JuliaBUGS.getparams(model),
            progress=false,
        )

        @test all(d -> d.params[@varname(k)] in 1:3, draws)
        @test count(d -> d.params[@varname(k)] == 3, draws) > 900
    end

    @testset "Gibbs targets a discrete full conditional" begin
        model_def = @bugs begin
            x ~ Bernoulli(0.5)
            y ~ Bernoulli(0.1 + 0.8 * x)
            z ~ Bernoulli(0.1 + 0.8 * y)
        end
        model = compile(model_def, (; z=1), (; x=0, y=0))
        gibbs = Gibbs(
            model,
            OrderedDict(
                @varname(x) => EnumeratedSampler(), @varname(y) => EnumeratedSampler()
            ),
        )
        @test all(sampler -> sampler isa EnumeratedSampler, values(gibbs.sampler_map))
        chain = sample(
            StableRNG(15),
            model,
            gibbs,
            20_000;
            discard_initial=2_000,
            chain_type=MCMCChains.Chains,
            progress=false,
        )

        x = vec(chain[:x].data)
        y = vec(chain[:y].data)
        @test mean(x[y .== 0]) ≈ 0.1 atol = 0.03
        @test mean(x[y .== 1]) ≈ 0.9 atol = 0.03
    end

    @testset "Joint MH block on mixed support" begin
        model_def = @bugs begin
            k ~ dbern(0.5)
            n ~ dpois(1 + k)
            y ~ dpois(n + 1)
            b ~ Normal(k, 1)
            w ~ Normal(b, 1)
        end
        model = compile(model_def, (; y=0, w=0.5), (; k=0, n=1, b=0.0))
        block = JuliaBUGS.Model.model_parameters(model)
        proposals = Dict(
            @varname(k) => Bernoulli(0.5),
            @varname(n) => Poisson(1),
            @varname(b) => Normal(0.5, 1),
        )
        mh = StaticMH([proposals[v] for v in block])
        sampler = Gibbs(model, OrderedDict(block => (mh, 3)))
        # With only one block, a sweep is exactly three ordinary MH transitions.
        plain = sample(
            StableRNG(123),
            model,
            mh,
            10;
            thinning=3,
            progress=false,
            initial_params=JuliaBUGS.getparams(model),
        )
        repeated = sample(StableRNG(123), model, sampler, 10; progress=false)
        @test [d.params for d in repeated] == [d.params for d in plain]
        @test_throws ArgumentError Gibbs(model, OrderedDict(block => (mh, 0)))
        draws = sample(
            StableRNG(124), model, sampler, 12_000; discard_initial=500, progress=false
        )
        # y=0 tilts the Poisson mass by exp(-n), giving n|k,y ~ Pois((1+k)/e).
        # w=0.5 is equidistant from both k values and leaves their odds unchanged.
        pk = 1 / (1 + exp(1 - exp(-1)))
        @test mean(d.params[@varname(k)] for d in draws) ≈ pk atol = 0.035
        @test mean(d.params[@varname(n)] for d in draws) ≈ (1 + pk) / ℯ atol = 0.05
        for k in 0:1
            @test mean(d.params[@varname(b)] for d in draws if d.params[@varname(k)] == k) ≈
                (k + 0.5) / 2 atol = 0.05
        end
        @test_throws ArgumentError Gibbs(model, OrderedDict(block => EnumeratedSampler()))
        # Accepted and rejected proposals must leave the same value types behind.
        @test all(
            d -> d.params[@varname(k)] isa Int && d.params[@varname(n)] isa Int, draws
        )

        # A proposal that cannot reach a variable's support would never move it.
        @test_throws r"continuous on the discrete variable k" Gibbs(
            model, OrderedDict(block => RWMH(MvNormal(zeros(3), I)))
        )
        lattice_b = StaticMH([v == @varname(b) ? Poisson(1) : proposals[v] for v in block])
        @test_throws r"discrete on the continuous variable b" Gibbs(
            model, OrderedDict(block => lattice_b)
        )
        @test_throws r"positive integer `n`" Gibbs(model, OrderedDict(block => (mh, 2.0)))
        @test_throws r"positive integer `n`" Gibbs(
            model, OrderedDict(block => (RobustAdaptiveMetropolis(), 3))
        )
        # AdvancedMH would score the extra coordinate on candidates and bias the chain.
        extra = StaticMH([[proposals[v] for v in block]; Normal()])
        @test_throws r"has 4 coordinates" Gibbs(model, OrderedDict(block => extra))

        # In generated mode a conditioned block can order its parameters differently from
        # the parent. Gibbs must accept the order MH moves, and only that one.
        @model function counts_and_means((; x, y), N)
            for i in 1:N
                x[i] ~ Poisson(1)
                y[i] ~ Normal(x[i], 1)
            end
        end
        # Start near the proposals. From a large `y[3]` drawn from the prior, all 100 can be
        # rejected.
        generated = JuliaBUGS.set_evaluation_mode(
            initialize!(counts_and_means((;), 3), (; x=ones(Int, 3), y=ones(3))),
            JuliaBUGS.UseGeneratedLogDensityFunction(),
        )
        pair = [@varname(x[1]), @varname(y[3])]
        others = OrderedDict{Any,Any}(
            v => (AbstractPPL.getsym(v) === :x ? StaticMH([Poisson(1)]) : RWMH([Normal()]))
            for v in setdiff(JuliaBUGS.Model.model_parameters(generated), pair)
        )
        accepted = 0
        for pair_proposals in ([Poisson(1), Normal()], [Normal(), Poisson(1)])
            sampler_map = merge(
                OrderedDict{Any,Any}(pair => StaticMH(pair_proposals)), others
            )
            gibbs = try
                Gibbs(generated, sampler_map)
            catch e
                e isa ArgumentError || rethrow()
                continue
            end
            accepted += 1
            draws = sample(StableRNG(125), generated, gibbs, 100; progress=false)
            @test length(unique(d.params[@varname(x[1])] for d in draws)) > 1
            @test length(unique(d.params[@varname(y[3])] for d in draws)) > 1
        end
        @test accepted == 1
    end

    @testset "Gibbs retargets adaptive MH state" begin
        model_def = @bugs begin
            x ~ Normal(0, 1)
            y ~ Normal(x, 1)
            z ~ Normal(y, 1)
        end
        model = compile(model_def, (; z=1.0), (; x=0.0, y=0.0))
        gibbs = Gibbs(
            model,
            OrderedDict(
                @varname(x) => RobustAdaptiveMetropolis(),
                @varname(y) => RobustAdaptiveMetropolis(),
            ),
        )
        chain = sample(
            StableRNG(16), model, gibbs, 10; chain_type=MCMCChains.Chains, progress=false
        )

        @test all(isfinite, chain[:x])
        @test all(isfinite, chain[:y])
        repeated = Gibbs(model, (RWMH([Normal(0, 1)]), 2))
        @test all(s -> s isa Tuple && last(s) == 2, values(repeated.sampler_map))
        ensemble = Ensemble(4, StretchProposal(MvNormal(zeros(2), I)))
        @test_throws ArgumentError Gibbs(
            model, OrderedDict([@varname(x), @varname(y)] => ensemble)
        )
        @test_throws ArgumentError Gibbs(
            model, OrderedDict([@varname(x), @varname(y)] => (ensemble, AutoForwardDiff()))
        )
    end

    @testset "output formats" begin
        model_def = @bugs begin
            mu ~ Normal(0, 1)
            y ~ Normal(mu, 0.1)
        end
        model = compile(model_def, (; y=1.0))
        sampler = RWMH([Normal(0, 0.2)])
        chain = sample(
            StableRNG(14),
            model,
            sampler,
            100;
            initial_params=JuliaBUGS.getparams(model),
            chain_type=MCMCChains.Chains,
            progress=false,
        )

        @test chain isa MCMCChains.Chains
        @test chain.name_map[:parameters] == [:mu]
        @test chain.name_map[:internals] == [:lp, :accepted]

        named_draws = sample(
            StableRNG(17),
            model,
            sampler,
            5;
            initial_params=JuliaBUGS.getparams(model),
            chain_type=Vector{NamedTuple},
            progress=false,
        )
        @test named_draws isa Vector{<:NamedTuple}
        @test keys(first(named_draws)) == (:param_1, :lp)

        raw_draws = sample(
            StableRNG(17),
            model,
            sampler,
            5;
            initial_params=JuliaBUGS.getparams(model),
            chain_type=Vector{AbstractTransition},
            progress=false,
        )
        @test raw_draws isa Vector{<:AbstractTransition}
    end
end
