Base.nameof(system::HetaODESystem) = system.name

function Base.getproperty(system::HetaODESystem, symbol::Symbol)
  symbol in fieldnames(typeof(system)) && return getfield(system, symbol)
  dynms = getfield(system, :dynms)
  if symbol === :t || haskey(dynms.states, symbol) ||
      haskey(dynms.parameters.tunable, symbol) ||
      haskey(dynms.parameters.derived, symbol) ||
      haskey(dynms.parameters.discrete, symbol) ||
      haskey(dynms.assignment_rules, symbol)
    # SciMLBase uses `getproperty(fn.sys, sym)` to translate Symbol queries
    # before dispatching to the generic observed interface. A QuoteNode keeps
    # the identity while avoiding recursive Symbol dispatch.
    return QuoteNode(symbol)
  end
  return getfield(system, symbol)
end

"""Return the state derivative expressions of `system`, keyed by state name."""
function equations(system::HetaODESystem)
  return OrderedDict{Symbol,Any}(
    id => state.equation for (id, state) in system.dynms.states
  )
end

"""Return the state initial-condition expressions of `system`."""
function initial_conditions(system::HetaODESystem)
  return OrderedDict{Symbol,Any}(
    id => state.initial for (id, state) in system.dynms.states
  )
end

"""Return the tunable defaults and derived/discrete initialization expressions."""
parameters(system::HetaODESystem) = (
  tunable=copy(system.dynms.parameters.tunable),
  derived=copy(system.dynms.parameters.derived),
  discrete=copy(system.dynms.parameters.discrete),
)

"""Return the assignment-rule expressions available as observed variables."""
observed(system::HetaODESystem) = copy(system.dynms.assignment_rules)

"""Return time, crossing (`continuous`), and conditional (`discrete`) events.
Non-time events carry a `stop_simulation` flag."""
events(system::HetaODESystem) = (
  time=copy(system.dynms.time_events),
  continuous=copy(system.dynms.continuous_events),
  discrete=copy(system.dynms.discrete_events),
)

"""Return the scenarios for this model, keyed by scenario ID."""
scenarios(system::HetaODESystem) = copy(system.scenarios)

SII.is_variable(system::HetaODESystem, symbol) = haskey(system.state_index, symbol)
SII.variable_index(system::HetaODESystem, symbol) = get(system.state_index, symbol, nothing)
SII.variable_symbols(system::HetaODESystem) = collect(keys(system.dynms.states))

SII.is_parameter(system::HetaODESystem, symbol) = haskey(system.parameter_index, symbol)
SII.parameter_index(system::HetaODESystem, symbol) = get(system.parameter_index, symbol, nothing)
SII.parameter_symbols(system::HetaODESystem) = vcat(
  collect(keys(system.dynms.parameters.tunable)),
  collect(keys(system.dynms.parameters.derived)),
  collect(keys(system.dynms.parameters.discrete)),
)

SII.is_timeseries_parameter(system::HetaODESystem, symbol) =
  haskey(system.discrete_index, symbol)
function SII.timeseries_parameter_index(system::HetaODESystem, symbol)
  index = get(system.discrete_index, symbol, nothing)
  return isnothing(index) ? nothing : SII.ParameterTimeseriesIndex(1, index)
end

function _heta_depends_on_discrete(system::HetaODESystem, symbol::Symbol, visited)
  haskey(system.discrete_index, symbol) && return true
  symbol in visited && return false
  rhs = get(system.dynms.assignment_rules, symbol, nothing)
  rhs === nothing && return false
  push!(visited, symbol)
  dependencies = _heta_expr_walk!(Set{Symbol}(), rhs)
  return any(dependency ->
    _heta_depends_on_discrete(system, dependency, visited), dependencies)
end

function SII.get_all_timeseries_indexes(system::HetaODESystem, symbol)
  symbol isa QuoteNode && return SII.get_all_timeseries_indexes(system, symbol.value)
  if symbol isa Union{Tuple,AbstractArray}
    return mapreduce(
      item -> SII.get_all_timeseries_indexes(system, item),
      union,
      symbol;
      init=Set{Any}(),
    )
  elseif symbol isa Symbol
    if haskey(system.state_index, symbol) || symbol === :t
      return Set{Any}((SII.ContinuousTimeseries(),))
    elseif haskey(system.discrete_index, symbol)
      return Set{Any}((1,))
    elseif haskey(system.dynms.assignment_rules, symbol)
      indexes = Set{Any}((SII.ContinuousTimeseries(),))
      _heta_depends_on_discrete(system, symbol, Set{Symbol}()) && push!(indexes, 1)
      return indexes
    end
  end
  return Set{Any}()
end

function SciMLBase.create_parameter_timeseries_collection(
  ::HetaODESystem, p::HetaParameters, tspan,
)
  isempty(p.discrete) && return nothing
  values = [copy(p.discrete)]
  times = [first(tspan)]
  buffer = SciMLBase.DiffEqArray(values, times)
  return SII.ParameterTimeseriesCollection((buffer,), copy(p))
end

function SciMLBase.get_saveable_values(
  ::HetaODESystem, p::HetaParameters, timeseries_idx,
)
  timeseries_idx == 1 || return nothing
  return copy(p.discrete)
end

function SII.with_updated_parameter_timeseries_values(
  ::HetaODESystem, p::HetaParameters, updates::Pair...,
)
  for (timeseries_idx, values) in updates
    timeseries_idx == 1 || throw(ArgumentError(
      "Unknown Heta parameter timeseries index: $timeseries_idx",
    ))
    copyto!(p.discrete, values)
  end
  return p
end

SII.is_independent_variable(::HetaODESystem, symbol) = symbol === :t
SII.independent_variable_symbols(::HetaODESystem) = [:t]
SII.is_time_dependent(::HetaODESystem) = true
SII.constant_structure(::HetaODESystem) = true

function SII.default_values(system::HetaODESystem)
  defaults = Dict{Symbol,Any}()
  merge!(defaults, system.dynms.parameters.tunable)
  merge!(defaults, system.dynms.parameters.derived)
  merge!(defaults, system.dynms.parameters.discrete)
  for (id, state) in system.dynms.states
    defaults[id] = state.initial
  end
  return defaults
end

SII.all_variable_symbols(system::HetaODESystem) = vcat(
  SII.variable_symbols(system),
  collect(keys(system.dynms.assignment_rules)),
)
SII.all_symbols(system::HetaODESystem) = vcat(
  SII.all_variable_symbols(system),
  SII.parameter_symbols(system),
  [:t],
)

function SII.is_observed(system::HetaODESystem, symbol)
  symbol isa QuoteNode && return SII.is_observed(system, symbol.value)
  symbol isa Symbol && return haskey(system.dynms.assignment_rules, symbol)
  symbol isa Union{Tuple,AbstractArray} || return false
  return all(item ->
    SII.is_variable(system, item) ||
    SII.is_observed(system, item), symbol)
end
SII.supports_tuple_observed(::HetaODESystem) = true

function _heta_observed_result(system::HetaODESystem, symbol, roots)
  symbol isa QuoteNode && (symbol = symbol.value)
  if symbol isa Symbol
    if haskey(system.dynms.assignment_rules, symbol)
      push!(roots, symbol)
      return symbol
    elseif haskey(system.state_index, symbol)
      return symbol
    end
    throw(ArgumentError("Unknown symbol in HetaODESystem $(system.name): $symbol"))
  elseif symbol isa Tuple
    return Expr(:tuple, (_heta_observed_result(system, item, roots) for item in symbol)...)
  elseif symbol isa AbstractArray
    return Expr(:vect, (_heta_observed_result(system, item, roots) for item in symbol)...)
  end
  throw(ArgumentError("Unsupported observed request: $symbol"))
end

function _heta_observed_function(system::HetaODESystem, symbol)
  roots = Any[]
  result = _heta_observed_result(system, symbol, roots)
  statements = []
  _add_heta_parameter_bindings!(statements, system.dynms)
  _add_heta_state_bindings!(statements, system.dynms)
  _add_heta_assignment_bindings!(
    statements,
    system.dynms,
    roots,
  )
  push!(statements, :(return $result))
  return _dynms_function(
    Symbol(system.name, "_observed_func_"),
    [:__u__, :__p__, :t],
    statements,
  )
end

function _heta_runtime_function(func::DynMSJuliaFunction)
  lambda = Expr(:->, Expr(:tuple, func.args...), func.body)
  return RuntimeGeneratedFunctions.RuntimeGeneratedFunction(
    @__MODULE__, @__MODULE__, lambda,
  )
end

SII.observed(system::HetaODESystem, symbol) =
  _heta_runtime_function(_heta_observed_function(system, symbol))

function _heta_observed_interface(system::HetaODESystem)
  cache = Dict{Any,Any}()
  function lookup(symbol)
    key = symbol isa AbstractArray ? (:array, Tuple(symbol)) : symbol
    # Return the cached function if the key is present.
    # Otherwise, call SII.observed to build the function, store it, and return it
    return get!(cache, key) do
      SII.observed(system, symbol)
    end
  end
  observed(symbol, u, p, t) = lookup(symbol)(u, p, t)
  return observed
end

function _heta_parameters(system::HetaODESystem, tunable::AbstractVector)
  expected = length(system.dynms.parameters.tunable)
  length(tunable) == expected || throw(DimensionMismatch(
    "Expected $expected tunable parameters for HetaODESystem $(system.name), " *
    "got $(length(tunable)).",
  ))
  initialize_parameters! = _heta_runtime_function(
    system.generated_code.initialize_parameters_func,
  )
  return HetaParameters(
    tunable,
    length(system.dynms.parameters.derived),
    length(system.dynms.parameters.discrete),
    initialize_parameters!,
  )
end

function _heta_default_parameters(system::HetaODESystem)
  tunable = collect(values(system.dynms.parameters.tunable))
  return _heta_parameters(system, tunable)
end

function _heta_problem_parameters(system::HetaODESystem, p)
  (isnothing(p) || p isa SciMLBase.NullParameters) &&
    return _heta_default_parameters(system)
  if p isa AbstractDict || p isa AbstractVector{<:Pair} ||
     (p isa AbstractVector && any(x -> x isa Pair, p))
    return _heta_named_parameters(system, p)
  end
  p isa AbstractVector || throw(ArgumentError(
    "p must be a full tunable vector, an AbstractDict, or a vector of Symbol => value pairs for " *
    "HetaODESystem $(system.name), got $(typeof(p)).",
  ))
  return _heta_parameters(system, p)
end

function _heta_named_parameters(system::HetaODESystem, overrides;
  defaults=system.dynms.parameters.tunable)
  updates = Dict{Symbol,Any}()
  for entry in overrides
    entry isa Pair || throw(ArgumentError("Named parameter overrides must be pairs."))
    name, value = entry
    name isa Symbol || throw(ArgumentError("Parameter override keys must be Symbols, got $(repr(name))."))
    haskey(defaults, name) || throw(ArgumentError(
      "$(repr(name)) is not a tunable parameter of HetaODESystem $(system.name).",
    ))
    haskey(updates, name) && throw(ArgumentError("Duplicate parameter override for $(repr(name))."))
    value isa Number || throw(ArgumentError("Parameter override for $(repr(name)) must be numeric."))
    updates[name] = value
  end
  isempty(updates) && return _heta_parameters(system, collect(values(defaults)))
  parameter_values = [get(updates, name, default) for (name, default) in defaults]
  return _heta_parameters(system, collect(promote(parameter_values...)))
end

function _heta_time_event_schedule(schedule_func, integrator)
  schedule = schedule_func(integrator.p)
  time_type = typeof(integrator.t)
  return (
    start=convert(time_type, schedule.start),
    period=isnothing(schedule.period) ? nothing :
      convert(time_type, schedule.period),
    stop=isnothing(schedule.stop) ? nothing : convert(time_type, schedule.stop),
  )
end

function _heta_time_event_occurs_at(schedule, time)
  time < schedule.start && return false
  schedule.stop !== nothing && time > schedule.stop && return false
  schedule.period === nothing && return time == schedule.start

  period = schedule.period
  period > zero(period) || throw(ArgumentError(
    "Time-event period must be positive, got $period.",
  ))
  range_stop = isnothing(schedule.stop) ? time : schedule.stop
  return time in (schedule.start:period:range_stop)
end

function _heta_next_time(schedule_func, integrator)
  integrator.tdir > 0 || throw(ArgumentError(
    "Native Heta time events currently support only forward integration.",
  ))
  schedule = _heta_time_event_schedule(schedule_func, integrator)
  time = integrator.t
  final_time = convert(typeof(time), last(integrator.sol.prob.tspan))

  if schedule.period === nothing
    next_time = schedule.start
    return time < next_time <= final_time ? next_time : nothing
  end

  period = schedule.period
  period > zero(period) || throw(ArgumentError(
    "Time-event period must be positive, got $period.",
  ))
  if time < schedule.start
    next_time = schedule.start
  else
    # Count periods (occurrences) till the next event
    occurrence = floor(Int, (time - schedule.start) / period) + 1
    next_time = schedule.start + occurrence * period
    # Ensure the next time is not equal to the current time (floating point rounding)
    if next_time <= time
      next_time = schedule.start + (occurrence + 1) * period
    end
  end

  schedule.stop !== nothing && next_time > schedule.stop && return nothing
  return next_time <= final_time ? convert(typeof(time), next_time) : nothing
end

# Solvers can opt into post-event step-size selection via an extension.
# Sundials handles discontinuities through its own callback reinitialization
# and does not implement SciMLBase.auto_dt_reset!.
_heta_reset_event_dt!(integrator) = nothing

function _heta_event_affect(affect!, saves_discrete)
  return function (integrator)
    affect!(integrator)
    saves_discrete && SciMLBase.save_discretes!(integrator, 1)
    _heta_reset_event_dt!(integrator)
    return nothing
  end
end

function _heta_events_active(system::HetaODESystem, overrides)
  active = Dict(id => is_active(event) for (id, event) in merge_events(system.dynms))
  isnothing(overrides) && return active
  overrides isa Union{AbstractDict,AbstractVector} || throw(ArgumentError(
    "events_active must be an AbstractDict or a vector of Symbol => Bool pairs.",
  ))
  all(entry -> entry isa Pair, overrides) || throw(ArgumentError(
    "Event activation overrides must be pairs.",
  ))
  allunique(first(entry) for entry in overrides) || throw(ArgumentError(
    "Event activation overrides must have unique event IDs.",
  ))
  for entry in overrides
    id, value = entry
    id isa Symbol || throw(ArgumentError("Event override keys must be Symbols, got $(repr(id))."))
    haskey(active, id) || throw(ArgumentError(
      "$(repr(id)) is not an event of HetaODESystem $(system.name).",
    ))
    value isa Bool || throw(ArgumentError("Event override for $(repr(id)) must be Bool."))
    active[id] = value
  end
  return active
end

function _heta_events_save(system::HetaODESystem, overrides)
  positions = Dict(id => (false, false) for id in keys(merge_events(system.dynms)))
  isnothing(overrides) && return positions
  overrides isa Union{AbstractDict,AbstractVector} || throw(ArgumentError(
    "events_save must be an AbstractDict or a vector of Symbol => (Bool, Bool) pairs.",
  ))
  all(entry -> entry isa Pair, overrides) || throw(ArgumentError(
    "Event saving overrides must be pairs.",
  ))
  allunique(first(entry) for entry in overrides) || throw(ArgumentError(
    "Event saving overrides must have unique event IDs.",
  ))
  for (id, value) in overrides
    id isa Symbol || throw(ArgumentError("Event override keys must be Symbols, got $(repr(id))."))
    haskey(positions, id) || throw(ArgumentError(
      "$(repr(id)) is not an event of HetaODESystem $(system.name).",
    ))
    value isa Tuple{Bool,Bool} || throw(ArgumentError(
      "Event saving override for $(repr(id)) must be a (Bool, Bool) tuple.",
    ))
    positions[id] = value
  end
  return positions
end

# Keep model-specific generated functions out of the callback's concrete type,
# while evaluating the entire condition vector in one generated call.
struct HetaVectorCondition <: Function
  f::Function
end
(condition::HetaVectorCondition)(out, u, t, integrator) = condition.f(out, u, t, integrator)

# Only negative-to-positive crossings activate DynMS events. Current solvers
# provide a signed mask (+1 rising, -1 falling); older solvers pass one index.
_heta_upcrossing(triggered::AbstractVector, i, conditions, conditional, integrator) =
  triggered[i] > 0
function _heta_upcrossing(triggered::Integer, i, conditions, conditional, integrator)
  triggered == i || return false
  previous = conditions[i](integrator.uprev, integrator.tprev, integrator)
  return conditional[i] ? !previous : previous < zero(previous)
end

function _heta_vector_affect!(integrator, affects, conditions, conditional, stops, triggered)
  modified = false
  for i in eachindex(affects)
    _heta_upcrossing(triggered, i, conditions, conditional, integrator) || continue
    affects[i](integrator)
    modified = true
    stops[i] && break
  end
  SciMLBase.derivative_discontinuity!(integrator, modified)
  return nothing
end

function _heta_vector_callbacks!(callbacks, system, active, positions)
  code = system.generated_code
  event_codes = merge(code.continuous_events, code.discrete_events)
  events = merge(system.dynms.continuous_events, system.dynms.discrete_events)
  # Keep simultaneous events together regardless of saving preferences.
  # SciML owns saving for the whole callback; any active member can enable it.
  groups = OrderedDict{Bool,Vector{Symbol}}()
  for id in keys(event_codes)
    active[id] || continue
    push!(get!(groups, events[id].rootfind, Symbol[]), id)
  end
  for (rootfind, ids) in groups
    save_positions = (
      any(id -> positions[id][1], ids),
      any(id -> positions[id][2], ids),
    )
    condition! = HetaVectorCondition(_heta_runtime_function(
      _heta_vector_condition_function(system.dynms, [events[id] for id in ids]),
    ))
    affects = Function[events[id].stop_simulation ? SciMLBase.terminate! :
      _heta_event_affect(
        _heta_runtime_function(event_codes[id].affect_func),
        !isempty(events[id].discrete_affects),
      ) for id in ids]
    initial_conditions = Function[
      _heta_runtime_function(event_codes[id].condition_func) for id in ids
    ]
    initial_affects = Bool[event_codes[id].initial_affect for id in ids]
    conditional = Bool[_heta_has_boolean_condition(events[id]) for id in ids]
    stops = Bool[events[id].stop_simulation for id in ids]
    initialize = function (callback, u, t, integrator)
      modified = false
      for i in eachindex(ids)
        initial_affects[i] || continue
        value = initial_conditions[i](u, t, integrator)
        if conditional[i] ? value : value >= zero(value)
          affects[i](integrator)
          modified = true
          if stops[i]
            # terminate! clears tstops; initialization still needs one to
            # select the initial step before returning the terminated solve.
            SciMLBase.add_tstop!(integrator, t)
            break
          end
        end
      end
      SciMLBase.derivative_discontinuity!(integrator, modified)
      return nothing
    end
    affect! = (integrator, triggered) -> _heta_vector_affect!(
      integrator, affects, initial_conditions, conditional, stops, triggered,
    )
    push!(callbacks, SciMLBase.VectorContinuousCallback(
      condition!, affect!, length(ids);
      initialize, save_positions,
      rootfind=rootfind ? SciMLBase.LeftRootFind : SciMLBase.NoRootFind,
      interp_points=rootfind ? 10 : 0,
    ))
  end
  return callbacks
end

function _heta_callbacks(system::HetaODESystem, tspan, events_active=nothing, events_save=nothing)
  active = _heta_events_active(system, events_active)
  positions = _heta_events_save(system, events_save)
  code = system.generated_code
  callbacks = Any[]

  for (id, event) in code.time_events
    active[id] || continue
    schedule_func = _heta_runtime_function(event.schedule_func)
    affect! = _heta_event_affect(
      _heta_runtime_function(event.affect_func),
      !isempty(system.dynms.time_events[id].discrete_affects),
    )
    time_choice = integrator -> _heta_next_time(schedule_func, integrator)
    time_type = promote_type(typeof(first(tspan)), typeof(last(tspan)))
    initialize = function (callback, u, t, integrator)
      schedule = _heta_time_event_schedule(schedule_func, integrator)
      occurs_at_start = _heta_time_event_occurs_at(schedule, t)
      occurs_at_start && affect!(integrator)
      SciMLBase.derivative_discontinuity!(integrator, occurs_at_start)
      return nothing
    end
    push!(callbacks, DiffEqCallbacks.IterativeCallback(
      time_choice,
      affect!,
      time_type;
      initial_affect=false,
      initialize,
      save_positions=positions[id],
    ))
  end

  _heta_vector_callbacks!(callbacks, system, active, positions)

  callback = isempty(callbacks) ? nothing : SciMLBase.CallbackSet(callbacks...)
  return callback
end

# Keep generated initialization code out of problem displays while preserving
# SciML's function-valued initial-state interface.
struct HetaInitialState <: Function
  model::Symbol
  f::Function
end

(initial::HetaInitialState)(p, t) = initial.f(p, t)

Base.show(io::IO, initial::HetaInitialState) =
  print(io, "HetaInitialState(", repr(initial.model), ")")
Base.show(io::IO, ::MIME"text/plain", initial::HetaInitialState) = show(io, initial)
# SciML's problem summary prints the initial-state type separately from its value.
Base.show(io::IO, ::Type{HetaInitialState}) =
  print(io, "HetaInitialState")

function SciMLBase.ODEFunction(system::HetaODESystem; kwargs...)
  return SciMLBase.ODEFunction{true}(
    _heta_runtime_function(system.generated_code.ode_func);
    mass_matrix=system.generated_code.mass_matrix,
    observed=_heta_observed_interface(system),
    sys=system,
    kwargs...,
  )
end

"""
    SciMLBase.ODEProblem(system::HetaODESystem, tspan;
                        p=SciMLBase.NullParameters(), events_active=nothing,
                        events_save=nothing, kwargs...)

Construct an ODE problem using the model's initial conditions and parameter defaults.

Use `p` to override tunable parameters:

- An `AbstractDict` or vector of `Symbol => value` pairs updates selected tunable parameters,
  for example `p=Dict(:Vmax => 0.2)` or `p=[:Vmax => 0.2, :Km => 3.0]`.
  Unspecified tunables retain their model defaults. Keys must name tunable
  parameters and values must be numeric; unknown names, derived/discrete
  parameter names, and duplicate names in a pair vector are rejected.
- A numeric vector replaces all tunables in the order returned by
  `keys(parameters(system).tunable)` and must contain exactly that many values.
- Omit `p`, pass `nothing` or `SciMLBase.NullParameters()`, or use an empty
  dictionary or typed empty pair vector (`Pair{Symbol,Float64}[]`) to use defaults.

Parameter overrides are applied before computing derived parameters, discrete
initial values, and initial states.

`events_active` accepts a dictionary or vector of `Symbol => Bool` pairs to
override activation of named model events for this problem. Unspecified events
retain their DynMS `active` defaults. The system and its defaults are not mutated.

`events_save` accepts a dictionary or vector of `Symbol => (Bool, Bool)` pairs
to control saving immediately before and after each event, respectively.
Unspecified events use `(false, false)`, including when `events_save` is omitted,
`nothing`, or an empty collection. These flags control additional event saves;
events still execute and ordinary solver saving remains controlled by `saveat`,
`save_everystep`, and the other solver options.

Continuous and condition-based events with the same rootfinding mode share a
vector callback. Its saving flags are the componentwise OR of the flags of all
active events in that group. Consequently, a save requested by any member applies
whenever the group fires, even if that member does not trigger. Simultaneous
effects are saved as one batch, before and/or after all effects. Time events
retain independent saving flags.

The `u0` and `callback` keywords cannot be supplied; initial conditions and
callbacks are constructed from the model.
"""
function SciMLBase.ODEProblem(
  system::HetaODESystem,
  tspan::Tuple;
  p=SciMLBase.NullParameters(),
  events_active=nothing,
  events_save=nothing,
  kwargs...,
)
  haskey(kwargs, :callback) && throw(ArgumentError(
    "External callbacks are not supported for HetaODESystem. " *
    "Define callbacks in the Heta model.",
  ))
  haskey(kwargs, :u0) && throw(ArgumentError(
    "u0 is defined by HetaODESystem and cannot be supplied to ODEProblem.",
  ))

  # Use the same continuous time type for the problem and its event callbacks.
  tspan = promote(float(first(tspan)), float(last(tspan)))
  parameters = _heta_problem_parameters(system, p)
  initial_state = HetaInitialState(
    system.name, _heta_runtime_function(system.generated_code.u0_func),
  )
  ode_function = SciMLBase.ODEFunction(system)
  heta_callback = _heta_callbacks(system, tspan, events_active, events_save)

  if isnothing(heta_callback)
    return SciMLBase.ODEProblem(ode_function, initial_state, tspan, parameters; kwargs...)
  end
  return SciMLBase.ODEProblem(
    ode_function,
    initial_state,
    tspan,
    parameters;
    callback=heta_callback,
    kwargs...,
  )
end

_heta_is_named_map(value) = value isa AbstractDict || value isa AbstractVector{<:Pair} ||
  (value isa AbstractVector && any(x -> x isa Pair, value))

# Resolve only named tunables here, before SciML expands maps to include derived
# and discrete parameters. All other problem reconstruction stays with SciML.
function SciMLBase.updated_u0_p(
  prob::SciMLBase.ODEProblem{U,T,IIP,<:HetaParameters}, u0, p, t0=nothing;
  interpret_symbolicmap=true, use_defaults=false,
) where {U,T,IIP}
  _heta_is_named_map(u0) && throw(ArgumentError(
    "Heta initial states are defined by the model; symbolic u0 overrides are not supported. " *
    "Change the model's tunable parameters instead.",
  ))
  if interpret_symbolicmap && _heta_is_named_map(p)
    system = prob.f.sys
    defaults = use_defaults ? system.dynms.parameters.tunable :
      OrderedDict(zip(keys(system.dynms.parameters.tunable), prob.p.tunable))
    p = _heta_named_parameters(system, p; defaults)
  end
  # Numeric u0 replacement is required by SciML when it evaluates our initializer
  # during solve. Do not prohibit that internal path or replace SciML's remake.
  return invoke(SciMLBase.updated_u0_p, Tuple{Any,Any,Any,Any}, prob, u0, p, t0;
    interpret_symbolicmap, use_defaults)
end
