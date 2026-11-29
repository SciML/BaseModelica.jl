using BaseModelica: parse_basemodelica
using OrdinaryDiffEq: ODEProblem, Tsit5, solve
using Test

@testset "When event priority" begin
    function integrate_when(when_body; t0 = 0.0, declarations = "", parameters = [])
        source = """
        //! base 0.1.0
        package 'WhenEvents'
          model 'WhenEvents'
            Real 'x'(start = 0.0, fixed = true);
            Real 'y'(start = 0.0, fixed = true);
            $declarations
          equation
            der('x') = 'y';
            $when_body
          end 'WhenEvents';
        end 'WhenEvents';
        """
        return mktemp() do path, io
            write(io, source)
            close(io)
            sys = parse_basemodelica(path; parser = :antlr)
            u0 = [sys.x => 0.0, sys.y => 0.0]
            append!(u0, [getproperty(sys, name) => value for (name, value) in parameters])
            prob = ODEProblem(sys, u0, (t0, 0.75))
            sol = solve(prob, Tsit5(); abstol = 1.0e-10, reltol = 1.0e-10)
            sol(0.75; idxs = sys.x)
        end
    end

    @testset "Simultaneous branches" begin
        @test integrate_when(
            """
            when time >= 0.5 then
              'y' = 1.0;
            elsewhen 2*time >= 1.0 then
              'y' = 2.0;
            end when;
            """
        ) ≈ 0.25
    end

    @testset "Single branch" begin
        @test integrate_when("when time >= 0.5 then 'y' = 1.0; end when;") ≈ 0.25
    end

    @testset "Later elsewhen while the first condition stays true" begin
        @test integrate_when(
            """
            when time >= 0.5 then
              'y' = 1.0;
            elsewhen time >= 0.625 then
              'y' = 2.0;
            end when;
            """
        ) ≈ 0.375
    end

    @testset "Coincident periodic and continuous triggers" begin
        @test integrate_when(
            """
            when sample(0.0, 0.5) then
              'y' = 1.0;
            elsewhen time >= 0.5 then
              'y' = 2.0;
            end when;
            """
        ) ≈ 0.25
    end

    @testset "Periodic event offset" begin
        @test integrate_when("when sample(0.125, 0.5) then 'y' = 1.0; end when;") ≈ 0.625
        @test integrate_when("when sample(0.125, 0.5) then 'y' = pre('y') + 1; end when;"; t0 = 0.25) ≈ 0.125
        @test integrate_when(
            "when sample('offset', 'interval') then 'y' = 1.0; end when;";
            declarations = "parameter Real 'offset' = 0.0; parameter Real 'interval' = 0.5;",
            parameters = [:offset => 0.125]
        ) ≈ 0.625
        @test integrate_when("when sample(0.5, 0.25) then 'y' = 1.0; end when;") ≈ 0.25
    end

    @testset "Falling edge leaves the branch assignment alone" begin
        @test integrate_when(
            """
            when (time - 0.5)*(0.625 - time) >= 0.0 then
              'y' = pre('y') + 1.0;
            elsewhen time >= 1.0 then
              'y' = 2.0;
            end when;
            """
        ) ≈ 0.25
    end
end
