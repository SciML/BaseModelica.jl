using SafeTestsets
using SciMLTesting

selected_core_files = filter(!isempty, split(get(ENV, "BM_CORE_FILES", ""), ','))

function qa_group()
    @safetestset "Quality Assurance" include(joinpath(@__DIR__, "qa", "qa.jl"))
    return nothing
end

run_tests(;
    core = function ()
        # Bound long Core runs without changing the default coverage.
        core_part = get(ENV, "BASEMODELICA_CORE_PART", "all")
        @assert core_part in ("all", "head", "tail")
        if core_part in ("all", "head")
            if isempty(selected_core_files) || "test_julia_parser.jl" in selected_core_files
                @safetestset "Julia Parser Tests" include("test_julia_parser.jl")
            end
            if isempty(selected_core_files) || "test_antlr_parser.jl" in selected_core_files
                @safetestset "ANTLR Parser Tests" include("test_antlr_parser.jl")
            end
            if isempty(selected_core_files) || "test_readme.jl" in selected_core_files
                @safetestset "README Example Tests" include("test_readme.jl")
            end
            if isempty(selected_core_files) || "test_error_messages.jl" in selected_core_files
                @safetestset "Error Message Tests" include("test_error_messages.jl")
            end
            if isempty(selected_core_files) || "test_events.jl" in selected_core_files
                @safetestset "Event Tests" include("test_events.jl")
            end
            if isempty(selected_core_files) || "test_event_regressions.jl" in selected_core_files
                @safetestset "Event Regression Tests" include("test_event_regressions.jl")
            end
            if isempty(selected_core_files) || "test_event_iteration_regressions.jl" in selected_core_files
                @safetestset "Event Iteration Regression Tests" include("test_event_iteration_regressions.jl")
            end
            if isempty(selected_core_files) || "test_event_step_values.jl" in selected_core_files
                @safetestset "Event Step Value Tests" include("test_event_step_values.jl")
            end
            if isempty(selected_core_files) || "test_initialization_regressions.jl" in selected_core_files
                @safetestset "Initialization Regression Tests" include("test_initialization_regressions.jl")
            end
            if isempty(selected_core_files) || "test_review_initialization.jl" in selected_core_files
                @safetestset "Review Initialization Tests" include("test_review_initialization.jl")
            end
            if isempty(selected_core_files) || "test_compilation_routes.jl" in selected_core_files
                @safetestset "Compilation Route Tests" include("test_compilation_routes.jl")
            end
            if isempty(selected_core_files) || "test_derivative_inputs.jl" in selected_core_files
                @safetestset "Derivative Input Tests" include("test_derivative_inputs.jl")
            end
        end
        if core_part in ("all", "tail")
            if isempty(selected_core_files) || "test_if_equation_semantics.jl" in selected_core_files
                @safetestset "If Equation Semantics" include("test_if_equation_semantics.jl")
            end
            if isempty(selected_core_files) || "test_initial_if_structural.jl" in selected_core_files
                @safetestset "Structural Initial If Tests" include("test_initial_if_structural.jl")
            end
            if isempty(selected_core_files) || "test_discrete_backends.jl" in selected_core_files
                @safetestset "Discrete Backend Tests" include("test_discrete_backends.jl")
            end
            if isempty(selected_core_files) || "test_functions.jl" in selected_core_files
                @safetestset "Function Tests" include("test_functions.jl")
            end
            if isempty(selected_core_files) || "test_function_local_paths.jl" in selected_core_files
                @safetestset "Function Local Path Tests" include("test_function_local_paths.jl")
            end
            if isempty(selected_core_files) || "test_loader_fixes.jl" in selected_core_files
                @safetestset "Loader Fix Tests" include("test_loader_fixes.jl")
            end
            if isempty(selected_core_files) || "test_grammar_fixes.jl" in selected_core_files
                @safetestset "Grammar Fix Tests" include("test_grammar_fixes.jl")
            end
            if isempty(selected_core_files) || "test_call_field_access.jl" in selected_core_files
                @safetestset "Call Field Access Tests" include("test_call_field_access.jl")
            end
            if isempty(selected_core_files) || "test_records.jl" in selected_core_files
                @safetestset "Record Tests" include("test_records.jl")
            end
            if isempty(selected_core_files) || "test_review_records.jl" in selected_core_files
                @safetestset "Record Review Regression Tests" include("test_review_records.jl")
            end
            if isempty(selected_core_files) || "test_arrays.jl" in selected_core_files
                @safetestset "Array Tests" include("test_arrays.jl")
            end
            if isempty(selected_core_files) || "test_dimension_conversions.jl" in selected_core_files
                @safetestset "Dimension Conversion Tests" include("test_dimension_conversions.jl")
            end
            if isempty(selected_core_files) || "test_arrays_keep.jl" in selected_core_files
                @safetestset "Retained Array Tests" include("test_arrays_keep.jl")
            end
            if isempty(selected_core_files) || "test_review_arrays.jl" in selected_core_files
                @safetestset "Array Review Regression Tests" include("test_review_arrays.jl")
            end
            if isempty(selected_core_files) || "test_array_record_events.jl" in selected_core_files
                @safetestset "Record Array Event Tests" include("test_array_record_events.jl")
            end
            if isempty(selected_core_files) || "test_retained_array_events.jl" in selected_core_files
                @safetestset "Retained Array Event Tests" include("test_retained_array_events.jl")
            end
            if isempty(selected_core_files) || "test_parameters.jl" in selected_core_files
                @safetestset "Constants and Structural Parameter Tests" include("test_parameters.jl")
            end
            if isempty(selected_core_files) || "test_precompile_workload.jl" in selected_core_files
                @safetestset "Precompile Workload Tests" include("test_precompile_workload.jl")
            end
        end
        if isempty(selected_core_files) || "test_review_events.jl" in selected_core_files
            @safetestset "Review Event Tests" include("test_review_events.jl")
        end
        return nothing
    end,
    groups = Dict(
        "IfEquations" => function ()
            @safetestset "If Equation Review Regressions" include("test_if_equation_review.jl")
            return nothing
        end,
        "EventSteps" => function ()
            @safetestset "Event Step Regression Tests" begin
                parts = filter(!isempty, split(get(ENV, "BM_EVENT_STEPS", ""), ','))
                function select_testset(ex)
                    if !isempty(parts) && ex isa Expr && ex.head === :macrocall &&
                            ex.args[1] === Symbol("@testset")
                        label = string(ex.args[3])
                        any(part -> occursin(part, label), parts) || return nothing
                    end
                    return ex
                end
                Base.include(select_testset, @__MODULE__, joinpath(@__DIR__, "test_event_step_regressions.jl"))
            end
            return nothing
        end,
    ),
    qa = (; env = joinpath(@__DIR__, "qa"), body = qa_group),
    umbrellas = Dict("Quality" => ["QA"]),
    all = ["Core", "EventSteps", "IfEquations", "QA"],
)
