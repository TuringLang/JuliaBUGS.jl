@testset "inprod(a,b)" begin
    A = [3, 0.7, 6]
    B = [2.6, 1.3, 3]
    @test JuliaBUGS.BUGSPrimitives.inprod(A, B) == 26.71
end

@testset "rank(v,i)" begin
    v = [3.2, 1.5, 4.8, 1.5]
    @test JuliaBUGS.BUGSPrimitives.rank(v, 1) == 3
    @test JuliaBUGS.BUGSPrimitives.rank(v, 2) == 2
    @test JuliaBUGS.BUGSPrimitives.rank(v, 3) == 4
    @test JuliaBUGS.BUGSPrimitives.ranked(v, 1) == 1.5
end

@testset "logfact(x)" begin
    @test JuliaBUGS.BUGSPrimitives.logfact(5) ≈ log(120)
    @test JuliaBUGS.BUGSPrimitives.logfact(5.0) ≈ log(120)
    @test JuliaBUGS.BUGSPrimitives.logfact(0) ≈ 0.0 atol = 1e-12
    @test JuliaBUGS.BUGSPrimitives.logfact(30) ≈ sum(log, 1:30)
end

@testset "step(x)" begin
    @test JuliaBUGS.BUGSPrimitives._step.([-1, 0, 1]) == [0, 1, 1]
end
