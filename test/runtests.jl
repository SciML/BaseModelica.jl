using SafeTestsets
using SciMLTesting

selected_core_files = filter(!isempty, split(get(ENV, "BM_CORE_FILES", ""), ','))

function qa_group()
    @safetestset "Quality Assurance" include(joinpath(@__DIR__, "qa", "qa.jl"))
    return nothing
end

run_tests(;
    core = function ()
        if isempty(selected_core_files) || "test_when_branches.jl" in selected_core_files
            @safetestset "When branch equations" include("test_when_branches.jl")
        end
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
        if isempty(selected_core_files) || "test_discrete_backends.jl" in selected_core_files
            @safetestset "Discrete Backend Tests" include("test_discrete_backends.jl")
        end
        if isempty(selected_core_files) || "test_functions.jl" in selected_core_files
            @safetestset "Function Tests" include("test_functions.jl")
        end
        if isempty(selected_core_files) || "test_arrays.jl" in selected_core_files
            @safetestset "Array Tests" include("test_arrays.jl")
        end
        if isempty(selected_core_files) || "test_parameters.jl" in selected_core_files
            @safetestset "Constants and Structural Parameter Tests" include("test_parameters.jl")
        end
        if isempty(selected_core_files) || "test_precompile_workload.jl" in selected_core_files
            @safetestset "Precompile Workload Tests" include("test_precompile_workload.jl")
        end
        return nothing
    end,
    groups = Dict(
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
    all = ["Core", "EventSteps", "QA"],
)
