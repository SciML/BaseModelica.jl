using Test
using BaseModelica

const BM = BaseModelica

@testset "Component annotations" begin
    source = """
    //! base 0.1.0
    package M
      model M
        parameter Real annotated = 1 annotation(Evaluate = true);
        parameter Real described = 2 "description";
        parameter Real combined = 3 "description" annotation(Evaluate = true);
      end M;
    end M;
    """
    parsers = (
        julia = BM.julia_parse_str,
        antlr = s -> BM.antlr_tree_to_ast(BM.parse_with_antlr(s)),
    )
    for (name, parse) in pairs(parsers)
        @testset "$name" begin
            package = parse(source)
            components = package.model.long_class_specifier.composition.components
            comments = Dict(
                c.component_list[1].declaration.ident[1].name => c.component_list[1].comment
                    for c in components
            )
            described = comments["described"]
            @test (name == :antlr ? described : described.string) == "description"
            for declaration in ("annotated", "combined")
                annotation = comments[declaration]
                @test annotation isa BM.BaseModelicaAnnotation
                if annotation isa BM.BaseModelicaAnnotation
                    arg = only(annotation.annotation_content.class_modifications)
                    @test arg.name.name == "Evaluate"
                    value = only(arg.modification.expr)
                    @test value isa BM.BaseModelicaBool
                    @test value.val === (name == :antlr ? true : "true")
                end
            end
        end
    end
end
