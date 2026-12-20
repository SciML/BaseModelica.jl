using Test, BaseModelica, ModelingToolkit, OrdinaryDiffEq

function review_model(body)
    path = tempname() * ".bmo"
    write(path, "//! base 0.1.0\npackage 'Review'\nmodel 'Review'\n$body\nend 'Review';\nend 'Review';\n")
    return path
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

@testset "Decisive Boolean operand wins over near-zero relation ($parser)" for parser in (:julia, :antlr)
    path = review_model("""
      Real 'x'(start = 0.0, fixed = true);
      Boolean 'b';
    equation
      der('x') = 1.0;
      'b' = 'x' > 0.5 or (time + 1.0)*1e-12 > 1e-10;
    """)
    sys = parse_basemodelica(path; parser)
    sol = solve(ODEProblem(sys, [], (0.0, 1.0)), Tsit5(); dtmax = 0.1)
    @test sol.retcode == ReturnCode.Success
    @test iszero(sol(0.4; idxs = sys.b))
    @test isone(sol(0.6; idxs = sys.b))
end
