using BaseModelica
using Test
import OrdinaryDiffEq

function readme_model_syntax(model)
    BaseModelica.ANTLR_INITIALIZED[] || BaseModelica.init_antlr_parser()
    antlr = BaseModelica.antlr4[]
    lexer = BaseModelica.BaseModelicaLexer[](antlr.InputStream(model))
    lexer_errors = Ref(0)
    listener = BaseModelica.pyimport("types").SimpleNamespace(;
        syntaxError = (_...) -> (lexer_errors[] += 1)
    )
    lexer.addErrorListener(listener)

    tokens = antlr.CommonTokenStream(lexer)
    tokens.fill()
    parser = BaseModelica.BaseModelicaParser[](tokens)
    parser.baseModelica()
    return (;
        lexer_errors = lexer_errors[],
        parser_errors = BaseModelica.pyconvert(Int, parser.getNumberOfSyntaxErrors()),
        reached_eof = BaseModelica.pyconvert(Bool, tokens.LA(1) == antlr.Token.EOF),
    )
end

@testset "README example" begin
    readme = read(joinpath(pkgdir(BaseModelica), "README.md"), String)
    model = match(r"(?ms)^```modelica\n(.*?)^```$", readme).captures[1]
    examples = [
        block.captures[1] for
            block in eachmatch(r"(?ms)^```julia\n(using BaseModelica\b.*?)^```$", readme)
            if occursin("ExampleFirstOrder.bmo", block.captures[1])
    ]

    syntax = readme_model_syntax(model)
    @test syntax.lexer_errors == 0
    @test syntax.parser_errors == 0
    @test syntax.reached_eof

    mktempdir() do dir
        write(joinpath(dir, "ExampleFirstOrder.bmo"), model)
        cd(dir) do
            parse_example = only(filter(code -> occursin("parse_basemodelica(", code), examples))
            problem_example = only(filter(code -> occursin("create_odeproblem(", code), examples))
            @test include_string(@__MODULE__, parse_example, "README.md") isa BaseModelica.System
            prob = include_string(@__MODULE__, problem_example, "README.md")
            @test prob isa BaseModelica.ODEProblem
            sol = OrdinaryDiffEq.solve(prob)
            @test sol.t[end] == 1.0
            @test isapprox(only(sol.u[end]), 1 - exp(-1); atol = 1.0e-5)
        end
    end
end
