using JuliaBUGS: CollectVariables, DataTransformation, CheckRepeatedAssignments
using JuliaBUGS: is_resolved
using JuliaBUGS: is_specified_by_data, is_partially_specified_as_data
using JuliaBUGS.Parser: bugs_top

@testset "CollectVariables Error Cases" begin
    # assign to data
    model_def = bugs_top(:(
        begin
            b = a
        end
    ))
    data = (b=[1, 2],)
    @test_throws ErrorException JuliaBUGS.determine_array_sizes(model_def, data)

    model_def = bugs_top(:(
        begin
            x[1:3] = y[1:3]
        end
    ))
    data = (x=[1, missing, missing], y=[1, 2, 3])
    @test_throws ErrorException JuliaBUGS.determine_array_sizes(model_def, data)

    # partially specified as data
    model_def = bugs_top(:(
        begin
            x[1:3] ~ dmnorm(y[1:3], E[:, :])
        end
    ))
    data = (x=[1, missing, missing], y=[1, 2, 3], E=[1 0 0; 0 1 0; 0 0 1])
    @test_throws ErrorException JuliaBUGS.determine_array_sizes(model_def, data)

    # check access data array out-of-bound
    model_def = bugs_top(:(
        begin
            x[4] = 2
        end
    ))
    data = (x=[1, 2, 3],)
    @test_throws BoundsError JuliaBUGS.determine_array_sizes(model_def, data)
end

@testset "is_specified_by_data" begin
    data = (a=2, b=[1, 2, 3], c=[1, 2, missing], d=[missing, missing, missing])

    # a is data
    @test is_specified_by_data(data, :a)
    # c is Array, but no indices
    @test_throws ErrorException is_specified_by_data(data, :c)
    # index doesn't contain UnitRange
    @test is_specified_by_data(data, :b, 1)
    @test !is_specified_by_data(data, :d, 1)
    @test is_specified_by_data(data, :c, 1)
    @test !is_specified_by_data(data, :c, 3)
    # index contains UnitRange
    @test is_specified_by_data(data, :b, 1:2)
    @test is_specified_by_data(data, :c, 1:2)
    @test is_specified_by_data(data, :c, 2:3)
    @test !is_specified_by_data(data, :d, 1:2)

    @test !is_partially_specified_as_data(data, :c, 1:2)
    @test is_partially_specified_as_data(data, :c, 2:3)
    @test !is_partially_specified_as_data(data, :b, 1:2)
    @test !is_partially_specified_as_data(data, :d, 1:2)
end

@testset "Constant propagation" begin
    model_def = bugs_top(:(
        begin
            a = b + 1
            c = d[1] + e[2]
            d[1] = a * 2
        end
    ))
    data = (b=1, e=[1, 2])

    non_data_scalars, non_data_array_sizes = JuliaBUGS.determine_array_sizes(
        model_def, data
    )

    eval_env = JuliaBUGS.create_eval_env(non_data_scalars, non_data_array_sizes, data)

    pass = DataTransformation(eval_env, false, Ref(false))
    JuliaBUGS.analyze_block(pass, model_def)
    (; new_value_added, env) = pass
    @test new_value_added == true
    @test env[:a] == 2

    pass = DataTransformation(env, false, Ref(true))
    JuliaBUGS.analyze_block(pass, model_def)
    (; new_value_added, env) = pass
    @test new_value_added == true
    @test env[:c] == 6

    pass = DataTransformation(env, false, Ref(true))
    JuliaBUGS.analyze_block(pass, model_def)
    (; new_value_added, env) = pass
    @test new_value_added == false
end

@testset "CheckRepeatedAssignments" begin
    @testset "Logical definitions in a partially supplied array" begin
        data = (; x=Union{Missing,Float64}[missing, 2.0])
        logical = @bugs begin
            a ~ dnorm(0, 1)
            x[1] = a
            x[2] ~ dnorm(x[1], 1)
        end
        g = compile(logical, data, (; a=1.0))
        @test length(JuliaBUGS.model_parameters(g)) == 1
        @test ismissing(data.x[1])
        folded = @bugs begin
            x[1] = x[2] + 1
            x[1] ~ dnorm(0, 1)
        end
        t = compile(folded, data)
        @test t.evaluation_env.x == [3.0, 2.0]
        @test isempty(JuliaBUGS.model_parameters(t))
        @test ismissing(data.x[1])
        for stmt in (:(x[1] = 2a), :(x[1] ~ dnorm(0, 1)), :(x[2] = a))
            conflict = deepcopy(logical.model_def)
            push!(conflict.args, stmt)
            @test_throws ErrorException compile(conflict, data, (; a=1.0))
        end
    end

    @testset "with Leuk" begin
        model_def = JuliaBUGS.BUGSExamples.leuk.model_def
        data = JuliaBUGS.BUGSExamples.leuk.data
        inits = JuliaBUGS.BUGSExamples.leuk.inits

        scalars, array_sizes = JuliaBUGS.determine_array_sizes(model_def, data)

        pass = JuliaBUGS.CheckRepeatedAssignments(model_def, data, array_sizes)
        JuliaBUGS.analyze_block(pass, model_def)
        repeat_scalars, suspect_arrays = JuliaBUGS.post_process(pass)

        @test isempty(repeat_scalars)
        @test collect(keys(suspect_arrays)) == [:dN]
    end

    @testset "error cases" begin
        data = (;)

        @testset "repeated scalar logical assignment" begin
            model_def = bugs_top(:(
                begin
                    a = 1
                    a = 2
                end
            ))
            @test_throws ErrorException JuliaBUGS.determine_array_sizes(model_def, data)
        end

        @testset "repeated scalar stochastic assignment" begin
            model_def = bugs_top(:(
                begin
                    a ~ Normal(0, 1)
                    a ~ Normal(0, 2)
                end
            ))
            @test_throws ErrorException JuliaBUGS.determine_array_sizes(model_def, data)
        end

        @testset "repeated array element assignment" begin
            model_def = bugs_top(:(
                begin
                    x[1] = 1
                    x[1] = 2
                end
            ))
            scalars, array_sizes = JuliaBUGS.determine_array_sizes(model_def, data)
            @test_throws ErrorException JuliaBUGS.check_repeated_assignments(
                model_def, data, array_sizes
            )
        end

        @testset "repeated array assignment with range" begin
            model_def = bugs_top(:(
                begin
                    x[1] = 1
                    for i in 1:2
                        x[i:(i + 1)] = i
                    end
                end
            ))
            scalars, array_sizes = JuliaBUGS.determine_array_sizes(model_def, data)
            @test_throws ErrorException JuliaBUGS.check_repeated_assignments(
                model_def, data, array_sizes
            )
        end

        @testset "repeated array assignment with range" begin
            model_def = bugs_top(:(
                begin
                    x[1] ~ Normal(0, 1)
                    x[1:2] ~ MvNormal(a[:], b[:, :])
                end
            ))
            data = (a=[1, 2], b=[1 0; 0 1])
            scalars, array_sizes = JuliaBUGS.determine_array_sizes(model_def, data)
            @test_throws ErrorException JuliaBUGS.check_repeated_assignments(
                model_def, data, array_sizes
            )
        end
    end
end

@testset "lower bound greater than upper bound" begin
    model_def = @bugs begin
        for i in 2:1
            a[i] ~ dnorm(0, 1)
        end
    end
    data = (;)
    @test_warn "In BUGS, if the lower bound of for loop is greater than the upper bound, the loop will be skipped." compile(
        model_def, data, (;)
    )
    model = compile(model_def, data, (;))
    @test length(model.graph_evaluation_data.sorted_parameters) == 0
end

@testset "compile corner cases" begin
    @testset "test variables exist on the left hand side of the both kinds of assignment" begin
        @testset "not transformed variable, so error" begin
            ex = @bugs begin
                a ~ Normal(0, 1)
                b = a
                b ~ Normal(0, 1)
            end
            @test_throws ErrorException compile(ex, (;), (;))
        end

        @testset "transformed variable, so no error" begin
            ex = @bugs begin
                a ~ Normal(0, 1)
                b = a
                b ~ Normal(0, 1)
            end
            compile(ex, (; a=1), (;))
        end
    end

    @testset "assign array variable to another array variable" begin
        model = compile(
            (@bugs begin
                b[1:2] ~ dmnorm(μ[:], σ[:, :])
                a[1:2] = b[:]
            end), (; μ=[0, 1], σ=[1 0; 0 1]), (;)
        )
    end
end

@testset "error messages on undeclared variables" begin
    @testset "same variable names refer to both scalar and array" begin
        model_def = @bugs begin
            x[1] ~ dnorm(0, 1)
            y ~ dnorm(x, 1)
        end
        @test_throws ErrorException compile(model_def, (;))
    end

    @testset "undeclared scalar variable" begin
        model_def = @bugs begin
            x[1] ~ dnorm(0, 1)
            y ~ dnorm(x[1], z)
        end
        @test_throws ErrorException compile(model_def, (;))
    end
    @testset "undeclared array variable" begin
        model_def = @bugs begin
            x[1] ~ dnorm(0, 1)
            y ~ dnorm(0, x[2])
        end
        @test_throws ErrorException compile(model_def, (;))

        model_def = @bugs begin
            x[2] ~ dnorm(0, 1)
            y ~ dnorm(x[1], 0)
        end
        @test_throws ErrorException compile(model_def, (;))

        model = @bugs begin
            x = sum(y[1:2])
            y[1] ~ dnorm(0, 1)
        end
        @test_throws ErrorException compile(model, (;))
    end
end

@testset "Lexical loop bindings and nested selectors" begin
    density(m) = LogDensityProblems.logdensity(m, JuliaBUGS.getparams(m))
    plan(m) = JuliaBUGS.set_evaluation_mode(m, JuliaBUGS.UseGraphPlan())

    @testset "A self-read is different from a possible index" begin
        scalar = @bugs begin
            x ~ dnorm(x, 1)
        end
        @test_throws ArgumentError compile(scalar, (;), (; x=1.0))
        indexed = @bugs begin
            x[1] ~ dnorm(0, 1)
            x[2] ~ dnorm(sum(x[1:2]), 1)
        end
        @test_throws ArgumentError compile(indexed, (;), (; x=[1.0, 2.0]))
        dynamic = @bugs begin
            z ~ dcat(p[1:2])
            x[1] ~ dnorm(0, 1)
            x[2] ~ dnorm(0, 1)
            x[3] ~ dnorm(x[z], 1)
            y ~ dnorm(x[3], 1)
        end
        graph = compile(dynamic, (; p=[0.3, 0.7], y=1.0), (; z=1, x=[1.0, 2.0, 3.0]))
        @test graph.g[@varname(x[3])].may_read_initial
        planned = plan(graph)
        _, copies = JuliaBUGS.Model._plan_workspace(planned, (:x,))
        @test copies == (:x,)
        @test density(planned) ≈ density(graph)
    end

    @testset "A counter shadows a data name only inside its loop" begin
        # The last statement has the same syntax but reads i from the data.
        def = @bugs begin
            for i in 1:3
                y[i] ~ dnorm(i, 1)
            end
            y[i] ~ dnorm(i, 1)
        end
        graph = compile(def, (; i=4, y=[1.0, 2.0, 3.0, 4.0]))
        @test density(graph) ≈ -2log(2π)
        @test density(plan(graph)) ≈ -2log(2π)
    end

    @testset "Only reachable fixed-table values can be read" begin
        # A dependency on every x would introduce the false edge x[4] -> x[3].
        def = @bugs begin
            z ~ dcat(p[1:2])
            x[1] ~ dnorm(0, 1)
            x[2] ~ dnorm(0, 1)
            x[3] ~ dnorm(x[b[z]], 1)
            x[4] ~ dnorm(x[3], 1)
            y ~ dnorm(x[4], 1)
        end
        x = [1.0, 2.0, 3.0, 4.0]
        for z in (1, 2)
            data = (; p=[0.2, 0.8], b=[2, 1], y=2.0)
            graph = compile(def, data, (; z, x))
            @test Set(MetaGraphsNext.inneighbor_labels(graph.g, @varname(x[3]))) ==
                Set([@varname(z), @varname(x[1]), @varname(x[2])])
            residuals = (x[1], x[2], x[3] - x[data.b[z]], x[4] - x[3], data.y - x[4])
            expected = log(data.p[z]) - (5log(2π) + sum(abs2, residuals)) / 2
            @test density(graph) ≈ expected
            @test density(plan(graph)) ≈ expected
        end
    end

    @testset "Two subscripts with one common selector" begin
        paired = @bugs begin
            z ~ dcat(p[1:2])
            a[1, 2] ~ dnorm(0, 1)
            a[2, 1] ~ dnorm(0, 1)
            m ~ dnorm(a[b[z], c[z]], 1)
            a[1, 1] ~ dnorm(m, 1)
            a[2, 2] ~ dnorm(m, 1)
            y ~ dnorm(a[1, 1] + a[2, 2], 1)
        end
        # The third position in c has no counterpart in b. A read of
        # either diagonal element would form a cycle.
        data = (; p=[0.7, 0.3], y=0.2, b=[2, 1], c=[1, 2, 1])
        a = [1.0 2.0; 3.0 4.0]
        m = -1.0
        for z in 1:2
            graph = compile(paired, data, (; z, a, m))
            @test Set(MetaGraphsNext.inneighbor_labels(graph.g, @varname(m))) ==
                Set([@varname(z), @varname(a[1, 2]), @varname(a[2, 1])])
            r = (
                a[1, 2],
                a[2, 1],
                m - a[data.b[z], data.c[z]],
                a[1, 1] - m,
                a[2, 2] - m,
                data.y - a[1, 1] - a[2, 2],
            )
            expected = log(data.p[z]) - (6log(2π) + sum(abs2, r)) / 2
            @test density(plan(graph)) ≈ density(graph) ≈ expected
        end
        # z=1 selects a valid cell, yet z=2 would require a diagonal.
        @test_throws "contains at least one loop" compile(
            paired, (; data..., c=[1, 1]), (; z=1, a, m)
        )

        subscripts = @bugs begin
            for i in 1:2
                z[i] ~ dcat(p[1:2])
                for j in 1:2
                    a[i, j] ~ dnorm(0, 1)
                end
                y[i] ~ dnorm(a[z[i], z[i]], 1)
            end
            v ~ dnorm(a[z[1], z[2]], 1)
            w ~ dnorm(a[z[1], b[z[1]]], 1)
        end
        graph = compile(
            subscripts, (; data..., y=[0.4, 0.8], v=0.9, w=0.3), (; a, z=[1, 2])
        )
        parents(vn) = Set(MetaGraphsNext.inneighbor_labels(graph.g, vn))
        for i in 1:2
            @test parents(@varname(y[i])) ==
                Set([@varname(z[i]), @varname(a[1, 1]), @varname(a[2, 2])])
        end
        @test parents(@varname(v)) == Set([
            @varname(z[1]),
            @varname(z[2]),
            @varname(a[1, 1]),
            @varname(a[1, 2]),
            @varname(a[2, 1]),
            @varname(a[2, 2])
        ])
        @test parents(@varname(w)) ==
            Set([@varname(z[1]), @varname(a[1, 2]), @varname(a[2, 1])])
        @test density(plan(graph)) ≈ density(graph)
    end

    @testset "An observed index table can change" begin
        def = @bugs begin
            z ~ dcat(p[1:2])
            for i in 1:2
                b[i] ~ dcat(p[1:2])
                x[i] ~ dnorm(0, 1)
            end
            y ~ dnorm(x[b[z]], 1)
        end
        graph = compile(def, (; p=[0.5, 0.5], b=[1, 1], y=0.0), (; z=2, x=[1.0, 2.0]))
        parents = Set(MetaGraphsNext.inneighbor_labels(graph.g, @varname(y)))
        @test @varname(x[2]) in parents
        planned = plan(graph)
        before = density(planned)
        updated = JuliaBUGS.set_observed_values!(planned, Dict(@varname(b[2]) => 2))
        @test density(updated) ≈ before - 1.5
    end

    @testset "Nested table images retain only reachable rows and columns" begin
        def = @bugs begin
            z ~ dcat(p[1:2])
            k ~ dcat(p[1:2])
            x[1] ~ dnorm(0, 1)
            x[2] ~ dnorm(0, 1)
            x[3] ~ dnorm(x[b[c[z], k]], 1)
            x[4] ~ dnorm(x[3], 1)
            y ~ dnorm(x[4], 1)
        end
        x = [1.0, 2.0, 3.0, 4.0]
        for z in (1, 2)
            # Row three and column two would introduce x[4] -> x[3].
            data = (; p=[0.3, 0.7], k=1, c=[2, 1], b=[2 4; 1 4; 4 4], y=1.0)
            graph = compile(def, data, (; z, x))
            parents = Set(MetaGraphsNext.inneighbor_labels(graph.g, @varname(x[3])))
            @test parents == Set([@varname(z), @varname(x[1]), @varname(x[2])])
            data.b[1, 1] = 4
            data.c[1] = 3
            @test graph.evaluation_env.b[1, 1] == 2
            @test graph.evaluation_env.c[1] == 2
            expected =
                log(data.p[z] * data.p[1]) - (5log(2π) + 1 + 4 + (3 - z)^2 + 1 + 9) / 2
            @test density(graph) ≈ expected
            m = plan(graph)
            @test density(m) ≈ expected
            @test_throws ArgumentError JuliaBUGS.set_observed_values!(
                m, Dict(@varname(k) => 2)
            )
        end
    end

    @testset "An observed index used at compile time determines the target" begin
        def = @bugs begin
            z ~ dcat(p[1:2])
            x[1] ~ dnorm(0, 1)
            x[2] ~ dnorm(0, 1)
            y[1] ~ dnorm(x[z], 1)
        end
        example(z) = compile(def, (; z, p=[0.5, 0.5], y=[0.0]), (; x=[1.0, 2.0]))
        graph = example(1)
        @test JuliaBUGS.model_parameters(graph) == [@varname(x[1])]
        @test JuliaBUGS.model_parameters(example(2)) == [@varname(x[2])]
        for Mode in (
            JuliaBUGS.UseGraph,
            JuliaBUGS.UseGraphPlan,
            JuliaBUGS.UseGeneratedLogDensityFunction,
        )
            m = JuliaBUGS.set_evaluation_mode(graph, Mode())
            @test m.evaluation_mode isa Mode
            @test_throws ArgumentError JuliaBUGS.set_observed_values!(
                m, Dict(@varname(y[1]) => 4.0, @varname(z) => 2)
            )
            @test m.evaluation_env.y == [0.0]
            @test JuliaBUGS.set_observed_values!(
                m, Dict(@varname(z) => 1)
            ).evaluation_env.z == 1
        end
    end

    @testset "Changing an observation refreshes its folded dependents" begin
        def = @bugs begin
            for i in 1:2
                d[i] ~ dnorm(0, 1)
            end
            shift = d[1] + 1
            z ~ dnorm(shift, 1)
        end
        fresh = compile(def, (; d=[3.0, 2.0], z=1.0))
        graph = compile(def, (; d=[1.0, 2.0], z=1.0))
        for Mode in (
            JuliaBUGS.UseGraph,
            JuliaBUGS.UseGraphPlan,
            JuliaBUGS.UseGeneratedLogDensityFunction,
        )
            base = JuliaBUGS.set_evaluation_mode(graph, Mode())
            updated = JuliaBUGS.set_observed_values!(base, Dict(@varname(d[1]) => 3.0))
            @test updated.evaluation_mode isa Mode
            @test updated.evaluation_env.shift == 4.0
            @test density(updated) ≈ density(fresh)
            @test base.evaluation_env.shift == 2.0
            @test base.evaluation_env.d == [1.0, 2.0]
        end
        m = plan(graph)
        @test JuliaBUGS.set_observed_values!(
            m, Dict(@varname(d[2]) => 0.0)
        ).evaluation_env.d == [1.0, 0.0]
    end
end
