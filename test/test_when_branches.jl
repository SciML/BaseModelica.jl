using Test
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
