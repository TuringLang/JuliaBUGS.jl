serialization_normal(mu, sigma) = Normal(mu, sigma)

@model function serialization_normal_model((; y, mu), sigma)
    mu ~ serialization_normal(0, 10)
    y ~ serialization_normal(mu, sigma)
end

@testset "serialization preserves @model compilation context" begin
    model = serialization_normal_model((; y=1.0), 1.0)
    io = IOBuffer()
    serialize(io, model)
    seekstart(io)
    restored = deserialize(io)
    params = JuliaBUGS.Model.getparams(model)

    @test Base.invokelatest(LogDensityProblems.logdensity, restored, params) ==
        Base.invokelatest(LogDensityProblems.logdensity, model, params)
end

@testset "Updated observations and fixed parameters survive a round trip" begin
    program = @bugs begin
        for i in 1:3
            x[i] ~ dnorm(0, 1)
        end
        y ~ dnorm(x[1] + x[2] + x[3], 1)
    end
    model = compile(program, (; y=0.3), (; x=[0.1, 0.2, -0.2]))
    model = AbstractPPL.fix(model, Dict(@varname(x[2]) => 0.7))
    model = JuliaBUGS.set_observed_values!(model, Dict(@varname(y) => -0.5))
    generated = JuliaBUGS.set_evaluation_mode(
        model, JuliaBUGS.UseGeneratedLogDensityFunction()
    )
    for original in (
        model,
        generated,
        JuliaBUGS.set_evaluation_mode(model, JuliaBUGS.UseGraphPlan()),
        JuliaBUGS.set_evaluation_mode(generated, JuliaBUGS.UseGraphPlan()),
    )
        io = IOBuffer()
        serialize(io, original)
        restored = deserialize(seekstart(io))
        @test JuliaBUGS.fixed_parameters(restored) == [@varname(x[2])]
        @test JuliaBUGS.model_parameters(restored) == JuliaBUGS.model_parameters(original)
        @test isequal(restored.evaluation_env, original.evaluation_env)
        x = JuliaBUGS.getparams(original)
        @test LogDensityProblems.dimension(restored) == length(x) == 2
        @test LogDensityProblems.logdensity(restored, x) ≈
            LogDensityProblems.logdensity(original, x)
    end
end

@testset "serialization" begin
    (; model_def, data) = JuliaBUGS.BUGSExamples.rats
    model = compile(model_def, data)
    serialize("m.jls", model)
    deserialized = deserialize("m.jls")
    rm("m.jls"; force=true)
    @testset "test values are correctly restored" begin
        for vn in MetaGraphsNext.labels(model.g)
            @test isequal(
                AbstractPPL.getvalue(model.evaluation_env, vn),
                AbstractPPL.getvalue(deserialized.evaluation_env, vn),
            )
        end

        @test model.transformed == deserialized.transformed
        @test model.untransformed_param_length == deserialized.untransformed_param_length
        @test model.transformed_param_length == deserialized.transformed_param_length
        @test all(
            model.untransformed_var_lengths[k] == deserialized.untransformed_var_lengths[k]
            for k in keys(model.untransformed_var_lengths)
        )
        @test all(
            model.transformed_var_lengths[k] == deserialized.transformed_var_lengths[k] for
            k in keys(model.transformed_var_lengths)
        )
        @test Set(model.graph_evaluation_data.sorted_parameters) ==
            Set(deserialized.graph_evaluation_data.sorted_parameters)
        # skip testing g
        @test model.model_def == deserialized.model_def
    end
end

@testset "serialization with lazy generation" begin
    model_def = @bugs begin
        for i in 1:N
            y[i] ~ dnorm(mu, tau)
        end
        mu ~ dnorm(0, 0.001)
        tau ~ dgamma(0.1, 0.1)
    end

    data = (; N=5, y=[1.0, 2.0, 3.0, 4.0, 5.0])

    @testset "log density function is Nothing after compilation (lazy)" begin
        model = compile(model_def, data)

        # Log density function should be Nothing after compilation (lazy)
        @test typeof(model).parameters[7] === Nothing
        @test isnothing(model.log_density_computation_function)

        # Serialize and deserialize
        tmpfile = tempname()
        try
            serialize(tmpfile, model)
            model_restored = deserialize(tmpfile)

            # Verify type parameter F is STILL Nothing after deserialization
            @test typeof(model_restored).parameters[7] === Nothing
            @test isnothing(model_restored.log_density_computation_function)

            # Verify types match exactly
            @test typeof(model) == typeof(model_restored)

            # Verify model works correctly after deserialization (uses UseGraph mode)
            θ = JuliaBUGS.Model.getparams(model)
            logp_original = Base.invokelatest(LogDensityProblems.logdensity, model, θ)
            logp_restored = Base.invokelatest(
                LogDensityProblems.logdensity, model_restored, θ
            )
            @test logp_original ≈ logp_restored
        finally
            rm(tmpfile; force=true)
        end
    end

    @testset "UseGraph and UseGeneratedLogDensityFunction produce same results" begin
        model = compile(model_def, data)

        # Get log density with UseGraph (default)
        θ = JuliaBUGS.Model.getparams(model)
        logp_graph = Base.invokelatest(LogDensityProblems.logdensity, model, θ)

        # Switch to UseGeneratedLogDensityFunction (triggers lazy generation)
        model_gen = JuliaBUGS.Model.set_evaluation_mode(
            model, JuliaBUGS.Model.UseGeneratedLogDensityFunction()
        )

        # Verify log density function was generated
        @test !isnothing(model_gen.log_density_computation_function)

        # Get log density with generated function
        logp_gen = Base.invokelatest(LogDensityProblems.logdensity, model_gen, θ)

        @test logp_graph ≈ logp_gen
    end

    @testset "serialization with generated function (distributed-like scenario)" begin
        model = compile(model_def, data)
        model_gen = JuliaBUGS.Model.set_evaluation_mode(
            model, JuliaBUGS.Model.UseGeneratedLogDensityFunction()
        )

        # Verify it has a generated function (which would break serialization)
        @test !isnothing(model_gen.log_density_computation_function)

        tmpfile = tempname()
        try
            serialize(tmpfile, model_gen)
            model_restored = deserialize(tmpfile)

            # Verification
            @test model_restored.evaluation_mode isa
                JuliaBUGS.Model.UseGeneratedLogDensityFunction
            @test !isnothing(model_restored.log_density_computation_function)

            # The function should be different (re-generated)
            @test model_restored.log_density_computation_function !==
                model_gen.log_density_computation_function

            # Results should be consistent
            θ = JuliaBUGS.Model.getparams(model_gen)
            logp_original = Base.invokelatest(LogDensityProblems.logdensity, model_gen, θ)
            logp_restored = Base.invokelatest(
                LogDensityProblems.logdensity, model_restored, θ
            )
            @test logp_original ≈ logp_restored
        finally
            rm(tmpfile; force=true)
        end
    end
end
