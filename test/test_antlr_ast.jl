import BaseModelica as BM
using Test

@testset "ANTLR parsed representation" begin
    composition(package) = package.model.long_class_specifier.composition
    reference_name(reference) = only(reference.ref_list).name
    function assignment_targets(when)
        return map(when.thens) do branch
            equations = branch isa AbstractVector ? branch : [branch]
            [reference_name(eq.equation.lhs) for eq in equations]
        end
    end

    @testset "Explicit sample clocks" begin
        source = """
        //! base 0.1.0
        package 'ExplicitSample'
          model 'ExplicitSample'
            Real 'x';
            Real 'y';
            Real 'z';
          equation
            der('x') = 1.0;
          partition
            Clock 'fast' = Clock(0.1);
            Clock 'slow' = Clock(0.2);
            subpartition (clock = 'fast')
            equation
              'y' = sample('x', 'fast');
            subpartition (clock = 'slow')
            equation
              'z' = sample('x', 'slow');
          end 'ExplicitSample';
        end 'ExplicitSample';
        """
        model = composition(BM.antlr_tree_to_ast(BM.parse_with_antlr(source)))
        partition = only(model.base_partitions)

        @test [
            (clock.name, clock.expression.func_name.name, only(clock.expression.args.args).val)
                for clock in partition.clock_clauses
        ] == [("fast", "Clock", 0.1), ("slow", "Clock", 0.2)]

        sample_equations = [only(sub.equations).equation for sub in partition.sub_partitions]
        @test [reference_name(eq.lhs) for eq in sample_equations] == ["y", "z"]
        @test [eq.rhs.func_name.name for eq in sample_equations] == ["sample", "sample"]
        @test [reference_name.(eq.rhs.args.args) for eq in sample_equations] == [["x", "fast"], ["x", "slow"]]
        @test [
            reference_name(only(only(sub.clock_args).modification.expr))
                for sub in partition.sub_partitions
        ] == [clock.name for clock in partition.clock_clauses]
    end

    @testset "When assignment targets" begin
        path = joinpath(pkgdir(BM), "test", "testfiles", "WhenEquation.bmo")
        antlr_when = only(composition(BM.parse_file_antlr(path)).equations)
        julia_when = only(composition(BM.parse_file_julia(path)).equations).equation.lhs
        @test assignment_targets(antlr_when) == assignment_targets(julia_when) == [["T_start"]]
    end

    @testset "Elsewhen assignment targets" begin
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
        when = only(composition(BM.antlr_tree_to_ast(BM.parse_with_antlr(source))).equations)
        @test [condition.right.val for condition in when.whens] == [0.5, 1.0]
        @test assignment_targets(when) == [["x", "y"], ["y", "x"]]
    end
end
