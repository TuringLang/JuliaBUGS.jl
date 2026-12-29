@testset "`inv` with `Bijectors.cholesky_lower`" begin
    A = [
        1.0 -0.421554 0.15512
        -0.421554 1.0 0.447138
        0.15512 0.447138 1.0
    ]
    A_tracked = ReverseDiff.track(A)
    @test_throws PosDefException inv(Distributions.PDMat(A_tracked))
    @test map(x -> x.value, JuliaBUGS.BUGSPrimitives._inv(Distributions.PDMat(A_tracked))) ≈
        inv(A) rtol = 1e-6
end

@testset "ForwardDiff differentiates through a matrix argument" begin
    # On Julia 1.11 and 1.12, the inverse of this matrix has slightly asymmetric derivatives.
    A = [
        1.0 -0.421554 0.15512
        -0.421554 1.0 0.447138
        0.15512 0.447138 1.0
    ]
    x = [1.0, 2.0, 3.0]
    for f in (
        T -> logpdf(dmnorm(zeros(3), T), x),
        T -> logpdf(dmt(zeros(3), T, 5), x),
        R -> logpdf(dwish(R, 3), A),
    )
        @test ForwardDiff.gradient(f, A) ≈ ReverseDiff.gradient(f, A)
    end
end

@testset "Example model with dwish and dmnorm" begin
    model_def = @bugs begin
        A[1:2, 1:2] ~ dwish(B[:, :], 2)
        C[1:2] ~ dmnorm(mu[:], A[:, :])
    end
    ad_model = compile(
        model_def, (mu=[0, 0], B=[1 0; 0 1]), (A=[1 0; 0 1],); adtype=AutoReverseDiff()
    )

    theta = [
        0.7931743744870574,
        0.5151017206811268,
        0.8572080685579707,
        0.10876988860066528,
        0.4693124986437822,
    ]
    LogDensityProblems.logdensity_and_gradient(ad_model, theta)
end

@testset "dweib matches the BUGS parameterization" begin
    # BUGS: p(x | a, b) = a * b * x^(a-1) * exp(-b * x^a)
    bugs_weibull_pdf(x, a, b) = a * b * x^(a - 1) * exp(-b * x^a)
    for (a, b) in ((0.5, 2.0), (1.0, 3.0), (2.0, 3.0), (3.5, 0.2)), x in (0.1, 0.7, 2.5)
        @test pdf(JuliaBUGS.dweib(a, b), x) ≈ bugs_weibull_pdf(x, a, b)
    end
    # a = 1 is the exponential distribution with rate b
    @test pdf(JuliaBUGS.dweib(1.0, 3.0), 0.7) ≈ pdf(Exponential(1 / 3.0), 0.7)
end

@testset "dlogis matches the BUGS parameterization" begin
    # BUGS: p(x | μ, τ) = τ * exp(τ * (x - μ)) / (1 + exp(τ * (x - μ)))^2
    bugs_logis_pdf(x, μ, τ) = τ * exp(τ * (x - μ)) / (1 + exp(τ * (x - μ)))^2
    for (μ, τ) in ((0.0, 4.0), (1.5, 0.5), (-2.0, 3.0), (0.0, 1.0)),
        x in (-1.2, 0.0, 0.3, 2.5)

        d = JuliaBUGS.dlogis(μ, τ)
        @test pdf(d, x) ≈ bugs_logis_pdf(x, μ, τ)
        @test logpdf(d, x) ≈ log(bugs_logis_pdf(x, μ, τ))
    end
end

@testset "ddexp matches the BUGS parameterization" begin
    # BUGS: p(x | μ, τ) = (τ / 2) * exp(-τ * |x - μ|)
    bugs_dexp_pdf(x, μ, τ) = (τ / 2) * exp(-τ * abs(x - μ))
    for (μ, τ) in ((0.0, 4.0), (1.5, 0.5), (-2.0, 3.0), (0.0, 1.0)),
        x in (-1.2, 0.0, 0.3, 1.5, 2.5)

        d = JuliaBUGS.ddexp(μ, τ)
        @test pdf(d, x) ≈ bugs_dexp_pdf(x, μ, τ)
        @test logpdf(d, x) ≈ log(bugs_dexp_pdf(x, μ, τ))
    end
end

@testset "dpar matches the BUGS parameterization" begin
    # BUGS: p(x | a, b) = a * b^a / x^(a + 1), for x >= b (shape a, scale b)
    bugs_par_pdf(x, a, b) = x >= b ? a * b^a / x^(a + 1) : 0.0
    for (a, b) in ((2.5, 1.2), (1.2, 2.5), (0.5, 3.0), (4.0, 0.5))
        d = JuliaBUGS.dpar(a, b)
        @test shape(d) == a
        @test scale(d) == b
        @test minimum(d) == b
        for x in (b * 0.5, b, b * 1.5, b + 3.0)
            @test pdf(d, x) ≈ bugs_par_pdf(x, a, b)
            @test logpdf(d, x) ≈ (x >= b ? log(bugs_par_pdf(x, a, b)) : -Inf)
        end
    end
end

@testset "dt with non-standard location/scale can be sampled" begin
    using StableRNGs: StableRNG
    using Statistics: median, quantile
    d = JuliaBUGS.dt(1.0, 4.0, 3.0) # μ = 1, τ = 4 (σ = 1/2), ν = 3
    @test d isa JuliaBUGS.BUGSPrimitives.TDistShiftedScaled
    @test minimum(d) == -Inf && maximum(d) == Inf
    rng = StableRNG(1)
    xs = rand(rng, d, 200_000)
    @test mean(xs) ≈ 1.0 atol = 0.02  # mean of a t with ν = 3 exists and equals μ
    @test median(xs) ≈ 1.0 atol = 0.02
    # standardizing recovers a standard t: compare an interquartile range
    @test quantile((xs .- 1.0) ./ 0.5, 0.75) ≈ quantile(TDist(3.0), 0.75) atol = 0.03

    # compiling a model with such a prior no longer needs initial values
    model_def = @bugs begin
        x ~ dt(1, 4, 3)
    end
    model = compile(model_def, NamedTuple())
    @test model isa JuliaBUGS.BUGSModel
    @test model.transformed_param_length == 1
    @test isfinite(LogDensityProblems.logdensity(model, [0.3]))
end

@testset "a C() draw stays finite with its bound far into the tail" begin
    # dweib(1, 9) survives past 149 with probability exp(-1341), which underflows.
    d = JuliaBUGS.BUGSPrimitives.censored(dweib(1, 9), 149, nothing)
    draws = [rand(d) for _ in 1:1000]
    @test all(x -> isfinite(x) && x >= 149, draws)
    # The excess over the bound is exponential with rate 9, the Weibull being memoryless at shape 1.
    @test mean(draws .- 149) ≈ 1 / 9 rtol = 0.15

    d = JuliaBUGS.BUGSPrimitives.censored(dnorm(0, 1), nothing, -40)
    @test all(x -> isfinite(x) && x <= -40, [rand(d) for _ in 1:1000])
end

@testset "C() keeps the density inside the bounds without renormalizing" begin
    d = JuliaBUGS.BUGSPrimitives.censored(dnorm(0, 1), -1, 2)
    @test (minimum(d), maximum(d)) == (-1, 2)
    @test logpdf(d, 0.5) == logpdf(Normal(), 0.5)
    @test pdf(d, 3.0) == 0
    @test all(x -> -1 <= x <= 2, [rand(d) for _ in 1:100])

    # A missing count known to be at least 5 carries P(X >= 5).
    p = JuliaBUGS.BUGSPrimitives.censored(dpois(3), 5, nothing)
    @test p isa DiscreteUnivariateDistribution
    @test logpdf(p, 4) == -Inf
    @test sum(k -> pdf(p, k), 5:100) ≈ ccdf(Poisson(3), 4)
    @test all(>=(5), [rand(p) for _ in 1:100])
end

@testset "a C() bijector differentiates cleanly with its bound far into the tail" begin
    # Built through `truncated`, the bijector ran CDFs that ReverseDiff turned into NaN here.
    function f(x)
        d = JuliaBUGS.BUGSPrimitives.censored(Weibull(1.0, 1 / x[1]), 149.0, nothing)
        return x[1] + Bijectors.bijector(d)(150.0)
    end
    @test ReverseDiff.gradient(f, [9.0]) == [1.0]
end

@testset "dgev accepts valid parameters" begin
    @test JuliaBUGS.BUGSPrimitives.dgev(0.0, 1.0, -0.2) ==
        GeneralizedExtremeValue(0.0, 1.0, -0.2)
    @test_throws DomainError JuliaBUGS.BUGSPrimitives.dgev(0.0, -1.0, 0.2)
end

@testset "dhyper defaults to ψ = 1" begin
    @test JuliaBUGS.BUGSPrimitives.dhyper(5, 4, 3) == Hypergeometric(5, 4, 3)
    @test_throws ArgumentError JuliaBUGS.BUGSPrimitives.dhyper(5, 4, 3, 2)
end

@testset "dbetabin matches the BUGS density" begin
    # BUGS: p(x | a, b, n) = C(a + x - 1, x) C(b + n - x - 1, n - x) / C(a + b + n - 1, n)
    a, b, n = 2, 3, 4
    d = JuliaBUGS.BUGSPrimitives.dbetabin(a, b, n)
    for x in 0:n
        bugs =
            binomial(a + x - 1, x) * binomial(b + n - x - 1, n - x) /
            binomial(a + b + n - 1, n)
        @test pdf(d, x) ≈ bugs
    end
end
