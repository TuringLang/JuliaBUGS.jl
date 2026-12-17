@testset "inprod(a,b)" begin
    A = [3, 0.7, 6]
    B = [2.6, 1.3, 3]
    @test JuliaBUGS.BUGSPrimitives.inprod(A, B) == 26.71
end

@testset "rank(v,i)" begin
    v = [3.2, 1.5, 4.8, 1.5]
    @test JuliaBUGS.BUGSPrimitives.rank.(Ref(v), 1:4) == [3, 2, 4, 2]
end

@testset "logfact(x)" begin
    @test JuliaBUGS.BUGSPrimitives.logfact(5.0) ≈ log(120)
    @test JuliaBUGS.BUGSPrimitives.logfact(30) ≈ sum(log, 1:30)
end

@testset "model code sees every exported primitive" begin
    # A name that another `using` in JuliaBUGS also exports is undefined there.
    primitives = filter(!=(:BUGSPrimitives), names(JuliaBUGS.BUGSPrimitives))
    @test all(primitives) do name
        isdefined(JuliaBUGS, name) &&
            getfield(JuliaBUGS, name) === getfield(JuliaBUGS.BUGSPrimitives, name)
    end
end

@testset "step(x)" begin
    @test JuliaBUGS.BUGSPrimitives._step.([-1, 0, 1]) == [0, 1, 1]
end
