using BaseModelica: BaseModelica, parse_basemodelica
using OrdinaryDiffEq: ODEProblem, Tsit5, solve
using Test

function import_clock_model(source)
    return mktemp() do path, io
        write(io, source)
        close(io)
        parse_basemodelica(path)
    end
end

function clock_solution(source; tspan = (0.0, 0.35))
    sys = import_clock_model(source)
    sol = solve(ODEProblem(sys, [], tspan), Tsit5(); abstol = 1.0e-10, reltol = 1.0e-10)
    return sys, sol
end

@testset "Periodic clock partitions" begin
    fixture = read(joinpath(pkgdir(BaseModelica), "test", "testfiles", "RealSample.bmo"), String)
    rhs = "previous('y') + 1.0"
    times = [0.05, 0.15, 0.25]

    @testset "RealSample" begin
        sys, sol = clock_solution(fixture)
        @test [sol(t; idxs = sys.y) for t in times] ≈ [1, 2, 3]
        @test all(t -> any(≈(t), sol.t), [0.1, 0.2, 0.3])

        @test [sol(t; idxs = sys.y) for t in (0.099, 0.101)] ≈ [1, 2]
        sys, sol = clock_solution(fixture; tspan = (0.0, 0.3))
        @test sol(0.3; idxs = sys.y) ≈ 4
        sys, sol = clock_solution(fixture; tspan = (0.125, 0.375))
        @test [sol(t; idxs = sys.y) for t in (0.13, 0.23, 0.33)] ≈ [1, 2, 3]

    end

    @testset "Held output" begin
        held = replace(
            fixture, "  equation\n  partition" =>
                "    Real 'held';\n  equation\n    'held' = hold('y');\n  partition"
        )
        sys, sol = clock_solution(held)
        @test [sol(t; idxs = sys.held) for t in times] ≈ [1, 2, 3]
        integral = replace(
            held, "Real 'held';" => "Real 'held'(start = 0.0, fixed = true);",
            "'held' = hold" => "der('held') = hold"
        )
        sys, sol = clock_solution(integral)
        @test [sol(t; idxs = sys.held) for t in times] ≈ [0.05, 0.2, 0.45]
    end

    @testset "Nested previous in $expr" for (expr, start, values) in [
            ("abs(previous('y')) + 1.0", -2, [3, 4, 5]),
            ("previous('y')^2 + 1.0", 0, [1, 2, 5]),
        ]
        sys, sol = clock_solution(replace(fixture, rhs => expr, "start = 0.0" => "start = $start"))
        @test [sol(t; idxs = sys.y) for t in times] ≈ values
    end

    @testset "Clocked Real power $expr" for (expr, value) in [("2^(-1)", 0.5), ("2^63", 9_223_372_036_854_775_808.0)]
        sys, sol = clock_solution(replace(fixture, rhs => expr))
        @test sol(0.05; idxs = sys.y) == value
    end

    @testset "Clocked reference and argument syntax" begin
        @test_throws "array subscript" import_clock_model(replace(fixture, "clock = 'c'" => "clock = 'c'[1]"))
        for args in ["function F(), 'y'", "'y', function F()"]
            @test_throws "partial function" import_clock_model(replace(fixture, "previous('y')" => "previous($args)"))
        end
    end

    @testset "Named sample at two rates" begin
        source = """
        //! base 0.1.0
        package 'Rates'
          model 'Rates'
            Real 'x'(start = 0.0, fixed = true);
            Real 'y';
            Real 'z';
          equation
            der('x') = 1.0;
          partition
            Clock 'fast' = Clock(0.1);
            Clock 'slow' = Clock(0.2);
            subpartition (clock = 'fast')
            equation 'y' = sample('x', 'fast');
            subpartition (clock = 'slow')
            equation 'z' = sample('x', 'slow');
          end 'Rates';
        end 'Rates';
        """
        sys, sol = clock_solution(source)
        @test [sol(t; idxs = sys.y) for t in times] ≈ [0, 0.1, 0.2]
        @test [sol(t; idxs = sys.z) for t in times] ≈ [0, 0, 0.2]
        sys, sol = clock_solution(replace(source, "sample('x', 'slow')" => "sample('x')"))
        @test [sol(t; idxs = sys.z) for t in times] ≈ [0, 0, 0.2]
        held_source = replace(
            source, "der('x') = 1.0;" => "'x' = hold('y');",
            "sample('x', 'fast')" => "previous('y') + 1.0"
        )
        @test_throws "explicit continuous ODE state" import_clock_model(held_source)
        @test_throws "differs from subpartition clock" import_clock_model(replace(source, "sample('x', 'slow')" => "sample('x', 'fast')"))
        @test_throws "unknown clock" import_clock_model(replace(source, "sample('x', 'slow')" => "sample('x', 'missing')"))
    end

    @testset "Rational interval $clock" for (clock, values) in [
            ("Clock(1, 10)", [1, 2, 3]), ("Clock(2, 10)", [1, 1, 2]),
        ]
        sys, sol = clock_solution(replace(fixture, "Clock(0.1)" => clock))
        @test [sol(t; idxs = sys.y) for t in times] ≈ values
    end
    @testset "Exact rational period" begin
        source = replace(fixture, "Clock(0.1)" => "Clock(1, 10)")
        ast = BaseModelica.antlr_tree_to_ast(BaseModelica.parse_with_antlr(source))
        partition = only(ast.model.long_class_specifier.composition.base_partitions)
        @test BaseModelica.eval_AST(only(partition.clock_clauses).expression).dt === 1 // 10
    end
    @testset "Invalid rational clock $clock" for clock in ["Clock(1.5, 10)", "Clock(1.0, 10)", "Clock(1, 0)", "Clock(1, 2.5)"]
        @test_throws "positive integers" import_clock_model(replace(fixture, "Clock(0.1)" => clock))
    end

    @testset "Unsupported clocked bodies" begin
        body = "equation\n      'y' = $rhs;"
        for replacement in ["algorithm 'y' := $rhs;", "equation 'y' = 0.0; algorithm 'y' := $rhs;"]
            @test_throws "clocked algorithm" import_clock_model(replace(fixture, body => replacement))
        end
        @test_throws "clocked equation" import_clock_model(replace(fixture, body => "equation if time > 0 then 'y' = 1; else 'y' = 0; end if;"))
    end
end
