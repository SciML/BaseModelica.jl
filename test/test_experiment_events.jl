using BaseModelica
using OrdinaryDiffEq
using Test

# `y` stays algebraic and depends on `q`, so the event is an implicit solve over a zero-length
# time span. Analytically q jumps from 1 to 2 at te and y = sqrt(t + q).
event_model(te) = """
package 'ExperimentEvent'
  model 'ExperimentEvent'
    Real 'x'(start = 0.0, fixed = true);
    Real 'y'(start = 1.0);
    discrete Real 'q'(start = 1.0, fixed = true);
  equation
    der('x') = 'q';
    'y' * 'y' = time + 'q';
    when time > $te then
      'q' = pre('q') + 1.0;
    end when;
  annotation(experiment(StartTime = 0.0, StopTime = 1.0, Tolerance = 1e-6, Interval = 0.1));
  end 'ExperimentEvent';
end 'ExperimentEvent';
"""

# te = 0.5 lies on the output grid, te = 0.55 between two grid points.
@testset "Experiment Interval with an implicit event" begin
    @testset "$parser, te = $te" for parser in (:julia, :antlr), te in (0.5, 0.55)
        path = joinpath(mktempdir(), "ExperimentEvent.bmo")
        write(path, event_model(te))
        prob = create_odeproblem(path; parser)
        sol = solve(prob)
        sys = prob.f.sys

        @test sol.retcode == ReturnCode.Success
        grid = 0.0:0.1:1.0
        @test all(t -> any(≈(t), sol.t), grid)
        @test all(t -> any(≈(t), grid) || t ≈ te, sol.t)

        event_saves = findall(≈(te), sol.t)
        @test length(event_saves) == 2
        @test sol[sys.q] == [1.0, 2.0]
        @test sol[sys.y][event_saves] ≈ [sqrt(te + 1), sqrt(te + 2)] rtol = 1.0e-6
        @test sol[sys.x][end] ≈ 2 - te rtol = 1.0e-6
        @test sol[sys.y][end] ≈ sqrt(3) rtol = 1.0e-6
    end
end
