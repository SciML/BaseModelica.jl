# Mapping from Modelica built-in functions to Julia functions.
#
# Reference: Modelica Language Specification v3.6, Sections 3.7.1-3.7.5
# BaseModelica (flat Modelica) subset: MCP 0031 functions.md
#
# Functions are categorized by their Modelica specification section.
# Each entry takes a vector of evaluated arguments (from eval_AST).
#
# Functions NOT YET SUPPORTED (need deeper ModelingToolkit integration):
#   - delay(expr, delayTime[, delayMax])       — variable delay
#   - spatialDistribution(...)                  — transport PDE approximation
#   - edge(b), change(v), reinit(x, e)          — discrete event semantics
#   - initial(), terminal()                     — event phase booleans
#   - String(...)                               — string conversion (not relevant for ODE)
#   - Integer(enum), EnumType(i)               — enumeration conversion
#
# Array functions with LIMITED support (BaseModelica array evaluation is incomplete):
#   - identity(n), diagonal(v)                 — need LinearAlgebra
#   - scalar(A), vector(A), matrix(A)          — dimensionality conversion
#   - symmetric(A), skew(x)                    — matrix construction
#   - outerProduct(x, y), cross(x, y)          — need LinearAlgebra
#   - promote(A, n)                            — dimension promotion

function periodic_clock(args)
    if length(args) == 2
        all(a -> a isa Integer && !(a isa Bool) && a > 0, args) ||
            throw(ArgumentError("Clock counter and resolution must be positive integers"))
        return ModelingToolkit.Clock(args[1] // args[2])
    end
    if length(args) == 1
        dt = only(args)
        if dt isa Real && !(dt isa Union{Bool, Num}) && isfinite(dt) && dt > 0
            return ModelingToolkit.Clock(dt)
        end
    end
    throw(ArgumentError("Expected a constant positive periodic Clock interval"))
end

function_map = Dict(
    # ── Derivative operator (Spec 3.7.4) ──────────────────────────────────────
    :der => x -> D(x...),

    # ── Elementary mathematical functions (Spec 3.7.3) ────────────────────────
    # Trigonometric
    :sin => x -> Base.sin(x...),
    :cos => x -> Base.cos(x...),
    :tan => x -> Base.tan(x...),
    :asin => x -> Base.asin(x...),
    :acos => x -> Base.acos(x...),
    :atan => x -> Base.atan(x...),
    :atan2 => x -> Base.atan(x[1], x[2]),

    # Hyperbolic
    :sinh => x -> Base.sinh(x...),
    :cosh => x -> Base.cosh(x...),
    :tanh => x -> Base.tanh(x...),

    # Exponential and logarithmic
    :exp => x -> Base.exp(x...),
    :log => x -> Base.log(x...),
    :log10 => x -> Base.log10(x...),

    # ── Numeric functions and operators (Spec 3.7.1) ──────────────────────────
    :abs => x -> Base.abs(x...),
    :sign => x -> Base.sign(x...),
    :sqrt => x -> Base.sqrt(x...),
    :min => x -> Base.min(x...),
    :max => x -> Base.max(x...),

    # ── Event-triggering mathematical functions (Spec 3.7.2) ──────────────────
    # div: algebraic quotient with truncation toward zero
    :div => x -> Base.div(x[1], x[2]),
    :mod => x -> Base.mod(x[1], x[2]),
    :rem => x -> Base.rem(x[1], x[2]),
    :ceil => x -> Base.ceil(x...),
    :floor => x -> Base.floor(x...),
    :integer => x -> Base.floor(x...),

    # ── Delay operator (Spec 3.7.2.1) ──────────────────────────────────────
    :delay => x -> ModelingToolkit.EvalAt(t - x[2])(x[1]),

    # ── Special operators (Spec 3.7.4) ────────────────────────────────────────
    # semiLinear: smooth(0, if x >= 0 then k_pos*x else k_neg*x)
    :semiLinear => x -> ifelse(x[1] >= 0, x[2] * x[1], x[3] * x[1]),

    # homotopy: during simulation just use the actual expression
    :homotopy => x -> x[1],

    # ── Event-related functions (Spec 3.7.5) ──────────────────────────────────
    # pre: value of discrete variable at the previous event instant
    :pre => x -> ModelingToolkit.Pre(x...),

    # noEvent: suppress event generation — in symbolic context, pass through
    :noEvent => x -> x[1],

    # smooth: declares expr is p times continuously differentiable — pass through
    :smooth => x -> x[2],

    # ── Array constructor functions (Spec 10.3.3) ─────────────────────────────
    :zeros => x -> Base.zeros(x...),
    :ones => x -> Base.ones(x...),
    :fill => x -> Base.fill(x[1], x[2:end]...),
    :linspace => x -> collect(range(x[1]; stop = x[2], length = Int(x[3]))),

    # ── Array dimension and size (Spec 10.3.1) ───────────────────────────────
    :ndims => x -> Base.ndims(x...),
    :size => x -> Base.size(x...),

    # ── Array reduction functions (Spec 10.3.4) ──────────────────────────────
    :sum => x -> Base.sum(x...),
    :product => x -> Base.prod(x...),

    # ── Matrix and vector algebra (Spec 10.3.5) ──────────────────────────────
    :transpose => x -> Base.transpose(x...),

    # ── Array concatenation (Spec 10.4) ──────────────────────────────────────
    :cat => x -> Base.cat(x[2:end]...; dims = Int(x[1])),
    :array => x -> [x...],

    # ── Assertion and termination (Spec 8.3.7-8.3.8) ─────────────────────────
    :assert => x -> nothing,
    :terminate => x -> nothing,

    # -- Clocked Variables --
    :sample => x -> throw(ArgumentError("Clocked sample requires a periodic subpartition")),
    :hold => x -> begin
        signal = only(x)
        ModelingToolkitBase.isparameter(signal) || throw(ArgumentError("hold requires a clocked variable"))
        signal
    end,
    :Clock => periodic_clock,
)

# holds variables, populated by evaluating component_clause
variable_map = Dict()

# holds parameter values, default values
parameter_val_map = Dict()

initial_value_map = Dict()

# names of variables that only appear in when-equation bodies (declared as discrete parameters)
discrete_variable_names = Set{Symbol}()

# names of parameters declared with fixed = false (to be solved during initialization)
free_parameter_names = Set{Symbol}()

# maps enum type name → (value_name → integer), e.g. "Modelica.Blocks.Types.Init" => Dict(:NoInit => 1, ...)
enum_map = Dict{String, Dict{Symbol, Int}}()

# threshold times extracted from if-equations with `time < constant` conditions
tstops_collection = Set{Float64}()
