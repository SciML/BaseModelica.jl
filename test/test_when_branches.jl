using Test
using ModelingToolkit
import BaseModelica as BM

@testset "When branch equations" begin
    source = """
    //! base 0.1.0
    package 'WhenBranches'
      model 'WhenBranches'
        Real 'x';
        Real 'y';
      equation
        when time >= 0.5 then
          'x' = 1.0;
          'y' = 2.0;
        elsewhen time >= 1.0 then
          'y' = 3.0;
          'x' = 4.0;
        end when;
      end 'WhenBranches';
    end 'WhenBranches';
    """
    composition(package) = package.model.long_class_specifier.composition
    reference_name(reference) = only(reference.ref_list).name
    for parser in (:antlr, :julia)
        @testset "$parser" begin
            package = if parser == :antlr
                BM.antlr_tree_to_ast(BM.parse_with_antlr(source))
            else
                BM.julia_parse_str(source)
            end
            equation = only(composition(package).equations)
            when = parser == :antlr ? equation : equation.equation.lhs
            @test [condition.right.val for condition in when.whens] == [0.5, 1.0]
            @test [length(branch isa AbstractVector ? branch : [branch]) for branch in when.thens] == [2, 2]
            @test [
                [reference_name(eq.equation.lhs) for eq in (branch isa AbstractVector ? branch : [branch])]
                    for branch in when.thens
            ] == [["x", "y"], ["y", "x"]]
        end
    end
end

@testset "Single when assignment" begin
    path = joinpath(pkgdir(BM), "test", "testfiles", "WhenEquation.bmo")
    composition(package) = package.model.long_class_specifier.composition
    reference_name(reference) = only(reference.ref_list).name
    for parser in (:antlr, :julia)
        package = parser == :antlr ? BM.parse_file_antlr(path) : BM.parse_file_julia(path)
        equation = only(composition(package).equations)
        when = parser == :antlr ? equation : equation.equation.lhs
        branch = only(when.thens)
        equations = branch isa AbstractVector ? branch : [branch]
        @test [reference_name(eq.equation.lhs) for eq in equations] == ["T_start"]
    end
end

@testset "Decorated when conditions" begin
    composition(package) = package.model.long_class_specifier.composition
    reference_name(reference) = only(reference.ref_list).name
    for (when_dec, elsewhen_dec) in ((" @1", " @2"), ("", " @2"))
        @testset "decorations ($when_dec, $elsewhen_dec)" begin
            source = """
            //! base 0.1.0
            package 'DecoratedWhenBranches'
              model 'DecoratedWhenBranches'
                Real 'x'(fixed = true, start = 0.0);
                Real 'y'(fixed = true, start = 0.0);
              equation
                when time > 0.5$(when_dec) then
                  'x' = 1.0;
                  'y' = 2.0;
                elsewhen time > 1.0$(elsewhen_dec) then
                  'y' = 3.0;
                  'x' = 4.0;
                end when;
              end 'DecoratedWhenBranches';
            end 'DecoratedWhenBranches';
            """
            package = BM.julia_parse_str(source)
            equation = only(composition(package).equations)
            when = equation.equation.lhs
            @test length(when.whens) == 2
            @test all(c -> c isa BM.BaseModelicaGreaterThan, when.whens)
            @test [reference_name(c.left) for c in when.whens] == ["time", "time"]
            @test [c.right.val for c in when.whens] == [0.5, 1.0]
            @test [length(branch) for branch in when.thens] == [2, 2]
            @test [
                [(reference_name(eq.equation.lhs), eq.equation.rhs.val) for eq in branch]
                    for branch in when.thens
            ] == [[("x", 1.0), ("y", 2.0)], [("y", 3.0), ("x", 4.0)]]

            mktempdir() do dir
                path = joinpath(dir, "DecoratedWhenBranches.bmo")
                write(path, source)
                sys = BM.parse_basemodelica(path; parser = :julia)
                @test sys isa System
                @test length(ModelingToolkit.continuous_events(sys)) == 2
            end
        end
    end
end
