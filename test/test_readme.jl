using BaseModelica
using Test

@testset "README example" begin
    readme = read(joinpath(pkgdir(BaseModelica), "README.md"), String)
    model = match(r"(?ms)^```modelica\n(.*?)^```$", readme).captures[1]
    examples = [
        block.captures[1] for
            block in eachmatch(r"(?ms)^```julia\n(using BaseModelica\b.*?)^```$", readme)
    ]

    tree = BaseModelica.parse_with_antlr(String(model))
    @test BaseModelica.pyconvert(Int, tree.parser.getNumberOfSyntaxErrors()) == 0

    mktempdir() do dir
        write(joinpath(dir, "ExampleFirstOrder.bmo"), model)
        cd(dir) do
            parse_example = only(filter(code -> occursin("parse_basemodelica(", code), examples))
            problem_example = only(filter(code -> occursin("create_odeproblem(", code), examples))
            @test include_string(@__MODULE__, replace(parse_example, "path/to/" => ""), "README.md") isa BaseModelica.System
            @test include_string(@__MODULE__, replace(problem_example, "path/to/" => ""), "README.md") isa BaseModelica.ODEProblem
        end
    end
end
