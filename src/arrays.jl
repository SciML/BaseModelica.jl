# Array lowering. The default expands declarations and equations into scalar symbols.
# In :keep mode supported declarations use MTK array symbols and whole-array equations.
# Both representations share the Modelica indexing, operator and function semantics below.

const ARRAY_MODE = Ref(:scalarize)
const kept_array_dims = Dict{Symbol, Tuple}()

function validate_array_mode(arrays)
    (arrays === :scalarize || arrays === :keep) ||
        throw(ArgumentError("arrays must be :scalarize or :keep, got $(repr(arrays))"))
    return arrays
end

# Runtime axes allow arbitrary rank without eval or generated code.
function declare_array(name, dims, type; parameter = false, tunable = true, discrete = false)
    ranges = map(Base.OneTo, dims)
    discrete && return only(@discretes $name(t)[ranges...])
    if parameter
        return only(@parameters $name[ranges...]::type [tunable = tunable])
    end
    return only(@variables $name(t)[ranges...])
end

array_attribute(name, value) = haskey(kept_array_dims, name) && !is_array(value) ?
    fill(value, kept_array_dims[name]) : value

# array component name => names of its scalar elements, with the array's shape
const array_components = Dict{Symbol, Array{Symbol}}()

# name of a scalarized element (`"x[1]"`) => name of its array (`"x"`)
const scalarized_from = Dict{String, String}()

# Values of the parameters and constants that array sizes can be computed from, see
# `structural_scope`
const structural_values = Dict{Symbol, Any}()

# Size of the array dimension being subscripted, the value of `end` in a subscript
const END_SIZE = Ref{Union{Nothing, Int}}(nothing)

# Values of array expressions shared by all elements of a scalarized component, see
# `eval_AST(::BaseModelicaArrayElement)`
const ELEMENT_CACHE = IdDict{Any, Any}()

# Only structural expressions may replace symbolic parameters by their load-time values.
const STRUCTURAL_EVAL = Ref(false)

function with_structural_eval(f)
    old = STRUCTURAL_EVAL[]
    STRUCTURAL_EVAL[] = true
    try
        return f()
    finally
        STRUCTURAL_EVAL[] = old
    end
end

eval_dimension(ast) = with_structural_eval(() -> eval_AST(ast))

is_array(x) = x isa AbstractArray

wrap_array_result(x) = x isa SymbolicUtils.BasicSymbolic ? Symbolics.wrap(x) : x

# The subscripts of a declaration, or `nothing`: :antlr stores `nothing` or one
# BaseModelicaArraySubscripts, :julia a (possibly empty) list of them.
function declaration_subscripts(decl)
    subs = decl.array_subs
    isnothing(subs) && return nothing
    if subs isa AbstractVector
        isempty(subs) && return nothing
        subs = only(subs)
    end
    return collect(Any, subs.subscripts)
end

"""
    reference_parts(ref)

The identifiers of component reference `ref` and the subscripts of its last part
(`nothing` without subscripts). Both parsers store the subscripts of a part right after its
identifier in `ref_list`.
"""
function reference_parts(ref::BaseModelicaComponentReference)
    names = String[]
    subscripts = nothing
    for part in ref.ref_list
        if part isa BaseModelicaArraySubscripts
            isnothing(subscripts) ||
                unsupported("component reference with several subscript lists")
            subscripts = collect(Any, part.subscripts)
        else
            isnothing(subscripts) ||
                unsupported("subscripts on a record component (`a[i].b`) are not supported")
            push!(names, String(part.name))
        end
    end
    return names, subscripts
end

reference_name(ref::BaseModelicaComponentReference) = Symbol(join(reference_parts(ref)[1], "."))

element_name(name, index) = string(name, "[", join(Tuple(index), ","), "]")

# A Modelica Integer value (parsed as Float64) as an Int
function to_int(x, what)
    value = parameter_value(x)
    if isnothing(value)
        # e.g. `fill(0.0, n)` for a parameter `n`, whose value is not collected yet
        name = symbol_name(x)
        value = isnothing(name) ? nothing : get(structural_values, name, nothing)
    end
    value isa Number && isinteger(value) ||
        unsupported("$what `$x` is not a constant integer")
    return Int(value)
end

function to_index(x)
    if x isa AbstractArray
        indices = [to_int(v, "array subscript") for v in x]
        isempty(indices) && return 1:0
        length(indices) == 1 && return first(indices):first(indices)
        step = indices[2] - indices[1]
        if step != 0 && all(i -> indices[i] - indices[i - 1] == step, 2:length(indices))
            return first(indices):step:last(indices)
        end
        return indices
    end
    x isa Bool && unsupported("Boolean array subscripts are not supported")
    return to_int(x, "array subscript")
end

to_dim(x) = to_int(x, "array size")

# The number `x` is, or has with the values of the parameters it refers to, or `nothing`
function parameter_value(x)
    value = concrete_value(x)
    isnothing(value) || return value
    x isa Union{Num, SymbolicUtils.BasicSymbolic} || return nothing
    value = resolve_value(x, parameter_val_map)
    # Substitution alone can leave terms such as floor(3 / 2) unevaluated.
    value = SymbolicUtils.substitute(value, Dict(); fold = Val(true))
    concrete = concrete_value(value)
    isnothing(concrete) || return concrete
    # A function can be called from a binding before later parameters have been collected.
    # Their structural values are already available from the array-size pre-pass.
    bindings = Dict{Any, Any}()
    for var in Symbolics.get_variables(value)
        name = symbol_name(Num(var))
        haskey(structural_values, name) && (bindings[var] = structural_values[name])
    end
    return concrete_value(SymbolicUtils.substitute(value, bindings; fold = Val(true)))
end

function with_end_size(f, n)
    old = END_SIZE[]
    END_SIZE[] = n
    try
        return f()
    finally
        END_SIZE[] = old
    end
end

"""
    apply_subscripts(value, subscripts)

`value[subscripts...]` with Modelica semantics: `:` selects a whole dimension, `end` is the
size of the subscripted dimension, a vector subscript slices and omitted trailing subscripts
select whole dimensions.
"""
function apply_subscripts(value, subscripts)
    is_array(value) || unsupported("subscripted expression `$value` is not an array")
    length(subscripts) <= ndims(value) ||
        unsupported("$(length(subscripts)) subscripts for an array with $(ndims(value)) dimensions")
    indices = Any[Colon() for _ in 1:ndims(value)]
    for (k, sub) in enumerate(subscripts)
        sub isa BMColon && continue
        indices[k] = to_index(with_end_size(() -> eval_AST(sub), size(value, k)))
    end
    # MTK symbolic arrays accept range slices but not arbitrary vector subscripts.
    # Materialize only this indexing operation when the selection is non-affine.
    if value isa Symbolics.Arr && (
            any(i -> i isa AbstractVector && !(i isa AbstractRange), indices) ||
                (ModelingToolkitBase.isparameter(value) && any(i -> !(i isa Integer), indices))
        )
        # AtomicArrayDict cannot substitute a nested parameter slice with colon/range
        # indices. Keep the parent parameter whole and expand only the selected read.
        selected = CartesianIndices(size(value))[indices...]
        return map(index -> value[Tuple(index)...], selected)
    end
    return value[indices...]
end

function eval_AST(x::BaseModelicaIdentifier)
    x.name == "end" && return end_size()
    return unsupported("identifier `$(x.name)` in an expression")
end

function end_size()
    isnothing(END_SIZE[]) && unsupported("`end` outside an array subscript")
    return END_SIZE[]
end

eval_AST(x::BaseModelicaArrayReference) = apply_subscripts(eval_AST(x.term), x.indexes.subscripts)

function eval_AST(x::BaseModelicaArrayElement)
    # Every element of a scalarized component evaluates the same modification; evaluate it
    # once. Only expressions outside function bodies and loops are cached: their value does
    # not depend on a local scope.
    cacheable = isnothing(LOCAL_SCOPE[]) && EVAL_MODE[] === :normal
    value = cacheable ? get!(() -> eval_AST(x.expression), ELEMENT_CACHE, x.expression) :
        eval_AST(x.expression)
    return is_array(value) ? value[x.index...] : value
end

# `{a, b, c}`: a vector of scalars, or an array of one more dimension whose first index
# selects the element
function stack_elements(elements)
    isempty(elements) && return Any[]
    any(is_array, elements) || return [el for el in elements]
    all(is_array, elements) || unsupported("array constructor mixes scalars and arrays")
    return stack(elements; dims = 1)
end

eval_AST(array::BaseModelicaArrayConstructor) = stack_elements([eval_AST(el) for el in array.elements])

loop_index_name(index::BaseModelicaForIndex) =
    Symbol(index.ident isa BaseModelicaIdentifier ? index.ident.name : index.ident)

function eval_AST(x::BaseModelicaArrayComprehension)
    name = loop_index_name(x.index)
    outer = LOCAL_SCOPE[]
    elements = map(loop_range(x.index)) do value
        scope = isnothing(outer) ? Dict{Symbol, Any}() : copy(outer)
        scope[name] = value
        with_local_scope(() -> eval_AST(x.expression), scope)
    end
    return stack_elements(elements)
end

# `[a, b; c, d]`: rows are concatenated along the second dimension, then stacked along the
# first; scalars are 1×1 matrices and vectors are columns
function as_matrix_block(x)
    is_array(x) || return fill(x, 1, 1)
    ndims(x) == 1 && return reshape(x, :, 1)
    return x
end

function eval_AST(x::BaseModelicaMatrixConstructor)
    rows = [reduce(hcat, [as_matrix_block(eval_AST(el)) for el in row]) for row in x.rows]
    return reduce(vcat, rows)
end

# ── Operators ────────────────────────────────────────────────────────────────

function check_same_size(a, b, op)
    size(a) == size(b) ||
        throw(DimensionMismatch("`$op` of arrays of sizes $(size(a)) and $(size(b))"))
    return nothing
end

function modelica_add(a, b)
    is_array(a) || is_array(b) || return a + b
    is_array(a) && is_array(b) && check_same_size(a, b, "+")
    return a .+ b
end

function modelica_sub(a, b)
    is_array(a) || is_array(b) || return a - b
    is_array(a) && is_array(b) && check_same_size(a, b, "-")
    return a .- b
end

# `*`: scalar times array, vector·vector (scalar product), matrix·vector, vector·matrix and
# matrix·matrix
function modelica_mul(a, b)
    (is_array(a) && is_array(b)) || return is_array(a) || is_array(b) ? a .* b : a * b
    if ndims(a) == 1 && ndims(b) == 1
        check_same_size(a, b, "*")
        return sum(a .* b)
    elseif ndims(a) == 1 && ndims(b) == 2
        return wrap_array_result(vec(transpose(a) * b))
    end
    return wrap_array_result(a * b)
end

function modelica_div(a, b)
    is_array(b) && unsupported("division by an array; use `./`")
    return is_array(a) ? a ./ b : a / b
end

function modelica_pow(a, b)
    is_array(a) || return a^b
    ndims(a) == 2 && size(a, 1) == size(a, 2) ||
        unsupported("`^` of a non-square array; use `.^`")
    n = to_int(b, "matrix power")
    n >= 0 || unsupported("negative matrix power")
    n == 0 && return [i == j ? one(eltype(a)) : zero(eltype(a)) for i in axes(a, 1), j in axes(a, 2)]
    n == 1 && return a
    # Symbolics rewrites A*A back to A^2, which MTK cannot flatten. Expand
    # only this operation into scalar expressions; declarations stay as arrays.
    a isa Symbolics.Arr && (a = collect(a))
    result = a
    for _ in 2:n
        result = wrap_array_result(result * a)
    end
    return result
end

# Function algorithms allocate Any buffers for element assignments. Tighten numeric
# buffers before Symbolics infers an array expression's element type from eltype.
function typed_numeric_array(value)
    value isa Array && !isconcretetype(eltype(value)) || return value
    all(x -> x isa Number, value) || return value
    isempty(value) && return value
    type = mapreduce(typeof, promote_type, value)
    return convert(Array{type, ndims(value)}, value)
end

function modelica_ifelse(c, a, b)
    (a isa NamedTuple || b isa NamedTuple) &&
        unsupported("if branches must return records with matching fields")
    is_array(a) || is_array(b) || return ifelse(c, a, b)
    a, b = typed_numeric_array(a), typed_numeric_array(b)
    if (a isa Array && any(x -> x isa NamedTuple, a)) ||
            (b isa Array && any(x -> x isa NamedTuple, b))
        return broadcast((x, y) -> modelica_ifelse(c, x, y), a, b)
    end
    # Use the registered scalar operation: an opaque recursive closure makes the
    # symbolic broadcast infer Any and loses numeric array semantics.
    return broadcast(ifelse, c, a, b)
end

# An equation between two expressions, one equation per element for arrays
function equate(lhs, rhs)
    (lhs isa NamedTuple || rhs isa NamedTuple) &&
        unsupported("record equation requires records with the same fields on both sides")
    is_array(lhs) || is_array(rhs) || return lhs ~ rhs
    is_array(lhs) && is_array(rhs) && check_same_size(lhs, rhs, "=")
    left, right = broadcast_pair(lhs, rhs)
    if any(x -> x isa NamedTuple, left) || any(x -> x isa NamedTuple, right)
        return reduce(vcat, (vcat(equate(l, r)) for (l, r) in zip(left, right)); init = Equation[])
    end
    scalar_boolean = !isempty(relation_boolean_syms) && (
        (left isa Array && any(x -> !isnothing(relation_boolean_name(x)), left)) ||
            (right isa Array && any(x -> !isnothing(relation_boolean_name(x)), right))
    )
    # A fallback declaration is a concrete container of scalar symbols. Keep
    # its equations scalar too, so conditional branches match unrolled loops
    # and their RHSs retain scalar semantics (including zero in no-else branches).
    ARRAY_MODE[] === :keep && left isa Symbolics.Arr && !scalar_boolean &&
        return Equation(left, right)
    return vec(Equation[l ~ r for (l, r) in zip(left, right)])
end

broadcast_pair(a, b) = (is_array(a) ? a : fill(a, size(b)), is_array(b) ? b : fill(b, size(a)))

# ── Built-in functions on arrays ─────────────────────────────────────────────

# Built-in scalar functions that apply elementwise to array arguments (Spec 12.4.6)
const ELEMENTWISE_FUNCTIONS = Set(
    [
        :der, :sin, :cos, :tan, :asin, :acos, :atan, :atan2, :sinh, :cosh, :tanh, :exp, :log,
        :log10, :abs, :sign, :sqrt, :div, :mod, :rem, :ceil, :floor, :integer, :delay,
        :semiLinear,
    ]
)

function call_builtin(name::Symbol, args)
    f = function_map[name]
    if STRUCTURAL_EVAL[] && name in (:floor, :ceil, :integer, :div)
        args = map(args) do arg
            if is_array(arg)
                map(x -> something(parameter_value(x), x), arg)
            else
                something(parameter_value(arg), arg)
            end
        end
    end
    if name === :der && ARRAY_MODE[] === :keep
        arg = only(args)
        return is_array(arg) && !(arg isa Symbolics.Arr) ? D.(arg) : D(arg)
    end
    if name in ELEMENTWISE_FUNCTIONS && any(is_array, args)
        return broadcast((xs...) -> f(collect(Any, xs)), args...)
    end
    return wrap_array_result(f(args))
end

identity_matrix(n) = [i == j ? 1 : 0 for i in 1:to_dim(n), j in 1:to_dim(n)]

diagonal_matrix(v) = [i == j ? v[i] : zero(v[i]) for i in eachindex(v), j in eachindex(v)]

function cross_product(x, y)
    length(x) == 3 && length(y) == 3 || unsupported("cross expects two 3-vectors")
    return [x[2] * y[3] - x[3] * y[2], x[3] * y[1] - x[1] * y[3], x[1] * y[2] - x[2] * y[1]]
end

function skew_matrix(x)
    length(x) == 3 || unsupported("skew expects a 3-vector")
    z = zero(x[1])
    return [z -x[3] x[2]; x[3] z -x[1]; -x[2] x[1] z]
end

symmetric_matrix(A) = [i <= j ? A[i, j] : A[j, i] for i in axes(A, 1), j in axes(A, 2)]

function promote_array(x, n)
    n = to_int(n, "promote() dimension")
    dims = is_array(x) ? size(x) : ()
    n >= length(dims) || unsupported("promote() dimension must be at least ndims(A)")
    n == length(dims) && return x
    shape = (dims..., ntuple(_ -> 1, n - length(dims))...)
    return is_array(x) ? reshape(x, shape) : fill(x, shape)
end

function to_scalar(x)
    is_array(x) || return x
    all(==(1), size(x)) || unsupported("scalar() requires all dimensions to have size 1")
    return only(x)
end

function to_vector(x)
    is_array(x) || return [x]
    count(>(1), size(x)) <= 1 || unsupported("vector() of an array with more than one dimension of size > 1")
    return vec(x)
end

function to_matrix(x)
    (!is_array(x) || ndims(x) < 2) && return promote_array(x, 2)
    all(==(1), size(x)[3:end]) ||
        unsupported("matrix() requires dimensions after the first two to have size 1")
    return reshape(x, size(x, 1), size(x, 2))
end

reduce_or_scalar(f, reduction, x) = length(x) == 1 && is_array(x[1]) ? reduction(x[1]) : f(x...)

# ── Scalarization of array components ────────────────────────────────────────

# The kind of value an array size can be computed from: numbers and arrays of numbers
function structural_value(value)
    if is_array(value)
        values = map(structural_value, value)
        return any(isnothing, values) ? nothing : values
    end
    value isa Union{Number, AbstractString} && !(value isa Num) && return value
    return concrete_value(value)
end

"""
    structural_scope(components)

The values of the parameters and constants of `components` whose bindings are numbers, or
expressions of other such values, such as `n` in `parameter Integer n = 3; Real x[n];`.
Used to compute array sizes; the components are translated as usual afterwards.
"""
function structural_scope(components)
    bindings = Tuple{Symbol, Any}[]
    for comp in components
        comp.type_prefix.dpc in ("parameter", "constant") || continue
        declaration = comp.component_list[1].declaration
        expr = binding_expression(declaration)
        isnothing(expr) || push!(bindings, (Symbol(declaration.ident[1].name), expr))
    end
    scope = Dict{Symbol, Any}()
    n_tstops = length(tstops_collection)
    progress = true
    while progress
        progress = false
        for (name, expr) in bindings
            haskey(scope, name) && continue
            value = try
                structural_value(with_local_scope(() -> eval_dimension(expr), scope))
            catch
                nothing
            end
            isnothing(value) && continue
            scope[name] = value
            progress = true
        end
    end
    # Evaluating if-expressions records time events; these evaluations are not the model's
    resize!(tstops_collection, n_tstops)
    return scope
end

function array_size(name, subscripts, declaration, scope)
    dims = map(enumerate(subscripts)) do (k, sub)
        sub isa BMColon && return nothing
        value = try
            with_local_scope(() -> eval_dimension(sub), scope)
        catch e
            e isa UnsupportedFeatureError || rethrow()
            nothing
        end
        value = isnothing(value) ? nothing : concrete_value(value)
        value isa Number && isinteger(value) ||
            unsupported("size of array `$name` is not a constant integer: $(subscripts[k])")
        return Int(value)
    end
    any(isnothing, dims) || return Tuple(dims)
    # `x[:] = {1, 2, 3}`: the size comes from the binding
    value = get(scope, Symbol(name), nothing)
    if isnothing(value)
        expr = binding_expression(declaration)
        value = isnothing(expr) ? nothing :
            try
                with_local_scope(() -> eval_AST(expr), scope)
        catch
                nothing
        end
    end
    is_array(value) && ndims(value) == length(dims) ||
        unsupported("size of array `$name` declared with `:` cannot be determined from its binding")
    return Tuple(something(d, size(value, k)) for (k, d) in enumerate(dims))
end

function split_modification(mod::BaseModelicaModification, index)
    class_modifications = map(mod.class_modifications) do arg
        arg isa BaseModelicaClassModificationArg && !isnothing(arg.modification) || return arg
        # `each` applies this entire modifier to every component of the current array.
        # Consume the marker here; a field array can then split its own modifiers later.
        modification = arg.each ? arg.modification : split_modification(arg.modification, index)
        BaseModelicaClassModificationArg(arg.name, modification)
    end
    exprs = isnothing(mod.expr) || isempty(mod.expr) ? mod.expr :
        Any[BaseModelicaArrayElement(mod.expr[end], index)]
    return BaseModelicaModification(class_modifications, exprs)
end

function split_modification(mods::AbstractVector, index)
    isempty(mods) && return mods
    return Any[split_modification(only(mods), index)]
end

split_modification(::Nothing, index) = nothing

"""
    scalarize_components(components)

`components` with every array component replaced by one scalar component per element,
named like `x[1]` or `A[1,2]`, in column-major order. Fills `array_components` and
`scalarized_from`.
"""
function scalarize_components(components; arrays = :scalarize, equations = [], parameter_equations = [], backend = MTKEventsBackend())
    empty!(kept_array_dims)
    ARRAY_MODE[] = validate_array_mode(arrays)
    empty!(array_components)
    empty!(scalarized_from)
    empty!(structural_values)
    empty!(ELEMENT_CACHE)
    any(comp -> has_array_subscripts(comp.component_list[1].declaration), components) ||
        return components
    scope = structural_scope(components)
    merge!(structural_values, scope)
    fallback = arrays === :keep ? array_fallback_context(equations, parameter_equations) : nothing
    result = []
    for comp in components
        length(comp.component_list) == 1 ||
            unsupported("component clauses declaring several components are not supported")
        component = comp.component_list[1]
        declaration = component.declaration
        subscripts = declaration_subscripts(declaration)
        if isnothing(subscripts)
            push!(result, comp)
            continue
        end
        name = String(declaration.ident[1].name)
        dims = array_size(name, subscripts, declaration, scope)
        reason = if arrays === :keep
            any(iszero, dims) ? "empty array has no symbolic elements" :
                array_fallback_reason(comp, subscripts, scope, fallback, backend)
        else
            nothing
        end
        if arrays === :keep && isnothing(reason)
            kept_array_dims[Symbol(name)] = dims
            push!(result, comp)
            continue
        end
        arrays === :keep && @debug "Scalarizing array component" variable = name reason
        names = Array{Symbol}(undef, dims)
        for index in CartesianIndices(dims)
            element = element_name(name, Tuple(index))
            names[index] = Symbol(element)
            scalarized_from[element] = name
            element_declaration = BaseModelicaDeclaration(
                [BaseModelicaIdentifier(element)], nothing,
                split_modification(declaration.modification, Tuple(index))
            )
            push!(
                result, BaseModelicaComponentClause(
                    comp.type_prefix, comp.type_specifier,
                    [BaseModelicaComponentDeclaration(element_declaration, component.comment)]
                )
            )
        end
        array_components[Symbol(name)] = names
    end
    return result
end

# The current symbols (or inlined values) of the elements of array component `name`.
# Initial algorithms write scalarized names into their local scope; subsequent array
# references, including slices and reductions, must see those writes too.
function element_array(name::Symbol)
    scope = LOCAL_SCOPE[]
    return map(array_components[name]) do n
        if !isnothing(scope) && haskey(scope, n)
            return scope[n]
        end
        return get(variable_map, n, nothing)
    end
end

"""
    scalar_element_name(ref)

The name of the scalar variable that `ref` refers to: its name, or for `x[2]` with constant
subscripts the scalarized element name `x[2]`. `nothing` for a reference to several elements.
"""
function scalar_element_name(ref::BaseModelicaComponentReference)
    names, subscripts = reference_parts(ref)
    name = Symbol(join(names, "."))
    haskey(array_components, name) || return name
    isnothing(subscripts) && return nothing
    selected = apply_subscripts(array_components[name], subscripts)
    return selected isa Symbol ? selected : nothing
end

# Names of the scalar variables that `ref` may refer to: an array reference with
# subscripts that are not constant may refer to any element.
function element_names(ref::BaseModelicaComponentReference)
    names, subscripts = reference_parts(ref)
    name = Symbol(join(names, "."))
    haskey(array_components, name) || return [name]
    elements = array_components[name]
    isnothing(subscripts) && return vec(elements)
    # This pre-scan runs before the model's symbols are declared. Structural parameter
    # values can already resolve constant indices, ranges, slices and `end`.
    selected = try
        with_local_scope(() -> apply_subscripts(elements, subscripts), structural_values)
    catch err
        # A dynamic index may refer to any element. Its expression can fail evaluation
        # before symbols exist (e.g. `i + 1`), as well as fail conversion to an integer.
        err isa Union{UnsupportedFeatureError, MethodError} || rethrow()
        return vec(elements)
    end
    return selected isa Symbol ? [selected] : vec(selected)
end

# Scan model equations once, rather than once for every array declaration.
function array_fallback_context(equations, parameter_equations)
    element_overrides = Set{Symbol}()
    for eq in parameter_equations
        names, subs = reference_parts(eq.component_reference)
        isnothing(subs) || push!(element_overrides, Symbol(join(names, ".")))
    end
    indexed_initial_targets = Set{Symbol}()
    event_updated = Set{Symbol}()
    conditional_targets = Set{Symbol}()
    function scan(node; in_if = false, in_when = false)
        node = inner_equation(node)
        if node isa BaseModelicaAlgorithmSection && node.initial
            for st in node.statements
                st isa BaseModelicaAssignment || continue
                names, subs = reference_parts(st.target)
                isnothing(subs) || push!(indexed_initial_targets, Symbol(join(names, ".")))
            end
            return
        elseif node isa BaseModelicaWhenEquation
            foreach(body -> scan(body; in_if, in_when = true), node.thens)
            return
        elseif node isa BaseModelicaIfEquation
            # Branch matching currently compares whole LHS expressions. A loop
            # slice and a whole array may denote the same elements but compare
            # differently as MTK arrays; scalar declarations avoid that mismatch.
            foreach(body -> scan(body; in_if = true, in_when), node.thens)
            return
        elseif node isa BaseModelicaSimpleEquation && node.lhs isa BaseModelicaComponentReference
            name = reference_name(node.lhs)
            in_if && push!(conditional_targets, name)
            in_when && push!(event_updated, name)
        end
        if node isa Union{AbstractVector, Tuple}
            foreach(child -> scan(child; in_if, in_when), node)
        elseif node isa BaseModelicaASTNode
            for field in fieldnames(typeof(node))
                scan(getfield(node, field); in_if, in_when)
            end
        end
        return
    end
    scan(equations)
    return (; event_updated, element_overrides, conditional_targets, indexed_initial_targets)
end

# Fallbacks are local to a declaration. The MTK event adapter accepts array discretes;
# other backends retain their scalar declaration interface.
function array_fallback_reason(comp, subscripts, scope, fallback, backend)
    decl = only(comp.component_list).declaration
    name = Symbol(first(decl.ident).name)
    comp.type_specifier.type == "String" && return "String components have no MTK numeric representation"
    event_updated = comp.type_prefix.dpc == "discrete" || name in fallback.event_updated
    comp.type_specifier.type == "Boolean" && comp.type_prefix.dpc != "parameter" && !event_updated &&
        return "relation-defined Boolean uses scalar 0/1 discretes"
    refs = referenced_names!(Set{String}(), subscripts)
    any(n -> Symbol(n) in keys(scope), refs) && return "parameter-dependent size evaluated at load"
    comp.type_prefix.dpc == "constant" && return "constant array is inlined elementwise"
    event_updated && !(backend isa MTKEventsBackend) && return "scalar discrete backend interface"
    name in fallback.element_overrides &&
        return "element guess/parameter override (MTK array metadata limitation)"
    name in fallback.indexed_initial_targets && return "indexed initial algorithm assignment uses scalar targets"
    name in fallback.conditional_targets && return "if-equation target requires scalar branch matching"
    # MTK accepts array starts and guesses, but fixed is a declaration-wide decision.
    fixed = try
        with_local_scope(() -> get_class_modification_value(decl.modification, "fixed"), scope)
    catch
        nothing
    end
    is_array(fixed) && return "per-element fixed attributes"
    selection = try
        with_local_scope(() -> get_class_modification_value(decl.modification, "stateSelect"), scope)
    catch
        nothing
    end
    is_array(selection) && !isempty(selection) && !all(==(first(selection)), selection) &&
        return "non-uniform per-element stateSelect attributes"
    return nothing
end

# A conservative vectorization of scalar loop expressions. The index may only occur
# inside a subscript. Products/divisions/powers in the scalar body become broadcasts;
# matrix operations and reductions are left to the ordinary, unrolled path.
function elementwise_loop_ast(node, index)
    if node isa BaseModelicaComponentReference
        names, subs = reference_parts(node)
        Symbol(first(names)) == index && return nothing
        if !isnothing(subs)
            count(sub -> string(index) in referenced_names!(Set{String}(), sub), subs) <= 1 ||
                return nothing
            all(sub -> affine_loop_subscript(sub, index), subs) || return nothing
        end
        return node
    elseif node isa Union{BaseModelicaNumber, BaseModelicaBool, BaseModelicaString}
        return node
    elseif node isa BaseModelicaFunctionCall
        Symbol(function_call_name(node)) in ELEMENTWISE_FUNCTIONS || return nothing
        args = map(arg -> elementwise_loop_ast(arg, index), node.args.args)
        any(isnothing, args) && return nothing
        return BaseModelicaFunctionCall(node.func_name, BaseModelicaFunctionArgs(args))
    elseif node isa Union{
            BaseModelicaSum, BaseModelicaMinus, BaseModelicaProd, BaseModelicaDivide,
            BaseModelicaFactor, BaseModelicaUnaryMinus, BaseModelicaParens,
            BaseModelicaElementWiseSum, BaseModelicaElementWiseMinus,
            BaseModelicaElementWiseProd, BaseModelicaElementWiseDivide,
            BaseModelicaElementWiseFactor,
        }
        args = map(fieldnames(typeof(node))) do field
            elementwise_loop_ast(getfield(node, field), index)
        end
        any(isnothing, args) && return nothing
        type = node isa BaseModelicaProd ? BaseModelicaElementWiseProd :
            node isa BaseModelicaDivide ? BaseModelicaElementWiseDivide :
            node isa BaseModelicaFactor ? BaseModelicaElementWiseFactor : typeof(node)
        return type(args...)
    end
    return nothing
end

function vectorize_for_equation(for_eq)
    ARRAY_MODE[] === :keep || return nothing
    index = loop_index_name(for_eq.index)
    range = loop_range(for_eq.index)
    isempty(range) && return Equation[]
    templates = Tuple{Any, Any}[]
    for eq in for_eq.equations
        inner = inner_equation(eq)
        inner isa BaseModelicaSimpleEquation || return nothing
        lhs = elementwise_loop_ast(inner.lhs, index)
        rhs = elementwise_loop_ast(inner.rhs, index)
        (isnothing(lhs) || isnothing(rhs)) && return nothing
        push!(templates, (lhs, rhs))
    end
    outer = LOCAL_SCOPE[]
    scope = isnothing(outer) ? Dict{Symbol, Any}() : copy(outer)
    return with_local_scope(scope) do
        # All expressions must have scalar semantics before the index is replaced by
        # a vector; this excludes implicit matrix products and unindexed array leaves.
        scope[index] = first(range)
        for (lhs, rhs) in templates
            (is_array(eval_AST(lhs)) || is_array(eval_AST(rhs))) && return nothing
        end
        scope[index] = range
        result = Equation[]
        for (lhs, rhs) in templates
            left, right = eval_AST(lhs), eval_AST(rhs)
            is_array(left) && size(left) == (length(range),) || return nothing
            append!(result, vcat(equate(left, right)))
        end
        return result
    end
end

# Event backends consume scalar equations and state variables. Their returned
# equations are passed to System, including any transformations made by the backend.
function array_event_view(equations, variables, blocks)
    if ARRAY_MODE[] === :keep && !isempty(blocks)
        scalar_equations = reduce(vcat, (vcat(Symbolics.scalarize(eq)) for eq in equations); init = Equation[])
        scalar_variables = Any[]
        for var in variables
            append!(scalar_variables, is_array(var) ? vec(collect(var)) : [var])
        end
        return scalar_equations, scalar_variables
    end
    return equations, variables
end

function array_discrete_starts(starts)
    pairs = Pair{Any, Any}[]
    for name in sort!(collect(keys(starts)))
        var = variable_map[name]
        value = array_attribute(name, starts[name])
        if is_array(var)
            append!(pairs, [var[i] => value[i] for i in CartesianIndices(var)])
        else
            push!(pairs, var => value)
        end
    end
    return pairs
end

# A varying subscript must be affine and contain the index once. Static subscripts
# (including size/end and ranges) keep their ordinary evaluation semantics.
function affine_loop_subscript(node, index)
    string(index) in referenced_names!(Set{String}(), node) || return true
    if node isa BaseModelicaComponentReference
        return length(node.ref_list) == 1 && Symbol(first(node.ref_list).name) == index
    elseif node isa Union{BaseModelicaSum, BaseModelicaMinus, BaseModelicaProd, BaseModelicaDivide}
        left, right = getfield(node, 1), getfield(node, 2)
        varies_left = string(index) in referenced_names!(Set{String}(), left)
        varies_right = string(index) in referenced_names!(Set{String}(), right)
        varies_left && varies_right && return false
        node isa BaseModelicaDivide && varies_right && return false
        return affine_loop_subscript(left, index) && affine_loop_subscript(right, index)
    elseif node isa Union{BaseModelicaUnaryMinus, BaseModelicaParens}
        return affine_loop_subscript(getfield(node, 1), index)
    end
    return false
end

# MTK's initial condition dictionary treats arrays atomically. Callbacks consume
# scalar element starts, whereas System must receive one value for the whole array.
function array_initial_conditions(pairs)
    conditions = Dict{Any, Any}(pairs)
    isempty(conditions) && return conditions
    for name in keys(kept_array_dims)
        var = variable_map[name]
        elements = collect(var)
        all(v -> haskey(conditions, v), elements) || continue
        conditions[var] = map(v -> pop!(conditions, v), elements)
    end
    return conditions
end

function array_discrete_initial!(starts, eq)
    inner = eq.equation.equation
    inner isa BaseModelicaSimpleEquation || return false
    ref = inner.lhs
    if ref isa BaseModelicaFunctionCall && function_call_name(ref) == "pre"
        ref = only(ref.args.args)
    end
    ref isa BaseModelicaComponentReference || return false
    name = reference_name(ref)
    haskey(kept_array_dims, name) && name in discrete_variable_names || return false
    _, subs = reference_parts(ref)
    isnothing(subs) && return false
    values = Num.(collect(array_attribute(name, starts[name])))
    indices = [sub isa BMColon ? Colon() : to_index(eval_dimension(sub)) for sub in subs]
    value = with_eval_mode(() -> eval_AST(inner.rhs), :initial)
    values[indices...] = value
    # MTK cannot evaluate a fully numeric symbolic array literal as a parameter
    # initial value. Preserve symbolic starts, but store concrete arrays numerically.
    numbers = map(concrete_value, values)
    starts[name] = all(!isnothing, numbers) ? typed_numeric_array(numbers) : values
    return true
end

# Event state discovery must also descend into literal arrays of expressions.
# Symbolic arrays continue through the ordinary symbolic-expression walker.
differentiated_children(x::AbstractArray) = x

# MTK's ImperativeAffect validator compares an indexed array parameter against a
# list containing its parent array, and incorrectly reports a missing variable.
# These affects are generated from the validated scalar event IR above. Preserve
# their contents and bypass only that redundant MTK check when arrays are present.
function array_callback_part(affect)
    # Symbolic affects carry equations and the list of discrete parameters to save.
    # Regroup element writes so MTK saves the parent array after each event.
    hasproperty(affect, :affect) && hasproperty(affect, :discrete_parameters) || return affect
    eqs = affect.affect
    eqs isa Vector{Equation} || return affect
    rhs = Dict{Any, Any}(eq.lhs => eq.rhs for eq in eqs)
    replaced = Set{Any}()
    result = Equation[]
    parameters = copy(affect.discrete_parameters)
    for name in keys(kept_array_dims)
        name in discrete_variable_names || continue
        var = variable_map[name]
        elements = map(Symbolics.unwrap, collect(var))
        any(el -> haskey(rhs, el), elements) || continue
        values = map(el -> get(rhs, el, ModelingToolkit.Pre(el)), elements)
        push!(result, Equation(var, values))
        union!(replaced, elements)
        filter!(el -> !(el in replaced), parameters)
        push!(parameters, Symbolics.unwrap(var))
    end
    isempty(replaced) && return affect
    append!(result, filter(eq -> !(eq.lhs in replaced), eqs))
    return typeof(affect)(result, unique(parameters))
end

# Only the built-in backend's validated, explicit when-body assignments use this
# path. Other backends can still supply symbolic affect systems with algebraics.
function array_mtk_affect(equations, discretes)
    arrays = Any[
        Symbolics.unwrap(variable_map[name]) for name in keys(kept_array_dims) if
            name in discrete_variable_names || !ModelingToolkitBase.isparameter(variable_map[name])
    ]
    any(eq -> array_affect_reads_written(eq.lhs, arrays), equations) || return equations
    # Opaque whole-array reads can conceal element dependencies (e.g. a reduction).
    # Leave those systems with MTK rather than assuming entry values are sufficient.
    any(eq -> array_affect_whole_read(eq.rhs, arrays), equations) && return equations
    # Resolve acyclic plain discrete dependencies in the simultaneous assignment
    # system. Keep MTK's equation solver for cycles and implicit dependencies.
    pending = copy(equations)
    resolved = Dict{Any, Any}()
    while !isempty(pending)
        before = length(pending)
        targets = [eq.lhs for eq in pending]
        filter!(pending) do eq
            array_affect_reads_written(eq.rhs, targets) && return true
            resolved[eq.lhs] = array_affect_substitute(eq.rhs, resolved)
            return false
        end
        length(pending) == before && return equations
    end
    equations = Equation[eq.lhs ~ resolved[eq.lhs] for eq in equations]
    callback = ModelingToolkitBase.SymbolicDiscreteCallback(
        true, equations; discrete_parameters = discretes
    )
    affect = array_callback_part(callback.affect)
    result = copy(affect.affect)
    # These are explicit simultaneous assignments from the validated event IR.
    # Compiling a second symbolic system lets MTK alias an updated array element
    # back to an algebraic read, or reconstruct a partially integrated state array
    # from its own missing parent. Evaluate all old-value reads together instead.
    filter!(eq -> !isequal(eq.rhs, Symbolics.unwrap(ModelingToolkit.Pre(eq.lhs))), result)
    names = Tuple(Symbol(:value, i) for i in eachindex(result))
    values = map(eq -> array_affect_value(eq.rhs), result)
    return ModelingToolkitBase.ImperativeAffect(
        ArrayEventAssignment();
        observed = NamedTuple{names}(Tuple(values)),
        modified = NamedTuple{names}(Tuple(eq.lhs for eq in result)),
        skip_checks = true
    )
end

function array_affect_whole_read(x, arrays)
    x = Symbolics.unwrap(x)
    x isa Union{AbstractArray, Tuple} && return any(el -> array_affect_whole_read(el, arrays), x)
    any(isequal(x), arrays) && return true
    SymbolicUtils.iscall(x) || return false
    op = SymbolicUtils.operation(x)
    op isa ModelingToolkitBase.Pre && return false
    args = SymbolicUtils.arguments(x)
    # A static element read has a precise dependency, handled below.
    if op === getindex && any(isequal(first(args)), arrays)
        return any(arg -> array_affect_whole_read(arg, arrays), args[2:end])
    end
    return any(arg -> array_affect_whole_read(arg, arrays), args)
end

function array_affect_reads_written(x, written)
    x = Symbolics.unwrap(x)
    x isa Union{AbstractArray, Tuple} && return any(el -> array_affect_reads_written(el, written), x)
    any(isequal(x), written) && return true
    SymbolicUtils.iscall(x) || return false
    SymbolicUtils.operation(x) isa ModelingToolkitBase.Pre && return false
    return any(arg -> array_affect_reads_written(arg, written), SymbolicUtils.arguments(x))
end

function array_affect_substitute(x, resolved)
    x = Symbolics.unwrap(x)
    x isa Union{AbstractArray, Tuple} && return map(el -> array_affect_substitute(el, resolved), x)
    haskey(resolved, x) && return resolved[x]
    SymbolicUtils.iscall(x) || return x
    SymbolicUtils.operation(x) isa ModelingToolkitBase.Pre && return x
    return SymbolicUtils.substitute(
        x, Dict(arg => array_affect_substitute(arg, resolved) for arg in SymbolicUtils.arguments(x));
        fold = Val(false)
    )
end

# ImperativeAffect observes every RHS before invoking the setters. `Pre` here
# denotes the value at entry to this affect; Modelica event snapshots have already
# been replaced by the event backend's separate snapshot parameters.
function array_affect_value(x)
    x = Symbolics.unwrap(x)
    x isa Union{AbstractArray, Tuple} && return map(array_affect_value, x)
    SymbolicUtils.iscall(x) || return x
    op = SymbolicUtils.operation(x)
    args = SymbolicUtils.arguments(x)
    op isa ModelingToolkitBase.Pre && return array_affect_value(only(args))
    return SymbolicUtils.substitute(
        x, Dict(arg => array_affect_value(arg) for arg in args); fold = Val(false)
    )
end

struct ArrayEventAssignment end
function (::ArrayEventAssignment)(modified, observed, ctx, integ)
    return observed
end

# MTKBase has no public callback remake API that preserves compiled affects and
# every callback option. Keep its internal positional reconstruction here, shared
# by both array adapters. Mapping every field also covers initialize/finalize and
# negative-edge affects without resetting root finding or initialization options.
# The retained-array tests check this contract for both callback types; revisit
# this adapter if MTK changes their constructors or introduces a public remake.
function array_map_callback_affects(f, callback)
    return typeof(callback)((f(getfield(callback, field)) for field in fieldnames(typeof(callback)))...)
end

# MTK analytically integrates zero-derivative states into parameters. Symbolic
# affects handle this mapping internally; our explicit array adapter must resolve
# its reinit targets after compilation, before setters and save clocks are built.
function array_reinit_callback_targets(sys)
    integrated = ModelingToolkitBase.analytically_integrated(sys)
    isempty(integrated) && return sys
    changed = false
    function resolve(affect)
        affect isa ModelingToolkitBase.ImperativeAffect || return affect
        affect.f isa ArrayEventAssignment || return affect
        modified = [get(integrated, Symbolics.unwrap(var), var) for var in affect.modified]
        isequal(modified, affect.modified) && return affect
        changed = true
        return ModelingToolkitBase.ImperativeAffect(
            affect.f;
            observed = NamedTuple{Tuple(affect.obs_syms)}(Tuple(affect.obs)),
            modified = NamedTuple{Tuple(affect.mod_syms)}(Tuple(modified)),
            ctx = affect.ctx, skip_checks = affect.skip_checks
        )
    end
    callbacks = map(ModelingToolkitBase.discrete_events(sys)) do callback
        array_map_callback_affects(resolve, callback)
    end
    changed || return sys
    sys = ConstructionBase.setproperties(sys; discrete_events = callbacks)
    # MTKBase internal contract: completing again rebuilds parameter partitions
    # and save clocks for the new targets, but drops parameter_bindings_graph.
    # Preserve that graph explicitly until MTK offers a public callback-remake
    # API. Constant-state reinit tests check both old and new saved values.
    bindings_graph = ModelingToolkitBase.get_parameter_bindings_graph(sys)
    sys = ModelingToolkitBase.complete(sys; flatten = false)
    return ConstructionBase.setproperties(sys; parameter_bindings_graph = bindings_graph)
end

function touches_kept_discrete_array(x)
    x = Symbolics.unwrap(x)
    for name in keys(kept_array_dims)
        name in discrete_variable_names || continue
        isequal(x, Symbolics.unwrap(variable_map[name])) && return true
    end
    x isa AbstractArray && return any(touches_kept_discrete_array, x)
    SymbolicUtils.iscall(x) || return false
    return any(touches_kept_discrete_array, SymbolicUtils.arguments(x))
end

function array_callback_part(affect::ModelingToolkitBase.ImperativeAffect)
    # Other imperative callbacks, including the event-iteration driver, still
    # receive MTK's normal validation even when the model has array discretes.
    any(touches_kept_discrete_array, affect.obs) ||
        any(touches_kept_discrete_array, affect.modified) || return affect
    return ModelingToolkitBase.ImperativeAffect(
        affect.f;
        observed = NamedTuple{Tuple(affect.obs_syms)}(Tuple(affect.obs)),
        modified = NamedTuple{Tuple(affect.mod_syms)}(Tuple(affect.modified)),
        ctx = affect.ctx, skip_checks = true
    )
end
function array_callbacks(callbacks)
    any(name -> name in discrete_variable_names, keys(kept_array_dims)) || return callbacks
    return map(callbacks) do callback
        array_map_callback_affects(array_callback_part, callback)
    end
end
