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
        Real primary "primary variable" annotation(Dialog(group = "Main"));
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
            declarations = Dict(
                c.component_list[1].declaration.ident[1].name => c.component_list[1]
                    for c in components
            )
            comment_text(decl) = name == :antlr ? decl.comment : decl.comment.string

            annotated = declarations["annotated"]
            @test comment_text(annotated) == ""
            @test annotated.annotation isa BM.BaseModelicaAnnotation

            described = declarations["described"]
            @test comment_text(described) == "description"
            @test isnothing(described.annotation)

            combined = declarations["combined"]
            @test comment_text(combined) == "description"
            @test combined.annotation isa BM.BaseModelicaAnnotation

            for declaration in (annotated, combined)
                annotation = declaration.annotation
                if annotation isa BM.BaseModelicaAnnotation
                    arg = only(annotation.annotation_content.class_modifications)
                    @test arg.name.name == "Evaluate"
                    value = only(arg.modification.expr)
                    @test value isa BM.BaseModelicaBool
                    @test value.val === (name == :antlr ? true : "true")
                end
            end

            primary = declarations["primary"]
            @test comment_text(primary) == "primary variable"
            @test primary.annotation isa BM.BaseModelicaAnnotation
            if primary.annotation isa BM.BaseModelicaAnnotation
                dialog_arg = only(primary.annotation.annotation_content.class_modifications)
                @test dialog_arg.name.name == "Dialog"
            end

            compat_decl = BM.BaseModelicaComponentDeclaration(
                described.declaration, described.comment
            )
            @test compat_decl.declaration == described.declaration
            @test compat_decl.comment == described.comment
            @test isnothing(compat_decl.annotation)
        end
    end
end
