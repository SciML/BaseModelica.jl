# function to convert "AST" to ModelingToolkit
using ModelingToolkit: t_nounits as t, D_nounits as D
using DiffEqBase: BrownFullBasicInit

@data BaseModelicaRuntimeTypes begin
    RTRecord()
    RTClass()
    RTFunction()
    #built in classes
    RTReal()
    RTInteger()
    RTBoolean()
    RTString()
end

function modelica_type_to_julia(type_str::String)
    if type_str == "Integer"
        return Int
    elseif type_str == "Boolean"
        return Bool
    elseif haskey(enum_map, type_str)
        return Int
    else  # "Real" or other
        return Float64
    end
end

function eval_AST(expr::BaseModelicaExpr)
    return let f = eval_AST
        @match expr begin
            BaseModelicaNumber(val) => val
            BaseModelicaBool(val) => begin
                # val can be either a string "true"/"false" or a boolean true/false
                if isa(val, Bool)
                    val
                else
                    val == "true"
                end
            end
            BaseModelicaFactor(base, exp) => (f(base))^f(exp)
            BaseModelicaSum(left, right) => (f(left)) + (f(right))
            BaseModelicaMinus(left, right) => f(left) - f(right)
            BaseModelicaUnaryMinus(operand) => -f(operand)
            BaseModelicaProd(left, right) => f(left) * f(right)
            BaseModelicaDivide(left, right) => f(left) / f(right)
            BaseModelicaNot(relation) => ~f(relation)
            BaseModelicaAnd(left, right) => f(left) & f(right)
            BaseModelicaOr(left, right) => f(left) | f(right)
            BaseModelicaLEQ(left, right) => f(left) <= f(right)
            BaseModelicaGEQ(left, right) => f(left) >= f(right)
            BaseModelicaLessThan(left, right) => f(left) < f(right)
            BaseModelicaGreaterThan(left, right) => f(left) > f(right)
            BaseModelicaEQ(left, right) => f(left) == f(right)
            BaseModelicaNEQ(left, right) => f(left) != f(right)
            _ => nothing
        end
    end
end

function build_nested_ifelse(if_expr::BaseModelicaIfExpression, idx = 1)
    if idx > length(if_expr.conditions)
        return eval_AST(if_expr.expressions[end])
    end
    condition = eval_AST(if_expr.conditions[idx])
    then_value = eval_AST(if_expr.expressions[idx])
    else_value = build_nested_ifelse(if_expr, idx + 1)
    return ifelse(condition, then_value, else_value)
end

function eval_AST(if_expr::BaseModelicaIfExpression)
    return build_nested_ifelse(if_expr)
end

include("maps.jl")

function eval_AST(eq::BaseModelicaInitialEquation)
    inner_eq = eq.equation.equation
    # Skip tuple-return assignments like (a, b, , ) = func(...) — not supported
    inner_eq.lhs isa Vector && return Dict()
    lhs = eval_AST(inner_eq.lhs)
    isnothing(lhs) && return Dict()
    rhs = eval_AST(inner_eq.rhs)
    isnothing(rhs) && return Dict()
    return Dict(lhs => rhs)
end

function eval_AST(eq::BaseModelicaAnyEquation)
    equation = eval_AST(eq.equation)
    description = eq.description
    return equation
end

function eval_AST(annotation::BaseModelicaAnnotation)
    # Annotations are metadata and don't produce equations
    # For now, return nothing (they are parsed but ignored during evaluation)
    return nothing
end

# Helper function to extract a specific class modification value by name
function get_class_modification_value(modification, key_name::String)
    if isnothing(modification) || isempty(modification)
        return nothing
    end

    mod = modification[1]
    if isnothing(mod.class_modifications)
        return nothing
    end

    for arg in mod.class_modifications
        # Extract name string from BaseModelicaIdentifier
        arg_name = arg.name isa BaseModelicaIdentifier ? arg.name.name : arg.name
        if arg_name == key_name
            # If the arg has a modification with an expression, evaluate it
            if !isnothing(arg.modification) && !isnothing(arg.modification.expr) &&
                    !isempty(arg.modification.expr)
                return eval_AST(arg.modification.expr[end])
            end
        end
    end

    return nothing
end

function eval_AST(eq::BaseModelicaSimpleEquation)
    if eq.lhs isa BaseModelicaIfEquation
        return eval_AST(eq.lhs)
    end
    lhs = eval_AST(eq.lhs)
    rhs = eval_AST(eq.rhs)

    # If either side is nothing (e.g., from assert or other non-equation statements),
    # return nothing to filter out this equation
    if isnothing(lhs) || isnothing(rhs)
        return nothing
    end

    return lhs ~ rhs
end

function eval_AST(if_eq::BaseModelicaIfEquation)
    # Convert if-equation to nested ifelse calls
    # Structure: ifs[i] contains condition, thens[i] contains a list of equations for that branch
    # If length(thens) > length(ifs), thens[end] is the else branch (no condition)

    has_else = length(if_eq.thens) > length(if_eq.ifs)

    # Collect tstops from time-based conditions (e.g. time < 1e-5)
    for cond in if_eq.ifs
        threshold = extract_time_threshold(cond)
        isnothing(threshold) || push!(tstops_collection, threshold)
    end

    # Helper to extract RHS for a specific variable from a branch's equation list
    function get_rhs_for_var(var_lhs, branch_equations)
        equations_to_check = isa(branch_equations, AbstractArray) ? branch_equations :
            [branch_equations]
        for eq in equations_to_check
            eq_obj = isa(eq, BaseModelicaAnyEquation) ? eval_AST(eq.equation) : eval_AST(eq)
            if !isnothing(eq_obj) && isa(eq_obj, Equation) && isequal(eq_obj.lhs, var_lhs)
                return eq_obj.rhs
            end
        end
        return nothing
    end

    # Collect all unique LHS variables across all branches
    lhs_vars = Set()
    for eq_list in if_eq.thens
        equations_to_check = isa(eq_list, AbstractArray) ? eq_list : [eq_list]
        for eq in equations_to_check
            eq_obj = isa(eq, BaseModelicaAnyEquation) ? eval_AST(eq.equation) : eval_AST(eq)
            if !isnothing(eq_obj) && isa(eq_obj, Equation)
                push!(lhs_vars, eq_obj.lhs)
            end
        end
    end

    # Build nested ifelse for each variable
    function build_ifelse_for_var(var_lhs, idx = 1)
        if idx > length(if_eq.ifs)
            # Past all conditions
            if has_else
                rhs = get_rhs_for_var(var_lhs, if_eq.thens[end])
                if isnothing(rhs)
                    error("Variable $var_lhs not assigned in else branch")
                end
                return rhs
            else
                error("If-equation has no else branch and exhausted all conditions for $var_lhs")
            end
        end

        condition = eval_AST(if_eq.ifs[idx])
        rhs = get_rhs_for_var(var_lhs, if_eq.thens[idx])

        if isnothing(rhs)
            error("Variable $var_lhs not assigned in branch $idx")
        end

        if idx == length(if_eq.ifs) && !has_else
            # Last conditional branch with no else clause
            # In well-formed Modelica, this should be elseif true (always true)
            return ifelse(condition, rhs, zero(rhs))
        else
            else_expr = build_ifelse_for_var(var_lhs, idx + 1)
            return ifelse(condition, rhs, else_expr)
        end
    end

    result_equations = []
    for var in lhs_vars
        ifelse_rhs = build_ifelse_for_var(var)
        push!(result_equations, var ~ ifelse_rhs)
    end

    return result_equations
end

function to_zero_crossing(cond)
    inner = Symbolics.unwrap(cond)
    if !SymbolicUtils.iscall(inner)
        return cond - 0.5
    end
    op = SymbolicUtils.operation(inner)
    args = SymbolicUtils.arguments(inner)
    if op === (>=) || op === (>)
        return args[1] - args[2]
    elseif op === (<=) || op === (<)
        return args[2] - args[1]
    elseif op === (==)
        return args[1] - args[2]
    else
        # Bare Boolean variable applied to time (e.g. u(t)): `when u` means rising edge
        return cond - 0.5
    end
end

function eval_when_rhs(expr_ast; in_body = false)
    # Evaluate a when-equation expression.
    # in_body=false (condition): pre(x) → x (use current/pre-event value for crossing condition)
    # in_body=true (affect): pre(x) → Pre(x) (MTK's Pre operator for discrete parameter updates)
    if expr_ast isa BaseModelicaFunctionCall
        func_name = expr_ast.func_name
        fname = if func_name isa BaseModelicaIdentifier
            func_name.name
        elseif func_name isa BaseModelicaComponentReference
            func_name.ref_list[1].name
        else
            ""
        end
        if fname == "pre"
            arg = eval_AST(expr_ast.args.args[1])
            if in_body
                return ModelingToolkit.Pre(arg)
            else
                return arg
            end
        else
            return eval_AST(expr_ast)
        end
    elseif expr_ast isa BaseModelicaSum
        return eval_when_rhs(expr_ast.left; in_body) + eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaMinus
        return eval_when_rhs(expr_ast.left; in_body) - eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaProd
        return eval_when_rhs(expr_ast.left; in_body) * eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaDivide
        return eval_when_rhs(expr_ast.left; in_body) / eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaUnaryMinus
        return -eval_when_rhs(expr_ast.operand; in_body)
    elseif expr_ast isa BaseModelicaGEQ
        return eval_when_rhs(expr_ast.left; in_body) >= eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaLEQ
        return eval_when_rhs(expr_ast.left; in_body) <= eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaGreaterThan
        return eval_when_rhs(expr_ast.left; in_body) > eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaLessThan
        return eval_when_rhs(expr_ast.left; in_body) < eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaEQ
        return eval_when_rhs(expr_ast.left; in_body) == eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaNEQ
        return eval_when_rhs(expr_ast.left; in_body) != eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaAnd
        return eval_when_rhs(expr_ast.left; in_body) & eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaOr
        return eval_when_rhs(expr_ast.left; in_body) | eval_when_rhs(expr_ast.right; in_body)
    elseif expr_ast isa BaseModelicaNot
        return ~eval_when_rhs(expr_ast.relation; in_body)
    else
        return eval_AST(expr_ast)
    end
end

function eval_when_equation(eq_ast)
    inner = eq_ast isa BaseModelicaAnyEquation ? eq_ast.equation : eq_ast
    if inner isa BaseModelicaSimpleEquation
        lhs = eval_AST(inner.lhs)
        rhs = eval_when_rhs(inner.rhs; in_body = true)
        return lhs ~ rhs
    end
    return nothing
end

function collect_when_body_var_names(equations)
    names = Set{Symbol}()
    for eq in equations
        when_eq = nothing
        if eq isa BaseModelicaWhenEquation
            when_eq = eq
        elseif hasproperty(eq, :equation) &&
                eq.equation isa BaseModelicaSimpleEquation &&
                eq.equation.lhs isa BaseModelicaWhenEquation
            when_eq = eq.equation.lhs
        end
        if !isnothing(when_eq)
            for body_eqs in when_eq.thens
                eq_list = isa(body_eqs, AbstractArray) ? body_eqs : [body_eqs]
                for body_eq in eq_list
                    inner = body_eq isa BaseModelicaAnyEquation ? body_eq.equation : body_eq
                    if inner isa BaseModelicaSimpleEquation &&
                            inner.lhs isa BaseModelicaComponentReference
                        push!(names, Symbol(inner.lhs.ref_list[1].name))
                    end
                end
            end
        end
    end
    return names
end

function get_sample_args(condition_ast)
    condition_ast isa BaseModelicaFunctionCall || return nothing
    func_name = condition_ast.func_name
    fname = if func_name isa BaseModelicaIdentifier
        func_name.name
    elseif func_name isa BaseModelicaComponentReference
        func_name.ref_list[1].name
    else
        ""
    end
    fname == "sample" || return nothing
    args = condition_ast.args.args
    length(args) >= 2 || return nothing
    return args
end

function eval_AST(when_eq::BaseModelicaWhenEquation, when_parameters)
    callbacks = []
    dispatchers = ModelingToolkitBase.SymbolicDiscreteCallback[]
    branches = zip(when_eq.whens, when_eq.thens)
    inactive = length(branches) + 1
    priority = nothing
    if length(branches) > 1
        name = gensym(:when_branch)
        priority = ModelingToolkitBase.setdefault(only(@discretes($name(t))), inactive)
        push!(when_parameters, priority)
    end

    for (index, (condition_ast, body_eqs)) in enumerate(branches)
        affects = Equation[]
        discrete_params_for_cb = []
        body_eq_list = isa(body_eqs, AbstractArray) ? body_eqs : [body_eqs]
        for eq in body_eq_list
            eq_obj = eval_when_equation(eq)
            if !isnothing(eq_obj) && isa(eq_obj, Equation)
                push!(affects, eq_obj)
                lhs_name = SymbolicIndexingInterface.getname(eq_obj.lhs)
                if lhs_name in discrete_variable_names
                    push!(discrete_params_for_cb, eq_obj.lhs)
                end
            end
        end

        if !isnothing(priority)
            # Record the lowest triggered index before any branch changes the model.
            # The dispatchers run after continuous callbacks and this chain's timers.
            push!(affects, priority ~ inactive)
            push!(discrete_params_for_cb, priority)
            push!(
                dispatchers, ModelingToolkitBase.SymbolicDiscreteCallback(
                    priority == index, affects; discrete_parameters = discrete_params_for_cb
                )
            )
            affects = Equation[priority ~ min(ModelingToolkit.Pre(priority), index)]
            discrete_params_for_cb = [priority]
        end

        sample_args = get_sample_args(condition_ast)
        if !isnothing(sample_args)
            # sample(startTime, interval) → PeriodicCallback with the given period
            interval = Float64(eval_AST(sample_args[2]))
            push!(
                callbacks, ModelingToolkitBase.SymbolicDiscreteCallback(
                    interval, affects;
                    discrete_parameters = discrete_params_for_cb
                )
            )
        else
            # Only fire on positive zero-crossing (condition becomes true) → Modelica edge semantics
            condition_sym = eval_when_rhs(condition_ast; in_body = false)
            crossing = to_zero_crossing(condition_sym)
            # A when-condition is scalar, so `crossing ~ 0` is a single Equation.
            # Annotate the literal as Equation[...] so it is always Vector{Equation}:
            # without it inference admits a spurious Vector{Vector{Equation}} arm
            # (crossing is a Union including a vector case) for which
            # SymbolicContinuousCallback has no matching method.
            push!(
                callbacks, ModelingToolkitBase.SymbolicContinuousCallback(
                    Equation[crossing ~ 0], affects;
                    affect_neg = nothing,
                    discrete_parameters = discrete_params_for_cb
                )
            )
        end
    end
    return append!(callbacks, dispatchers)
end

function eval_AST(x::String)
    return x
end

function eval_AST(x::BaseModelicaString)
    return x.string
end

function eval_AST(::Nothing)
    return nothing
end

function eval_AST(component::BaseModelicaComponentClause)
    #this mutates a dict
    #place holder to get simple equations working
    #also needs to account for "modifications"
    #also doesn't handle constants yet
    list = component.component_list
    type_prefix = component.type_prefix.dpc
    declaration = list[1].declaration
    name = Symbol(declaration.ident[1].name)
    if type_prefix == "parameter"
        component.type_specifier.type == "String" && return nothing
        julia_type = modelica_type_to_julia(component.type_specifier.type)
        variable_map[name] = only(@parameters($name::julia_type))

        # Extract parameter value from modification
        # Modifications can be:
        # 1. Simple assignment: = value
        # 2. Class modification with assignment: (attr1=val1, ...) = value
        # In case 2, expr has multiple elements; the value is the last element
        if !isnothing(declaration.modification) && !isempty(declaration.modification)
            modification = declaration.modification[1]
            if !isnothing(modification.expr) && !isempty(modification.expr)
                # Get the last element which should be the assigned value
                # If there's only one element, it's a simple assignment
                # If there are multiple elements, the last one is the value after class modifications
                value_expr = modification.expr[end]

                # Evaluate the expression to get the numeric value
                parameter_val_map[variable_map[name]] = eval_AST(value_expr)
            end
        end
        return variable_map[name]
    elseif isnothing(type_prefix)
        variable_map[name] = only(@variables($name(t)))
    end
end

function eval_clocked_rhs(expr_ast, k)
    # Recursively evaluate a clocked RHS, mapping previous(x) → x(k-1).
    if expr_ast isa BaseModelicaFunctionCall
        func_name = expr_ast.func_name
        fname = if func_name isa BaseModelicaIdentifier
            func_name.name
        elseif func_name isa BaseModelicaComponentReference
            func_name.ref_list[1].name
        else
            ""
        end
        if fname == "previous"
            arg = eval_AST(expr_ast.args.args[1])
            return arg(k - 1)
        else
            return eval_AST(expr_ast)
        end
    elseif expr_ast isa BaseModelicaSum
        return eval_clocked_rhs(expr_ast.left, k) + eval_clocked_rhs(expr_ast.right, k)
    elseif expr_ast isa BaseModelicaMinus
        return eval_clocked_rhs(expr_ast.left, k) - eval_clocked_rhs(expr_ast.right, k)
    elseif expr_ast isa BaseModelicaProd
        return eval_clocked_rhs(expr_ast.left, k) * eval_clocked_rhs(expr_ast.right, k)
    elseif expr_ast isa BaseModelicaDivide
        return eval_clocked_rhs(expr_ast.left, k) / eval_clocked_rhs(expr_ast.right, k)
    elseif expr_ast isa BaseModelicaUnaryMinus
        return -eval_clocked_rhs(expr_ast.operand, k)
    else
        return eval_AST(expr_ast)
    end
end

function eval_clocked_equation(eq_ast, k)
    # Evaluate a simple equation inside a clock partition.
    # LHS variable becomes var(k); RHS evaluates with previous(x) → x(k-1).
    inner = eq_ast isa BaseModelicaAnyEquation ? eq_ast.equation : eq_ast
    if inner isa BaseModelicaSimpleEquation
        lhs_var = eval_AST(inner.lhs)
        rhs = eval_clocked_rhs(inner.rhs, k)
        return lhs_var(k) ~ rhs
    end
    return nothing
end

function extract_time_threshold(cond_ast)
    is_time_ref(x) = x isa BaseModelicaComponentReference &&
        length(x.ref_list) == 1 &&
        x.ref_list[1].name == "time"
    if (cond_ast isa BaseModelicaLessThan || cond_ast isa BaseModelicaLEQ) &&
            is_time_ref(cond_ast.left) && cond_ast.right isa BaseModelicaNumber
        return Float64(cond_ast.right.val)
    elseif (cond_ast isa BaseModelicaGEQ || cond_ast isa BaseModelicaGreaterThan) &&
            is_time_ref(cond_ast.left) && cond_ast.right isa BaseModelicaNumber
        return Float64(cond_ast.right.val)
    end
    return nothing
end

function eval_AST(model::BaseModelicaModel)
    empty!(variable_map)
    empty!(parameter_val_map)
    empty!(clock_map)
    empty!(discrete_variable_names)
    empty!(free_parameter_names)
    empty!(tstops_collection)
    bool_comparison_names = Set{Symbol}()  # Names of Boolean comparison variables

    class_specifier = model.long_class_specifier

    composition = class_specifier.composition

    components = composition.components
    equations = composition.equations
    initial_equations = composition.initial_equations
    parameter_equations = composition.parameter_equations

    # Pre-scan when-equation bodies to find variables that should be discrete parameters.
    # These variables only change at events and must not have continuous ODE equations.
    union!(discrete_variable_names, collect_when_body_var_names(equations))

    # Two-pass approach for components:
    # Pass 1: Create all symbols in variable_map (without evaluating parameter values)
    # Pass 2: Evaluate parameter values (now all symbols exist for cross-references)

    vars = Num[]
    pars = Num[]
    declaration_eqs = []
    # Collects stateSelect values keyed by variable name, populated in Pass 2.
    # Keyed by name (Symbol) rather than the symbol itself so the final state_priorities
    # dict can be built after Pass 3.5 when variable_map symbols are fully resolved.
    state_select_raw = Dict{Symbol, Int}()

    # Pass 1: Create all variables and parameters in variable_map
    for comp in components
        name = Symbol(comp.component_list[1].declaration.ident[1].name)
        type_prefix = comp.type_prefix.dpc

        if type_prefix == "parameter" || haskey(enum_map, comp.type_specifier.type)
            comp.type_specifier.type == "String" && continue
            julia_type = modelica_type_to_julia(comp.type_specifier.type)
            variable_map[name] = only(@parameters($name::julia_type))
            push!(pars, variable_map[name])
        elseif type_prefix == "constant"
            comp.type_specifier.type == "String" && continue
            julia_type = modelica_type_to_julia(comp.type_specifier.type)
            variable_map[name] = only(@parameters($name::julia_type))
            push!(pars, variable_map[name])
        elseif type_prefix == "discrete"
            # Explicitly declared discrete variables — treat same as when-body discretes.
            union!(discrete_variable_names, [name])
            variable_map[name] = only(@discretes($name(t)))
        elseif isnothing(type_prefix)
            if name in discrete_variable_names
                # Discrete variables only change at events; declare as discretes
                # so MTK can track them between events without needing D(x)~0.
                variable_map[name] = only(@discretes($name(t)))
            elseif comp.type_specifier.type == "Boolean"
                # Bool comparison vars (e.g. `off = s < 0`) become discrete parameters.
                # They hold their value between events and are updated by a zero-crossing
                # callback. ImperativeAffect is used (not discrete_parameters), so dotted
                # names like `Ideal.off` are fine — Symbolics wraps them in var"..." in
                # generated code, avoiding any parse issues.
                push!(bool_comparison_names, name)
                disc_sym = only(@discretes($name(t)::Bool))
                # Apply start value if declared (sets the initial discrete state)
                start_val = get_class_modification_value(
                    comp.component_list[1].declaration.modification, "start"
                )
                default_val = !isnothing(start_val) ? start_val : false
                disc_sym = ModelingToolkitBase.setdefault(disc_sym, default_val)
                variable_map[name] = disc_sym
                # Don't push to vars — discrete parameters appear in all_pars
            else
                variable_map[name] = only(@variables($name(t)))
                push!(vars, variable_map[name])
            end
        end
    end

    # Pass 2: Evaluate parameter values and handle start/fixed for variables
    for comp in components
        type_prefix = comp.type_prefix.dpc
        name = Symbol(comp.component_list[1].declaration.ident[1].name)
        declaration = comp.component_list[1].declaration

        if name in discrete_variable_names || name in bool_comparison_names
            # Discrete/Bool-comparison vars are handled separately; skip pass-2 processing.
            continue
        end

        if type_prefix == "parameter" || type_prefix == "constant" ||
                haskey(enum_map, comp.type_specifier.type)
            comp.type_specifier.type == "String" && continue
            # Check for fixed = false (parameter to be solved during initialization)
            fixed_value = get_class_modification_value(declaration.modification, "fixed")
            is_free = !isnothing(fixed_value) && fixed_value === false

            if is_free
                push!(free_parameter_names, name)
                # start value is an initial guess, not a default
                start_value = get_class_modification_value(declaration.modification, "start")
                if !isnothing(start_value)
                    variable_map[name] = ModelingToolkitBase.setguess(variable_map[name], start_value)
                end
            else
                # Collect into parameter_val_map; setdefault is applied in pass 3 below.
                # We cannot call setdefault here because setdefault returns a NEW symbol
                # object. A forward reference (e.g. V.signalSource.startTime = V.startTime
                # where V.startTime is declared later) would embed the OLD stale symbol in
                # the expression — MTK cannot resolve it. Pass 3 substitutes all references
                # to concrete values first, then setdefault is called once with clean values.
                if !isnothing(declaration.modification) && !isempty(declaration.modification)
                    modification = declaration.modification[1]
                    if !isnothing(modification.expr) && !isempty(modification.expr)
                        value_expr = modification.expr[end]
                        parameter_val_map[variable_map[name]] = eval_AST(value_expr)
                    end
                end
            end
        elseif isnothing(type_prefix)
            # This is a variable - check for start and fixed attributes
            start_value = get_class_modification_value(declaration.modification, "start")
            fixed_value = get_class_modification_value(declaration.modification, "fixed")

            var = variable_map[name]
            if !isnothing(start_value)
                # If fixed=true, use setdefault for initial condition
                # Otherwise use setguess for guess value
                is_fixed = !isnothing(fixed_value) &&
                    (fixed_value === true || fixed_value == true)
                if is_fixed
                    variable_map[name] = ModelingToolkitBase.setdefault(var, start_value)
                else
                    variable_map[name] = ModelingToolkitBase.setguess(var, start_value)
                end
            else
                # No explicit start: set a default guess of 0.0 so that all variables
                # have numeric guesses. Without this, MTK's initialization problem can
                # end up with symbolic (cyclic) guesses when missing_guess_value is not
                # forwarded through SCCNonlinearProblem → NonlinearProblem.
                variable_map[name] = ModelingToolkitBase.setguess(var, 0.0)
            end
            idx = findfirst(v -> SymbolicIndexingInterface.getname(v) == name, vars)
            !isnothing(idx) && (vars[idx] = variable_map[name])

            # stateSelect attribute: StateSelect.never/avoid/default/prefer/always → Int 1–5
            ss_value = get_class_modification_value(declaration.modification, "stateSelect")
            if !isnothing(ss_value) && ss_value isa Int
                state_select_raw[name] = ss_value
            end

            # Check for declaration equation (e.g. Boolean 'y' = time >= 0.5)
            # A direct expression in the modification (not a named class attribute) is a
            # binding equation that must become an explicit MTK equation.
            if !isnothing(declaration.modification) && !isempty(declaration.modification)
                mod = declaration.modification[1]
                if !isnothing(mod.expr) && !isempty(mod.expr)
                    decl_val = eval_AST(mod.expr[end])
                    if !isnothing(decl_val)
                        push!(declaration_eqs, variable_map[name] ~ decl_val)
                    end
                end
            end
        end
    end

    # Pass 3: Substitute parameter cross-references to get concrete values.
    # e.g. V.signalSource.startTime = V.startTime, V.startTime = 1.0
    # After substitution: V.signalSource.startTime = 1.0
    # TODO: this could probably be replaced with the bindings system?
    for (param, value) in parameter_val_map
        parameter_val_map[param] = substitute(value, parameter_val_map)
    end

    # Pass 3.5: Apply concrete parameter values via setdefault.
    # Done after pass 3 so we always call setdefault with a resolved concrete value,
    # never with an expression containing a stale pre-setdefault symbol reference.
    for name in collect(keys(variable_map))
        sym = variable_map[name]
        val = get(parameter_val_map, sym, nothing)
        if !isnothing(val)
            variable_map[name] = ModelingToolkitBase.setdefault(sym, val)
        end
    end

    # Build state_priorities from stateSelect attributes collected in Pass 2.
    # variable_map is now fully resolved (after Pass 3.5), so symbol keys are stable.
    state_priorities = Dict(
        variable_map[name] => val
            for (name, val) in state_select_raw
            if haskey(variable_map, name) && val != Int(StateSelectDefault)
    )

    # Split equations into when-equations (→ continuous callbacks) and regular equations.
    # Julia parser: wrapped as BaseModelicaAnyEquation { equation: BaseModelicaSimpleEquation { lhs: BaseModelicaWhenEquation } }
    # ANTLR parser: bare BaseModelicaWhenEquation (visit_whenEquation returns directly)
    when_equation_list = []
    regular_equations = []
    for eq in equations
        if eq isa BaseModelicaWhenEquation ||
                (
                hasproperty(eq, :equation) &&
                    eq.equation isa BaseModelicaSimpleEquation &&
                    eq.equation.lhs isa BaseModelicaWhenEquation
            )
            push!(when_equation_list, eq)
        else
            push!(regular_equations, eq)
        end
    end

    # Flatten regular equations - some (like if-equations) return lists
    eqs_raw = [eval_AST(eq) for eq in regular_equations]
    real_eqs_raw = [eq for eq in eqs_raw] # Weird type stuff
    eqs = []
    for eq in real_eqs_raw
        if eq !== nothing
            if isa(eq, Vector)
                # If-equations return a vector of equations
                append!(eqs, eq)
            else
                # Regular equations return a single equation
                push!(eqs, eq)
            end
        end
    end

    # Build callbacks and branch selectors from when-equations.
    when_callbacks = []
    when_parameters = Num[]
    for eq in when_equation_list
        when_eq = eq isa BaseModelicaWhenEquation ? eq : eq.equation.lhs
        append!(when_callbacks, eval_AST(when_eq, when_parameters))
    end

    #vars_and_pars = merge(Dict(vars .=> vars), Dict(pars .=> pars))
    #println(vars_and_pars)
    #eqs = [substitute(x,vars_and_pars) for x in eqs]

    # Apply initial equations:
    # When free parameters are present, ALL initial equations must go into initialization_eqs
    # so they collectively constrain the initialization system that solves for the free params.
    # When no free parameters exist, regular variables use setdefault (simpler, more efficient).
    # Derivative LHS like der(x) always go to initialization_eqs (can't be setdefault).
    initialization_eqs = Equation[]
    has_free_params = !isempty(free_parameter_names)
    for dictionary in [eval_AST(eq) for eq in initial_equations]
        for (var, value) in dictionary
            found = false
            for (name, sym) in variable_map
                if isequal(sym, var)
                    found = true
                    if has_free_params
                        push!(initialization_eqs, sym ~ value)
                    else
                        new_sym = ModelingToolkitBase.setdefault(sym, value)
                        variable_map[name] = new_sym
                        idx = findfirst(v -> isequal(v, sym), vars)
                        !isnothing(idx) && (vars[idx] = new_sym)
                    end
                    break
                end
            end
            if !found
                # LHS not in variable_map (e.g. der(x)) → initialization constraint
                push!(initialization_eqs, var ~ value)
            end
        end
    end

    # Pass 4: Apply explicit guess values from parameter equations.
    for param_eq in parameter_equations
        name = Symbol(param_eq.component_reference.ref_list[1].name)
        var = variable_map[name]
        value = eval_AST(param_eq.expression)
        variable_map[name] = ModelingToolkitBase.setguess(var, value)
        idx = findfirst(v -> SymbolicIndexingInterface.getname(v) == name, vars)
        !isnothing(idx) && (vars[idx] = variable_map[name])
    end

    # Build discrete callbacks for Bool comparison variables (e.g. `off = s < 0`).
    # `off` is a discrete parameter (constant between events) so the Jacobian is
    # smooth between events — no Dirac delta at the switching point.
    # The callback detects s=0 crossings and updates `off`:
    #   s goes positive→negative: off becomes true  (affect, diode starts blocking)
    #   s goes negative→positive: off becomes false (affect_neg, diode starts conducting)
    # The sanitized name (dots → underscores) avoids an MTK codegen bug where
    # dotted parameter names produce invalid Julia like `Ideal.offₜ₋₁`.
    bool_crossing_callbacks = ModelingToolkitBase.SymbolicContinuousCallback[]
    filtered_eqs = Equation[]
    for eq in eqs
        lhs_name = try
            SymbolicIndexingInterface.getname(eq.lhs)
        catch
            nothing
        end
        if isa(eq, Equation) && lhs_name in bool_comparison_names
            off_sym = eq.lhs
            crossing = try
                to_zero_crossing(eq.rhs)
            catch
                nothing
            end
            if !isnothing(crossing)
                # Use ImperativeAffect to bypass ImplicitDiscreteFunction codegen,
                # which has a bug with discrete parameter names containing subscripts.
                affect = ModelingToolkitBase.ImperativeAffect(
                    (m, o, ctx, integ) -> (; off = true);
                    modified = (; off = off_sym)
                )
                affect_neg = ModelingToolkitBase.ImperativeAffect(
                    (m, o, ctx, integ) -> (; off = false);
                    modified = (; off = off_sym)
                )
                cb = ModelingToolkitBase.SymbolicContinuousCallback(
                    Equation[crossing ~ 0],
                    affect;
                    affect_neg = affect_neg,
                    reinitializealg = BrownFullBasicInit(),
                )
                push!(bool_crossing_callbacks, cb)
            else
                # Not a comparison expression — treat as a constant Bool assignment.
                concrete_val = try
                    b = Symbolics.value(eq.rhs)
                    b isa Bool ? b : nothing
                catch
                    nothing
                end
                if !isnothing(concrete_val)
                    variable_map[lhs_name] =
                        ModelingToolkitBase.setdefault(off_sym, concrete_val)
                end
                # Either way, don't add to filtered_eqs: `off` is a discrete parameter.
            end
            # Omit the definition equation: `off` is updated by the callback, not by
            # an algebraic equation in the DAE.
        else
            push!(filtered_eqs, eq)
        end
    end
    eqs = filtered_eqs

    # Process clock partitions: register clocks then evaluate clocked equations.
    clocked_eqs = []
    for partition in composition.base_partitions
        for cc in partition.clock_clauses
            clock_name = Symbol(cc.name)
            clock_map[clock_name] = eval_AST(cc.expression)
        end
        for sp in partition.sub_partitions
            clock_sym = nothing
            for arg in sp.clock_args
                arg_name = arg.name isa BaseModelicaIdentifier ? arg.name.name : arg.name
                if arg_name == "clock"
                    if !isnothing(arg.modification) &&
                            !isnothing(arg.modification.expr) &&
                            !isempty(arg.modification.expr)
                        ref = arg.modification.expr[end]
                        ref_name = ref isa BaseModelicaComponentReference ?
                            Symbol(ref.ref_list[1].name) : Symbol(ref.name)
                        clock_sym = clock_map[ref_name]
                    end
                end
            end

            if isnothing(clock_sym)
                error("Could not resolve clock for subpartition")
            end

            k = ModelingToolkit.ShiftIndex(clock_sym)
            for eq in sp.equations
                ceq = eval_clocked_equation(eq, k)
                if !isnothing(ceq)
                    push!(clocked_eqs, ceq)
                end
            end
        end
    end

    real_eqs = Equation[declaration_eqs..., eqs..., clocked_eqs...]

    # Collect all parameters from variable_map after all passes have applied defaults.
    # Both regular @parameters and @discretes symbols have PARAMETER type, so this
    # captures them all — including discrete variables that only appear in callbacks
    # and would be missed by auto-detection from equations.
    all_pars = Num[sym for (_, sym) in variable_map if ModelingToolkitBase.isparameter(sym)]
    append!(all_pars, when_parameters)

    # Build bindings for free parameters (fixed=false): p => missing signals MTK to
    # solve for p during initialization using initialization_eqs.
    bindings = [variable_map[name] => missing for name in free_parameter_names]

    # Split when-callbacks by type: sample()/periodic → discrete, zero-crossing → continuous.
    when_continuous = filter(cb -> cb isa ModelingToolkitBase.SymbolicContinuousCallback, when_callbacks)
    when_discrete = filter(cb -> cb isa ModelingToolkitBase.SymbolicDiscreteCallback, when_callbacks)
    all_continuous_events = vcat(when_continuous, bool_crossing_callbacks)
    @named sys = System(
        real_eqs, t, vars, all_pars;
        continuous_events = all_continuous_events,
        discrete_events = when_discrete,
        initialization_eqs = initialization_eqs,
        bindings = bindings,
        state_priorities = state_priorities,
    )
    return mtkcompile(sys)
end

function eval_AST(package::BaseModelicaPackage)
    empty!(enum_map)
    # Register built-in StateSelect enumeration so StateSelect.prefer etc. resolve correctly.
    enum_map["StateSelect"] = Dict(
        :never => Int(StateSelectNever),
        :avoid => Int(StateSelectAvoid),
        :default => Int(StateSelectDefault),
        :prefer => Int(StateSelectPrefer),
        :always => Int(StateSelectAlways),
    )
    for class_def in package.class_defs
        if class_def isa BaseModelicaClassDefinition && class_def.class isa BaseModelicaEnumeration
            enum = class_def.class
            enum_map[enum.name] = Dict(Symbol(v) => i for (i, v) in enumerate(enum.values))
        end
    end
    model = package.model
    return eval_AST(model)
end

function eval_AST(function_args::BaseModelicaFunctionArgs)
    args = function_args.args
    return eval_AST.([args...])
end

function eval_AST(function_call::BaseModelicaFunctionCall)
    if function_call.func_name isa BaseModelicaComponentReference
        function_name = Symbol(function_call.func_name.ref_list[1].name)
    else
        function_name = Symbol(function_call.func_name.name)
    end

    # Skip assert calls - they are verification statements, not equations
    if function_name == :assert
        return nothing
    end

    args = eval_AST(function_call.args)
    return function_map[function_name](args)
end

function eval_AST(comp_reference::BaseModelicaComponentReference)
    #will need to eventually account for array references and dot references...
    #for now only does direct references to variables
    ref_name = Symbol(comp_reference.ref_list[1].name)

    # Handle special built-in variables
    if ref_name == :time
        return t  # Map Modelica 'time' to ModelingToolkit 't'
    end
    if ref_name == :AssertionLevel
        return nothing
    end

    # Handle enum value references: EnumType.ValueName → integer
    if length(comp_reference.ref_list) >= 2
        type_name = comp_reference.ref_list[1].name
        value_name = Symbol(comp_reference.ref_list[2].name)
        if haskey(enum_map, type_name) && haskey(enum_map[type_name], value_name)
            return enum_map[type_name][value_name]
        end
    end

    return get(variable_map, ref_name, nothing)
end

function baseModelica_to_ModelingToolkit(package::BaseModelicaPackage)
    return eval_AST(package)
end
