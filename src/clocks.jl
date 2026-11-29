function call_name(call::BaseModelicaFunctionCall)
    name = call.func_name
    return Symbol(name isa BaseModelicaComponentReference ? first(name.ref_list).name : name.name)
end

function clock_reference(ref)
    ref isa BaseModelicaComponentReference && length(ref.ref_list) == 1 ||
        throw(ArgumentError("Expected a scalar component reference in clocked equation"))
    return Symbol(only(ref.ref_list).name)
end

function periodic_partitions(partitions)
    clocks = Dict{Symbol, Tuple{PeriodicClock, Vector{BaseModelicaSimpleEquation}}}()
    targets = Dict{Symbol, Symbol}()
    for partition in partitions
        for cc in partition.clock_clauses
            name = Symbol(cc.name)
            haskey(clocks, name) && throw(ArgumentError("Duplicate clock $name"))
            cc.expression isa BaseModelicaFunctionCall && call_name(cc.expression) == :Clock ||
                throw(ArgumentError("Expected a periodic Clock declaration for $name"))
            clocks[name] = (eval_AST(cc.expression), BaseModelicaSimpleEquation[])
        end
        for sub in partition.sub_partitions
            length(sub.clock_args) == 1 && only(sub.clock_args).name.name == "clock" ||
                throw(ArgumentError("Expected subpartition(clock = name)"))
            binding = only(sub.clock_args).modification
            binding isa BaseModelicaModification && !isnothing(binding.expr) && length(binding.expr) == 1 ||
                throw(ArgumentError("Expected subpartition(clock = name)"))
            name = clock_reference(only(binding.expr))
            haskey(clocks, name) || throw(ArgumentError("unknown clock $name in subpartition"))
            for item in sub.equations
                item isa BaseModelicaAnyEquation && item.equation isa BaseModelicaSimpleEquation ||
                    throw(ArgumentError("Unsupported clocked equation; expected a scalar assignment"))
                eq = item.equation
                target = clock_reference(eq.lhs)
                haskey(targets, target) && throw(ArgumentError("Duplicate clocked assignment for $target"))
                targets[target] = name
                push!(clocks[name][2], eq)
            end
        end
    end
    return clocks, targets
end

function clocked_rhs(expr, name, targets, clocks, samples)
    recur(x) = clocked_rhs(x, name, targets, clocks, samples)
    if expr isa BaseModelicaFunctionCall
        op = call_name(expr)
        args = expr.args.args
        if op == :previous
            length(args) == 1 || throw(ArgumentError("Expected previous(variable)"))
            var = clock_reference(only(args))
            get(targets, var, nothing) == name || throw(ArgumentError("previous($var) requires a variable on clock $name"))
            return ModelingToolkit.Pre(variable_map[var])
        elseif op == :sample
            length(args) in (1, 2) || throw(ArgumentError("Expected sample(signal[, clock])"))
            sampled_on = length(args) == 2 ? clock_reference(args[2]) : name
            haskey(clocks, sampled_on) || throw(ArgumentError("unknown clock $sampled_on in sample"))
            sampled_on == name || throw(ArgumentError("Sample clock $sampled_on differs from subpartition clock $name"))
            input = clock_reference(first(args))
            signal = eval_AST(first(args))
            (isnothing(signal) || haskey(targets, input)) &&
                throw(ArgumentError("Expected a continuous signal in sample($input)"))
            sampled = ModelingToolkit.Sample(clocks[sampled_on][1])(signal)
            samples[sampled] = signal
            return sampled
        end
        op in (
            :abs, :sign, :sqrt, :min, :max, :sin, :cos, :tan, :asin, :acos, :atan, :atan2,
            :sinh, :cosh, :tanh, :exp, :log, :log10, :div, :mod, :rem, :ceil, :floor, :integer,
        ) ||
            throw(ArgumentError("Unsupported function $op in clocked equation"))
        return function_map[op](map(recur, args))
    elseif expr isa BaseModelicaComponentReference
        var = clock_reference(expr)
        value = eval_AST(expr)
        isnothing(value) && throw(ArgumentError("Unknown clocked equation operand $var"))
        if haskey(targets, var)
            targets[var] == name || throw(ArgumentError("Clocked variable $var belongs to a different clock"))
        elseif !ModelingToolkitBase.isparameter(value)
            throw(ArgumentError("Use sample($var) to read a continuous signal in a clocked equation"))
        end
        return value
    end
    result = expr isa BaseModelicaExpr ? eval_expression(expr, recur) : nothing
    isnothing(result) && throw(ArgumentError("Unsupported expression in clocked equation"))
    return result
end

# Recover simple periods such as 1/10 when they round back to the supplied
# time. Otherwise use the exact floating-point value.
function grid_rational(x)
    q = rationalize(BigInt, x)
    return oftype(x, q) == x ? q : Rational{BigInt}(x)
end

function sample_grid(now, start, interval)
    origin = oftype(now, start)
    step = oftype(now, interval)
    isfinite(origin) || throw(ArgumentError("Expected a finite sample start time"))
    isfinite(step) && step > 0 || throw(ArgumentError("Expected a positive finite sampling interval"))
    now < origin && return (false, origin)

    # Compute from the origin even if more than typemax(Int) ticks precede now.
    # Compare at the solver's time precision, including for decimal endpoints.
    first_tick = grid_rational(origin)
    period = grid_rational(step)
    index = round(BigInt, (Rational{BigInt}(now) - first_tick) / period)
    nearest = first_tick + index * period
    tick = oftype(now, nearest)
    following = tick > now ? tick : oftype(now, nearest + period)
    following > now || throw(ArgumentError("Sampling interval is below the time resolution at $now"))
    return (tick == now, following)
end

sample_on_grid(now, start, interval) = first(sample_grid(now, start, interval))
Symbolics.@register_symbolic sample_on_grid(now, start, interval)::Bool

function initial_when_affect(condition, affects)
    return Equation[eq.lhs ~ ifelse(condition, eq.rhs, ModelingToolkit.Pre(eq.lhs)) for eq in affects]
end

# Schedule one absolute tick at a time. A numeric MTK periodic callback measures its
# phase from the problem start, which can differ from the start declared in sample().
function periodic_callbacks(start, interval, affects, discretes, parameters)
    name = gensym(:next_tick)
    next_tick = ModelingToolkitBase.setdefault(only(@discretes($name(t))), 0.0)
    push!(parameters, next_tick)
    condition = t == next_tick
    initialize = isnothing(start) ? affects : initial_when_affect(sample_on_grid(t, start, interval), affects)
    update = ModelingToolkitBase.SymbolicDiscreteCallback(
        condition, affects; initialize, discrete_parameters = discretes, iv = t
    )
    function schedule(_, times, _, integrator)
        t0, stop = integrator.sol.prob.tspan
        t0 <= stop || throw(ArgumentError("Periodic sampling requires forward integration"))
        origin = isnothing(start) ? t0 : times.start
        _, tick = sample_grid(integrator.t, origin, times.interval)
        tick <= stop && add_tstop!(integrator, tick)
        return (; next_tick = tick)
    end
    advance = ModelingToolkitBase.ImperativeAffect(
        schedule; modified = (; next_tick), observed = (; start = something(start, 0.0), interval)
    )
    timer = ModelingToolkitBase.SymbolicDiscreteCallback(condition, advance; initialize = advance)
    return (update, timer)
end

function clock_callbacks(clocks, targets, equations, parameters)
    callbacks = ModelingToolkitBase.SymbolicDiscreteCallback[]
    for (name, (clock, assignments)) in clocks
        affects = Equation[]
        for eq in assignments
            samples = Dict()
            rhs = clocked_rhs(eq.rhs, name, targets, clocks, samples)
            for (sample, signal) in samples
                # A held algebraic signal can change in another simultaneous callback.
                # Sampling it requires a common left-limit snapshot across partitions.
                isequal(signal, t) || any(eq -> isequal(eq.lhs, D(signal)), equations) ||
                    throw(ArgumentError("Clocked sample input must be time or an explicit continuous ODE state; got $signal"))
                samples[sample] = ModelingToolkit.Pre(signal)
            end
            push!(affects, eval_AST(eq.lhs) ~ substitute(rhs, samples))
        end
        isempty(affects) && continue
        append!(
            callbacks, periodic_callbacks(nothing, clock.dt, affects, [eq.lhs for eq in affects], parameters)
        )
    end

    return callbacks
end
