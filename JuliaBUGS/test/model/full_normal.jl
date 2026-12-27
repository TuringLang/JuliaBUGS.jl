using JuliaBUGS.Model: UseGraphPlan, UseGraph, UseGeneratedLogDensityFunction
using LogDensityProblems: logdensity, logdensity_and_gradient

@testset "Dense normal scores preserve the input types" begin
    for T in (Float32, Float64)
        dist = MvNormal(zeros(T, 2), T[1 0.2; 0.2 1])
        samples = T[1 2 3; 0 -1 4]
        expected = sum(logpdf(dist, y) for y in eachcol(samples))
        value = JuliaBUGS.Model._normal_loglikelihood(dist, samples)
        @test value isa T
        @test value ≈ expected
        @test JuliaBUGS.Model._node_logpdf(dist, samples[:, 1]) ≈
            logpdf(dist, samples[:, 1])
        @test_throws DimensionMismatch JuliaBUGS.Model._node_logpdf(dist, T[1])
    end
end

@testset "Off-diagonal precision gradients at a diagonal factor" begin
    program = @bugs begin
        rho ~ dnorm(0, 1)
        P[1, 1] = 1.0
        P[2, 2] = 1.0
        P[1, 2] = rho
        P[2, 1] = rho
        y[1:2] ~ dmnorm(mu[:], P[:, :])
        z ~ dnorm(y[1], 1)
    end
    mu = zeros(2)
    z = 2.0
    # Exercise both the observation and model-parameter scoring paths.
    for latent in (false, true)
        data = latent ? (; mu, z) : (; mu, z, y=[2, 3])
        init = latent ? (; rho=0.0, y=[2.0, 3.0]) : (; rho=0.0)
        graph = compile(program, data, init)
        for Mode in (UseGraph, UseGeneratedLogDensityFunction, UseGraphPlan)
            m = JuliaBUGS.set_evaluation_mode(graph, Mode())
            @test m.evaluation_mode isa Mode
            x = JuliaBUGS.getparams(m)
            @test x == (latent ? [0.0, 2.0, 3.0] : [0.0])
            for ad in
                (AutoMooncake(; config=nothing), AutoMooncakeForward(; config=nothing))
                Mode === UseGraph && ad isa AutoMooncakeForward && continue
                wrapper = JuliaBUGS.BUGSModelWithGradient(m, ad)
                @test wrapper.base_model.evaluation_mode isa Mode
                for t in (0.0, 0.25, 0.0)
                    x[1] = t
                    # det(P) = 1 - t^2 and y' P y = 13 + 12t. The z residual is zero.
                    lp = -2log(2π) + (log1p(-t^2) - 13 - 12t - t^2) / 2
                    dt = -t - t / (1 - t^2) - 6
                    expected = latent ? [dt, -2 - 3t, -3 - 2t] : [dt]
                    value, g = logdensity_and_gradient(wrapper, x)
                    @test logdensity(m, x) ≈ lp
                    @test value ≈ lp
                    @test g ≈ expected
                end
            end
        end
    end
end
