using Test, BaseModelica, ModelingToolkit, OrdinaryDiffEq

function review_model(body)
    path = tempname() * ".bmo"
    write(path, "//! base 0.1.0\npackage 'Review'\nmodel 'Review'\n$body\nend 'Review';\nend 'Review';\n")
    return path
end

@testset "Exactly zero relation guards ($parser, $expression)" for
        parser in (:julia, :antlr),
        (expression, changes_threshold, before, after) in (
            ("'x' > 0.5 and 'z' >= 0.0", false, false, true),
            ("'x' > 0.5 or 'z' < 0.0", false, false, true),
            ("not ('x' <= 0.5 or 'z' < 0.0)", false, false, true),
            ("'x' > 0.25 and 'z' >= 'threshold'", true, false, true),
            ("'x' <= 0.25 or 'z' < 'threshold'", true, true, false),
            ("not ('x' <= 0.25 or 'z' < 'threshold')", true, false, true),
        )
    # Keep each model small: the Julia parser explores declaration ambiguities.
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      Real 'z'(start = 0.0, fixed = true);
      $(changes_threshold ? "discrete Real 'threshold'(start = 1.0, fixed = true);" : "")
      Boolean 'b';
    equation
      der('x') = 1.0;
      der('z') = 0.0;
      'b' = $expression;
      $(changes_threshold ? "when 'x' > 0.5 then 'threshold' = 0.0; end when;" : "")
    """)
    sys = parse_basemodelica(path; parser)
    sol = solve(ODEProblem(sys, [], (0.0, 1.0)), Tsit5(); dtmax = 0.1)
    @test sol.retcode == ReturnCode.Success
    @test sol(0.2; idxs = sys.b) == before
    @test sol(0.8; idxs = sys.b) == after
end

@testset "Exactly zero lowered guard ($parser)" for parser in (:julia, :antlr)
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      Real 'z'(start = 0.0, fixed = true);
      Real 'y';
    equation
      der('x') = 1.0;
      der('z') = 0.0;
      'y' = if 'x' > 0.5 and 'z' >= 0.0 then 1.0 else 0.0;
    """)
    sys = parse_basemodelica(path; parser)
    sol = solve(ODEProblem(sys, [], (0.0, 1.0)), Tsit5(); dtmax = 0.1)
    @test sol.retcode == ReturnCode.Success
    @test iszero(sol(0.2; idxs = sys.y))
    @test isone(sol(0.8; idxs = sys.y))
end

@testset "Small relation guards after a discrete change ($parser)" for parser in (:julia, :antlr)
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      discrete Real 'threshold'(start = 1e-10, fixed = true);
      Boolean 'b_and'; Boolean 'b_or'; Boolean 'b_not';
    equation
      der('x') = 1.0;
      'b_and' = 'x' > 0.25 and (time + 1.0)*1e-12 < 'threshold';
      'b_or' = 'x' <= 0.25 or (time + 1.0)*1e-12 > 'threshold';
      'b_not' = not ('x' <= 0.25 or (time + 1.0)*1e-12 > 'threshold');
      when 'x' > 0.5 then 'threshold' = 1e-13; end when;
    """)
    sys = parse_basemodelica(path; parser)
    sol = solve(ODEProblem(sys, [], (0.0, 1.0)), Tsit5(); dtmax = 0.1)
    @test sol.retcode == ReturnCode.Success
    for sym in (sys.b_and, sys.b_not)
        @test isone(sol(0.4; idxs = sym))
        @test iszero(sol(0.6; idxs = sym))
    end
    @test iszero(sol(0.4; idxs = sys.b_or))
    @test isone(sol(0.6; idxs = sys.b_or))
end

@testset "Representable sample ticks at large absolute time ($parser)" for parser in (:julia, :antlr)
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      discrete Integer 'n'(start = 0, fixed = true);
      discrete Integer 'm'(start = 0, fixed = true);
    equation
      der('x') = 0.0;
      when sample(0.0, 0.0009765625) then 'n' = pre('n') + 1; end when;
      when sample(0.0, 0.001953125) then 'm' = pre('m') + 1; end when;
    """)
    sys = parse_basemodelica(path; parser)
    start, period = 2.0^40, 2.0^-10
    prob = ODEProblem(sys, [], (start, start + 8period))
    for trial in 1:3
        problem = trial == 3 ? remake(prob) : prob
        sol = solve(problem, Tsit5(); dt = period, adaptive = false)
        @test sol.retcode == ReturnCode.Success
        @test last(sol.ps[sys.n]) == 9
        @test last(sol.ps[sys.m]) == 5
    end
end

@testset "Decimal sample starts ($parser)" for parser in (:julia, :antlr)
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      discrete Integer 'n'(start = 0, fixed = true);
    equation
      der('x') = 1.0;
      when sample(0.0, 0.1) then 'n' = pre('n') + 1; end when;
    """)
    sys = parse_basemodelica(path; parser)
    prob = ODEProblem(sys, [], (0.0, 0.35))
    for (start, stop, count) in (
            (0.0, 0.35, 4), (0.05, 0.36, 3), (0.3, 0.65, 4),
            (2.3, 2.65, 4), (0.35, 0.66, 3),
        )
        # Exercise normal adaptive stepping and remade time spans, including
        # starts on decimal ticks and starts strictly between ticks.
        sol = solve(remake(prob; tspan = (start, stop)), Tsit5())
        @test sol.retcode == ReturnCode.Success
        @test last(sol.ps[sys.n]) == count
    end
end

@testset "Small relation operands ($parser, $expression)" for parser in (:julia, :antlr),
        expression in (
            "'x' > 0.5 or (time + 1.0)*1e-12 > 1e-10",
            "'x' > 0.5 and (time + 1.0)*1e-12 < 1e-10",
            "not ('x' <= 0.5 or (time + 1.0)*1e-12 > 1e-10)",
            "'x' > 0.5 and -(time + 1.0)*1e-12 < 0.0",
            "'x' > 0.5 or (time + 1.0)*1e-12 < 0.0",
            "not ('x' <= 0.5 or -(time + 1.0)*1e-12 > 0.0)",
        )
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      Boolean 'b';
    equation
      der('x') = 1.0;
      'b' = $expression;
    """)
    sys = parse_basemodelica(path; parser)
    sol = solve(ODEProblem(sys, [], (0.0, 1.0)), Tsit5(); dtmax = 0.1)
    @test sol.retcode == ReturnCode.Success
    @test iszero(sol(0.4; idxs = sys.b))
    @test isone(sol(0.6; idxs = sys.b))
    @test isone(sol(0.9; idxs = sys.b))
end
