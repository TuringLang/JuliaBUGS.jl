using Enzyme: Enzyme

@testset "AD Backend Compatibility" begin
    # Use a simpler model for testing AD compatibility
    # (similar to existing tests in JuliaBUGSAdvancedHMCExt.jl)
    model_def = @bugs begin
        mu ~ dnorm(0, 1)
        for i in 1:N
            y[i] ~ dnorm(mu, 1)
        end
    end
    data = (N=5, y=[1.0, 2.0, 1.5, 2.5, 1.8])

    function function_scoped_mooncake_gradients(model_def, data)
        graph_model = compile(model_def, data)
        parameters = JuliaBUGS.getparams(graph_model)
        generated_model = JuliaBUGS.set_evaluation_mode(
            graph_model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        return map((graph_model, generated_model)) do model
            gradient_model = JuliaBUGS.BUGSModelWithGradient(
                model, AutoMooncake(; config=nothing)
            )
            LogDensityProblems.logdensity_and_gradient(gradient_model, parameters)
        end
    end

    @testset "Function-scoped Mooncake gradients are world-age safe" begin
        graph_result, generated_result = function_scoped_mooncake_gradients(model_def, data)
        @test graph_result[1] ≈ generated_result[1]
        @test graph_result[2] ≈ generated_result[2]
    end

    @testset "AutoMooncakeForward with transformed data and observation" begin
        overlap_def = @bugs begin
            for i in 1:2
                x[i] = exp(z[i])
            end
            x[1] ~ dnorm(theta, 1)
            z[2] ~ dnorm(0, 1)
            theta ~ dnorm(0, 1)
            y ~ dnorm(x[2], 1)
        end
        overlap_data = (z=Union{Missing,Float64}[1.0, missing], y=1.0)
        overlap_inits = (z=Union{Missing,Float64}[missing, 0.2], theta=0.1)
        overlap_model = compile(overlap_def, overlap_data, overlap_inits)
        graph_grad = JuliaBUGS.BUGSModelWithGradient(overlap_model, AutoForwardDiff())
        generated_grad = JuliaBUGS.BUGSModelWithGradient(
            overlap_model, AutoMooncakeForward(; config=nothing)
        )
        @test generated_grad.base_model.evaluation_mode isa
            JuliaBUGS.UseGeneratedLogDensityFunction
        @test !isnothing(generated_grad.base_model.log_density_computation_function)
        graph_params = JuliaBUGS.getparams(graph_grad.base_model)
        generated_params = JuliaBUGS.getparams(generated_grad.base_model)
        for shift in (0.0, 0.1)
            graph_result = LogDensityProblems.logdensity_and_gradient(
                graph_grad, graph_params .+ shift
            )
            generated_result = LogDensityProblems.logdensity_and_gradient(
                generated_grad, generated_params .+ shift
            )
            @test generated_result[1] ≈ graph_result[1]
            @test generated_result[2] ≈ graph_result[2]
        end
    end

    @testset "UseGraph mode" begin
        model = compile(model_def, data)
        @test model.evaluation_mode isa JuliaBUGS.UseGraph

        x = JuliaBUGS.getparams(model)

        @testset "AutoReverseDiff" begin
            grad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoReverseDiff())
            @test grad_model isa JuliaBUGS.BUGSModelWithGradient
            @test grad_model.prep isa AbstractPPL.Evaluators.Prepared
            @test grad_model.base_model.evaluation_mode isa JuliaBUGS.UseGraph

            # Test gradient computation works
            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "AutoForwardDiff" begin
            grad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
            @test grad_model isa JuliaBUGS.BUGSModelWithGradient
            @test grad_model.prep isa AbstractPPL.Evaluators.Prepared
            @test grad_model.base_model.evaluation_mode isa JuliaBUGS.UseGraph

            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "Gradient consistency across backends" begin
            rd_model = JuliaBUGS.BUGSModelWithGradient(model, AutoReverseDiff())
            fd_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())

            logp_rd, grad_rd = LogDensityProblems.logdensity_and_gradient(rd_model, x)
            logp_fd, grad_fd = LogDensityProblems.logdensity_and_gradient(fd_model, x)

            @test logp_rd ≈ logp_fd
            @test grad_rd ≈ grad_fd rtol = 1e-6
        end

        @testset "AutoMooncake works in UseGraph mode" begin
            grad_model = JuliaBUGS.BUGSModelWithGradient(
                model, AutoMooncake(; config=nothing)
            )
            @test grad_model.prep isa AbstractPPL.Evaluators.Prepared
            @test grad_model.base_model.evaluation_mode isa JuliaBUGS.UseGraph

            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "AutoMooncakeForward switches to generated log density" begin
            grad_model = JuliaBUGS.BUGSModelWithGradient(
                model, AutoMooncakeForward(; config=nothing)
            )
            @test grad_model.prep isa AbstractPPL.Evaluators.Prepared
            @test grad_model.base_model.evaluation_mode isa
                JuliaBUGS.UseGeneratedLogDensityFunction

            x_generated = JuliaBUGS.getparams(grad_model.base_model)
            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x_generated)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "Mooncake works when source generation is unavailable" begin
            unsupported_model_def = @bugs begin
                for t in 1:(T - 1)
                    x[t] ~ Normal(x[t + 1], sigma)
                end
                x[T] ~ Normal(0, 1)
            end
            unsupported_model = compile(unsupported_model_def, (T=10, sigma=0.7))
            unsupported_x = JuliaBUGS.getparams(unsupported_model)

            grad_model = JuliaBUGS.BUGSModelWithGradient(
                unsupported_model, AutoMooncake(; config=nothing)
            )
            @test grad_model.base_model.evaluation_mode isa JuliaBUGS.UseGraph

            logp, grad = LogDensityProblems.logdensity_and_gradient(
                grad_model, unsupported_x
            )
            @test isfinite(logp)
            @test all(isfinite, grad)

            @test_logs (:warn, r"Source generation aborted") (
                :warn, r"Could not generate optimized log density"
            ) begin
                @test_throws ArgumentError JuliaBUGS.BUGSModelWithGradient(
                    unsupported_model, AutoMooncakeForward(; config=nothing)
                )
            end
        end
    end

    @testset "UseGeneratedLogDensityFunction mode" begin
        model = compile(model_def, data)
        model = JuliaBUGS.set_evaluation_mode(
            model, JuliaBUGS.UseGeneratedLogDensityFunction()
        )
        @test model.evaluation_mode isa JuliaBUGS.UseGeneratedLogDensityFunction

        x = JuliaBUGS.getparams(model)

        @testset "AutoReverseDiff - should warn and switch to UseGraph" begin
            # Note: The warning uses maxlog=1, so it may be suppressed if another
            # test in the suite triggered it first. We only assert the behavioral
            # invariant (mode switches to UseGraph).
            grad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoReverseDiff())
            @test grad_model.base_model.evaluation_mode isa JuliaBUGS.UseGraph

            # Should still work after switching
            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "AutoForwardDiff - should switch to UseGraph" begin
            # Note: Warning is suppressed due to maxlog=1 (already shown in ReverseDiff test)
            grad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
            @test grad_model.base_model.evaluation_mode isa JuliaBUGS.UseGraph

            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "AutoMooncake - should work without warning" begin
            grad_model = JuliaBUGS.BUGSModelWithGradient(
                model, AutoMooncake(; config=nothing)
            )
            @test grad_model.prep isa AbstractPPL.Evaluators.Prepared
            @test grad_model.base_model.evaluation_mode isa
                JuliaBUGS.UseGeneratedLogDensityFunction

            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)

            grad_saved = copy(grad)
            _, grad2 = LogDensityProblems.logdensity_and_gradient(grad_model, x .+ 0.1)
            @test grad == grad_saved
            @test grad2 != grad_saved
        end

        @testset "AutoMooncakeForward - should work without warning" begin
            grad_model = JuliaBUGS.BUGSModelWithGradient(
                model, AutoMooncakeForward(; config=nothing)
            )
            @test grad_model.prep isa AbstractPPL.Evaluators.Prepared
            @test grad_model.base_model.evaluation_mode isa
                JuliaBUGS.UseGeneratedLogDensityFunction

            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        # The generated function writes `a` into the evaluation environment and
        # reads it back in the nested loop.
        @testset "AutoEnzyme follows values written into the evaluation environment" begin
            nested_def = @bugs begin
                for i in 1:N
                    a[i] ~ dnorm(0, 1)
                end
                for i in 1:N
                    for j in 1:T
                        Y[i, j] ~ dnorm(a[i] + x[j], 1)
                    end
                end
            end
            generated(m) =
                JuliaBUGS.set_evaluation_mode(m, JuliaBUGS.UseGeneratedLogDensityFunction())
            enzyme = AutoEnzyme()

            complete = generated(
                compile(
                    nested_def,
                    (; N=2, T=2, x=[0.5, 1.5], Y=[1.0 2.0; 3.0 4.0]),
                    (; a=[0.1, 0.2]),
                ),
            )
            grad_model = JuliaBUGS.BUGSModelWithGradient(complete, enzyme)
            _, grad = LogDensityProblems.logdensity_and_gradient(grad_model, [0.1, 0.2])
            @test grad ≈ [0.7, 4.4]

            # With `Y[1, 2]` missing, the array the generated function writes into
            # also holds data.
            partial = generated(
                compile(
                    nested_def,
                    (; N=2, T=2, x=[0.5, 1.5], Y=[1.0 missing; 3.0 4.0]),
                    (; a=[0.1, 0.2], Y=[missing 2.5; missing missing]),
                ),
            )
            grad_model = JuliaBUGS.BUGSModelWithGradient(partial, enzyme)
            reference = JuliaBUGS.BUGSModelWithGradient(
                partial, AutoMooncake(; config=nothing)
            )
            θ = JuliaBUGS.getparams(partial)
            original_Y = copy(partial.evaluation_env.Y)
            for point in (θ, θ .+ 0.3)
                logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, point)
                ref_logp, ref_grad = LogDensityProblems.logdensity_and_gradient(
                    reference, point
                )
                @test logp ≈ ref_logp
                @test grad ≈ ref_grad
            end
            @test JuliaBUGS.getparams(partial) == θ
            @test partial.evaluation_env.Y == original_Y
        end
    end

    @testset "UseAutoMarginalization mode" begin
        mixture_def = @bugs begin
            mu ~ Normal(0, 1)
            z ~ Categorical(w[1:K])
            y ~ Normal(mu + delta[z], sigma)
        end
        model = compile(
            mixture_def, (K=2, w=[0.3, 0.7], delta=[0.0, 2.0], sigma=1.0, y=1.5)
        )
        model = JuliaBUGS.settrans(model, true)
        model = JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseAutoMarginalization())
        @test model.evaluation_mode isa JuliaBUGS.UseAutoMarginalization

        x = JuliaBUGS.getparams(model)
        grad_model = JuliaBUGS.BUGSModelWithGradient(model, AutoForwardDiff())
        logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
        @test isfinite(logp)
        @test all(isfinite, grad)

        grad_model_mooncake = JuliaBUGS.BUGSModelWithGradient(
            model, AutoMooncake(; config=nothing)
        )
        logp_mc, grad_mc = LogDensityProblems.logdensity_and_gradient(
            grad_model_mooncake, x
        )
        @test isfinite(logp_mc)
        @test all(isfinite, grad_mc)

        @test_throws ArgumentError JuliaBUGS.BUGSModelWithGradient(
            model, AutoMooncakeForward(; config=nothing)
        )
    end

    @testset "compile with adtype parameter" begin
        @testset "AutoReverseDiff" begin
            grad_model = compile(model_def, data; adtype=AutoReverseDiff())
            @test grad_model isa JuliaBUGS.BUGSModelWithGradient

            x = JuliaBUGS.getparams(grad_model.base_model)
            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end

        @testset "AutoForwardDiff" begin
            grad_model = compile(model_def, data; adtype=AutoForwardDiff())
            @test grad_model isa JuliaBUGS.BUGSModelWithGradient

            x = JuliaBUGS.getparams(grad_model.base_model)
            logp, grad = LogDensityProblems.logdensity_and_gradient(grad_model, x)
            @test isfinite(logp)
            @test all(isfinite, grad)
        end
    end

    @testset "Missing AD integration" begin
        script = """
        using ADTypes, JuliaBUGS
        model = compile(@bugs(begin x ~ dnorm(0, 1) end), (;))
        caught = try
            JuliaBUGS.BUGSModelWithGradient(model, AutoReverseDiff())
            nothing
        catch exception
            exception
        end
        @assert caught isa ArgumentError
        @assert occursin("DifferentiationInterface", caught.msg)
        """
        run(
            `$(Base.julia_cmd()) --project=$(Base.active_project()) --startup-file=no -e $script`,
        )
    end
end
