# The draw of a Turing model's finite discrete parameters from their exact conditionals.

# This `Gibbs` component draws each group of parameters that depend on each other from its
# exact conditional distribution, by evaluating the model at every combination of their
# values. Two that must agree can only change together, so updating them one at a time
# leaves every chain on its starting values, which R-hat cannot see.
#
# Any grouping leaves the posterior unchanged, but one that misses a dependence can keep a
# chain where it is. So few enough combinations are drawn together whatever they depend on,
# the search for dependence goes on through the warmup, and each draw also proposes new values
# for all the parameters from their prior, as `MH` does. The groups stay as they are after the
# warmup, because groups chosen by where the chain is would pull the draws away from the
# posterior.
struct ExactDraw <: Turing.AbstractMCMC.AbstractSampler
    names::Vector{VarName}
    limit::Int
    warmup::Int
end

# The most combinations of values one draw may visit, each an evaluation of the model.
const EXACT_DRAW_LIMIT = 5_000

# Up to this many, all the parameters are one group.
const ONE_GROUP_LIMIT = 64

const LINK_PROBES = 5
const MAX_PAIRS = 1_000
const MAX_RESCUES = 5_000

# The values a distribution can take, or `nothing` when they can't be listed.
finite_values(_) = nothing
finite_values(d::Union{Distributions.Bernoulli,Distributions.BernoulliLogit}) = (false, true)
finite_values(d::Distributions.DiscreteNonParametric) = support(d)
finite_values(d::Distributions.Dirac) = (d.value,)
const IntegerRange = Union{
    Distributions.DiscreteUniform,Distributions.Binomial,Distributions.BetaBinomial,
    Distributions.Hypergeometric,Turing.BinomialLogit,
}
finite_values(d::IntegerRange) = Int(minimum(d)):Int(maximum(d))
const IntegerCount = Union{
    IntegerRange,Distributions.Poisson,Distributions.Geometric,Distributions.NegativeBinomial,
}
function finite_values(d::Distributions.Truncated{<:IntegerCount})
    lower, upper = minimum(d), maximum(d)
    return isfinite(lower) && isfinite(upper) ? (ceil(Int, lower):floor(Int, upper)) : nothing
end

# The independent parts of a distribution, such as the elements of `filldist`.
independent_parts(d::Distributions.UnivariateDistribution) = (d,)
independent_parts(d::Distributions.Product) = d.v
function independent_parts(d::Distributions.ProductDistribution{N,0}) where {N}
    return d.dists isa AbstractArray ? d.dists : nothing
end
# Distributions.jl builds these from products of normals.
independent_parts(d::Union{Distributions.IsoNormal,Distributions.DiagNormal}) = Normal.(mean(d), std(d))
independent_parts(_) = nothing

function has_finite_values(dist)
    parts = independent_parts(dist)
    parts === nothing && return false
    return all(parts) do part
        values = finite_values(part)
        values !== nothing && length(values) <= EXACT_DRAW_LIMIT
    end
end

# The values left to try for one parameter in a draw.
mutable struct Choice
    values::Vector{Any}
    index::Int
end

# One evaluation of the model: the value of each discrete parameter, the values each one
# could take, and every term of the log density, by the variable it belongs to, or `nothing`
# for one with no variable, such as `@addlogprob!`. Parameters in `group` take the values in
# `path`, which grows as the model reaches them, because the values of one can depend on
# another.
mutable struct Evaluation <: Turing.DynamicPPL.AbstractInitStrategy
    sites::Dict{VarName,UnitRange{Int}}
    values::Vector{Any}
    options::Vector{Any}
    reached::Vector{Int}
    group::Vector{Int}
    path::Vector{Choice}
    depth::Int
    names::Vector{Any}
    terms::Vector{Float64}
    logp::Float64
    impossible::Int
end

function Evaluation(sites, values, group = Int[], path = Choice[])
    return Evaluation(
        sites, copy(values), Vector{Any}(nothing, length(values)), Int[], group, path, 0,
        Any[], Float64[], 0.0, 0,
    )
end

function Turing.DynamicPPL.init(_rng::Random.AbstractRNG, vn::VarName, dist::Distribution, run::Evaluation)
    sites = get(run.sites, vn, nothing)
    parts = independent_parts(dist)
    (sites === nothing || parts === nothing || length(parts) != length(sites)) &&
        throw(ChangingParameter(vn))
    T = eltype(dist)
    for (site, part) in zip(sites, parts)
        options = finite_values(part)
        options === nothing && throw(ChangingParameter(vn))
        run.options[site] = options
        push!(run.reached, site)
        site in run.group || continue
        run.depth += 1
        run.depth > length(run.path) && push!(run.path, Choice(collect(Any, options), 1))
        choice = run.path[run.depth]
        run.values[site] = choice.values[choice.index]
    end
    value = if dist isa Distributions.UnivariateDistribution
        convert(T, run.values[only(sites)])::T
    else
        reshape(T[run.values[site] for site in sites], size(dist))
    end
    return Turing.DynamicPPL.TransformedValue(value, Turing.DynamicPPL.NoTransform())
end

function add_term!(run::Evaluation, name, value)
    at = name === nothing ? "a term of the model" : first(name)
    isnan(value) && error("the log density is NaN at $at")
    value == Inf && error("the log density is infinite at $at")
    push!(run.names, name)
    push!(run.terms, value)
    value == -Inf ? (run.impossible += 1) : (run.logp += value)
    return
end

function add_terms!(run::Evaluation, dist, value, vn)
    parts = independent_parts(dist)
    named(i) = vn isa VarName ? (vn, i) : nothing
    if parts === nothing || length(parts) != length(value)
        add_term!(run, named(0), Distributions.loglikelihood(dist, value))
    else
        add_parts!(run, parts, value, named)
    end
    return
end
function add_parts!(run, parts, value, named)
    for (i, (part, x)) in enumerate(zip(parts, value))
        add_term!(run, named(i), logpdf(part, x))
    end
end

# These stand in for the log prior and log likelihood accumulators, so that each
# `@addlogprob!` is a term too.
struct TermAccumulator{name} <: Turing.DynamicPPL.AbstractAccumulator
    run::Evaluation
end
Turing.DynamicPPL.accumulator_name(::TermAccumulator{name}) where {name} = name
Base.copy(acc::TermAccumulator) = acc
Turing.DynamicPPL.reset(acc::TermAccumulator) = acc
function Turing.DynamicPPL.accumulate_assume!!(acc::TermAccumulator{name}, value, _tval, _logjac, vn, dist, _template) where {name}
    name === :LogPrior && add_terms!(acc.run, dist, value, vn)
    return acc
end
function Turing.DynamicPPL.accumulate_observe!!(acc::TermAccumulator{name}, dist, value, vn, _template) where {name}
    name === :LogLikelihood && add_terms!(acc.run, dist, value, vn)
    return acc
end
function Turing.DynamicPPL.acclogp(acc::TermAccumulator, value)
    add_term!(acc.run, nothing, value)
    return acc
end

# Before 0.49, Turing fails to store a parameter of another block that the model adds.
added_parameter(_) = nothing
function added_parameter(err::MethodError)
    err.f === convert && length(err.args) == 2 || return nothing
    type, values = err.args
    type isa Type && type <: Turing.DynamicPPL.VarNamedTuple || return nothing
    values isa Turing.DynamicPPL.VarNamedTuple || return nothing
    known = Base.unwrap_unionall(type).parameters[1]
    known isa Tuple || return nothing
    added = filter(vn -> !(Turing.DynamicPPL.getsym(vn) in known), collect(VarName, keys(values)))
    return isempty(added) ? nothing : first(added)
end

function evaluate!(run::Evaluation, model)
    accs = (TermAccumulator{:LogPrior}(run), TermAccumulator{:LogLikelihood}(run))
    try
        Turing.DynamicPPL.init!!(
            Random.default_rng(), model, Turing.DynamicPPL.OnlyAccsVarInfo(accs), run, Turing.DynamicPPL.UnlinkAll(),
        )
    catch err
        added = added_parameter(err)
        added === nothing || throw(ChangingParameter(added))
        # Past a term with zero density, a value may be out of bounds for the code after it.
        (run.impossible > 0 && !(err isa InterruptException)) || rethrow()
    end
    return run
end

# A parameter that exists, or has the same values to choose from, only for some values of
# the discrete ones.
struct ChangingParameter <: Exception
    vn::VarName
end
Base.showerror(io::IO, err::ChangingParameter) = print(
    io, "the discrete parameters in an MH block decide whether $(err.vn) exists, its length or its ",
    "kind of distribution; put them and $(err.vn) in one Gibbs block",
)
owns(sampler::ExactDraw, vn) = any(own -> Turing.DynamicPPL.subsumes(own, vn), sampler.names)

mutable struct ExactDrawState
    sites::Dict{VarName,UnitRange{Int}}
    values::Vector{Any}
    raw::Any
    # Parameters with the same label are drawn together. Labels only ever merge.
    labels::Vector{Int}
    owners::Dict{Any,Int}
    links::Vector{Tuple{Int,Int}}
    others::Set{VarName}
    warned::Bool
    sweeps::Int
    impossible::Int
end

function site_name(state, site)
    for (vn, sites) in state.sites
        site in sites || continue
        return length(sites) == 1 ? string(vn) : "$vn[$(site - first(sites) + 1)]"
    end
end
function group_name(state, group)
    shown = join((site_name(state, site) for site in first(group, 3)), ", ")
    return length(group) > 3 ? "$shown and $(length(group) - 3) more" : shown
end

# Record the named terms that changed between two evaluations as depending on `site`.
function record_links!(state, site, before, after)
    claim(name) = begin
        name === nothing && return
        owner = get!(state.owners, name, site)
        state.labels[owner] == state.labels[site] || push!(state.links, (owner, site))
    end
    if before.names == after.names
        for i in eachindex(before.terms)
            before.terms[i] == after.terms[i] || claim(before.names[i])
        end
        return
    end
    # A model may return early once its density is zero, which says nothing about the
    # terms it did not reach.
    named(run) = Dict(name => term for (name, term) in zip(run.names, run.terms) if name !== nothing)
    old, new = named(before), named(after)
    for name in union(keys(old), keys(new))
        if haskey(old, name) && haskey(new, name)
            old[name] == new[name] || claim(name)
        elseif (haskey(old, name) ? after : before).impossible == 0
            claim(name)
        end
    end
    return
end

function merge_links!(state)
    for (a, b) in state.links
        keep, drop = minmax(state.labels[a], state.labels[b])
        keep == drop || replace!(state.labels, drop => keep)
    end
    empty!(state.links)
    return
end

# A link found after the warmup leaves the draws valid, but they can be slow to move.
function report_links!(state)
    late = findfirst(((a, b),) -> state.labels[a] != state.labels[b], state.links)
    if late !== nothing && !state.warned
        a, b = state.links[late]
        state.warned = true
        @warn "$(site_name(state, a)) and $(site_name(state, b)) turned out to depend on each other only after " *
            "the warmup, so they are drawn separately and can be slow to change; use a longer warmup"
    end
    empty!(state.links)
    return
end

# Every evaluation with nonzero density must reach the same parameters.
function check_same_parameters(state, before, after)
    after.impossible == 0 || return
    if length(after.reached) != length(state.values)
        missed = setdiff(eachindex(state.values), after.reached)
        throw(ChangingParameter(first(vn for (vn, sites) in state.sites if first(missed) in sites)))
    end
    (before.impossible > 0 || before.names == after.names) && return
    for name in symdiff(before.names, after.names)
        name !== nothing && first(name) in state.others && throw(ChangingParameter(first(name)))
    end
    return
end

function next_combination!(path)
    while !isempty(path)
        choice = last(path)
        choice.index < length(choice.values) && (choice.index += 1; return true)
        pop!(path)
    end
    return false
end

# Draw the parameters in `group` from their full conditional, and return the evaluation at
# the new values. `current` is the evaluation at the values they have now, which come first
# in `path` so that they are not evaluated again.
function draw_group(rng, model, state, group, current, limit)
    path = [
        Choice([current.values[site]; filter(!isequal(current.values[site]), collect(Any, current.options[site]))], 1)
        for site in current.reached if site in group
    ]
    too_many() = error(
        "the discrete parameters $(group_name(state, group)) depend on each other and have more than " *
        "$limit combinations of values, too many to draw together; use PG with many particles for their Gibbs block",
    )
    prod(choice -> Float64(length(choice.values)), path; init = 1.0) <= limit || too_many()
    weight(run) = run.logp - log(randexp(rng))
    best, best_weight, visited = current, weight(current), 1
    while next_combination!(path)
        (visited += 1) > limit && too_many()
        run = evaluate!(Evaluation(state.sites, current.values, group, path), model)
        check_same_parameters(state, current, run)
        record_links!(state, first(group), current, run)
        # Starting values can have zero density. Until they don't, prefer the values that
        # break the fewest terms.
        run_weight = weight(run)
        if run.impossible < best.impossible ||
           (run.impossible == best.impossible && run_weight > best_weight)
            best, best_weight = run, run_weight
        end
    end
    return best
end

# The evaluation at other values, or `nothing` where the model fails: some values are out of
# bounds for it until their group is known.
function try_values(model, state, values)
    try
        return evaluate!(Evaluation(state.sites, values), model)
    catch err
        err isa Union{InterruptException,ChangingParameter} && rethrow()
        return nothing
    end
end

# Link the parameters that share a term at scattered values, since some links only show
# away from the starting values.
function probe_links!(rng, model, state, limit)
    for _ in 1:LINK_PROBES
        start = evaluate!(Evaluation(state.sites, state.values), model)
        for site in start.reached
            rand(rng, Bool) && (start.values[site] = rand(rng, start.options[site]))
        end
        start = try_values(model, state, start.values)
        start === nothing && continue
        for site in start.reached
            others = filter(!isequal(start.values[site]), collect(Any, start.options[site]))
            length(others) > 10 && (others = rand(rng, others, 10))
            for value in others
                values = copy(start.values)
                values[site] = value
                run = try_values(model, state, values)
                run === nothing || record_links!(state, site, start, run)
            end
        end
        merge_links!(state)
        find_interactions!(rng, model, state, start, limit)
        merge_links!(state)
    end
    return
end

# Link the parameters whose changes do not add up in the log density. This finds a pair
# where each change is impossible without the other, and a dependence inside terms with no
# name. Every pair is tried when there are few; otherwise sets of parameters, then halves of
# the sets that interact, and some pairs at random.
function find_interactions!(rng, model, state, start, limit)
    start.impossible == 0 || return
    values = copy(start.values)
    sites = filter(start.reached) do site
        others = filter(!isequal(values[site]), collect(Any, start.options[site]))
        isempty(others) || (values[site] = rand(rng, others))
        return !isempty(others)
    end
    seen = Dict{Vector{Int},Float64}()
    density(changed) = get!(seen, changed) do
        new = copy(start.values)
        new[changed] = values[changed]
        run = try_values(model, state, new)
        return run === nothing ? NaN : run.impossible > 0 ? -Inf : run.logp
    end
    function interact(a, b)
        one, other, both = density(a), density(b), density(sort(vcat(a, b)))
        any(isnan, (one, other, both)) && return false
        isfinite(one) && isfinite(other) || return isfinite(both)
        isfinite(both) || return true
        scale = 1 + abs(start.logp) + abs(one) + abs(other) + abs(both)
        return abs(both - one - other + start.logp) > 1.0e-10 * scale
    end
    function search(a, b)
        allequal(state.labels[site] for site in Iterators.flatten((a, b))) && return
        interact(a, b) || return
        if length(a) == length(b) == 1
            push!(state.links, (only(a), only(b)))
            return
        end
        for left in halves(a), right in halves(b)
            search(left, right)
        end
    end
    function search_within(a)
        length(a) > 1 || return
        left, right = halves(a)
        search(left, right)
        search_within(left)
        search_within(right)
    end
    count = length(sites)
    if count * (count - 1) ÷ 2 <= MAX_PAIRS
        for i in 1:count, j in 1:(i - 1)
            search([sites[j]], [sites[i]])
        end
    else
        search_within(sort(sites))
        for _ in 1:MAX_PAIRS
            a, b = rand(rng, sites), rand(rng, sites)
            a == b || search([a], [b])
        end
    end
    return find_rescues!(rng, model, state, start, limit)
end

# A term with no name that makes a value impossible does not say what it depends on. Link
# the parameter to each one that has a value at which it becomes possible.
function find_rescues!(rng, model, state, start, limit)
    others(site) = filter(!isequal(start.values[site]), collect(Any, start.options[site]))
    function at(changes...)
        values = copy(start.values)
        foreach(((site, value),) -> values[site] = value, changes)
        return try_values(model, state, values)
    end
    possible(run) = run !== nothing && run.impossible == 0
    changes = [(site, value) for site in start.reached for value in others(site)]
    blocked = filter(changes) do change
        run = at(change)
        return run !== nothing && any(splat((name, term) -> name === nothing && term == -Inf), zip(run.names, run.terms))
    end
    isempty(blocked) && return
    unexplained = Set(blocked)
    function try_rescue(change, other)
        (a, b) = first(change), first(other)
        state.labels[a] == state.labels[b] && return
        run = at(change, other)
        possible(run) || return
        push!(state.links, (a, b))
        delete!(unexplained, change)
        return
    end
    if length(blocked) * length(changes) <= MAX_RESCUES
        foreach(splat(try_rescue), Iterators.product(blocked, changes))
    else
        for _ in 1:MAX_RESCUES
            try_rescue(rand(rng, blocked), rand(rng, changes))
        end
    end
    # Several that must all agree only become possible together.
    for change in collect(unexplained)
        same = filter(other -> first(other) != first(change) && isequal(last(other), last(change)), blocked)
        possible(at(change, same...)) || continue
        for other in copy(same)
            fewer = filter(!isequal(other), same)
            possible(at(change, fewer...)) && (same = fewer)
        end
        append!(state.links, ((first(change), first(other)) for other in same))
        delete!(unexplained, change)
    end
    # The rest may each be impossible whatever the others are, or need a change not tried
    # here. Draw them together when that is affordable.
    labels = Set(state.labels[first(change)] for change in unexplained)
    sites = filter(site -> state.labels[site] in labels, start.reached)
    if prod(site -> Float64(length(start.options[site])), sites; init = 1.0) <= limit
        append!(state.links, ((first(sites), site) for site in sites))
    end
    return
end
halves(a) = length(a) == 1 ? (a,) : (a[1:(end ÷ 2)], a[(end ÷ 2 + 1):end])

# A draw of every parameter from its prior, or `nothing` where the model fails.
function prior_values(rng, model, state)
    DP = Turing.DynamicPPL
    accs = DP.OnlyAccsVarInfo(DP.RawValueAccumulator(false))
    raw = try
        DP.get_raw_values(last(DP.init!!(rng, model, accs, DP.InitFromPrior(), DP.UnlinkAll())))
    catch err
        err isa InterruptException && rethrow()
        return nothing
    end
    values = copy(state.values)
    for (vn, value) in pairs(raw)
        sites = get(state.sites, vn, nothing)
        (sites === nothing || length(sites) != length(value)) && throw(ChangingParameter(vn))
        values[sites] .= value isa AbstractArray ? vec(value) : Ref(value)
    end
    return values
end

# Propose new values for every parameter from their prior, and accept them with the
# Metropolis-Hastings probability.
function propose_all(rng, model, state, current)
    values = prior_values(rng, model, state)
    values === nothing && return current
    proposed = try_values(model, state, values)
    proposed === nothing && return current
    check_same_parameters(state, current, proposed)
    proposed.impossible > 0 && return current
    current.impossible > 0 && return proposed
    rest(run) = run.logp - sum(
        term for (name, term) in zip(run.names, run.terms) if name !== nothing && haskey(state.sites, first(name));
        init = 0.0,
    )
    return -randexp(rng) < rest(proposed) - rest(current) ? proposed : current
end

function exact_step(rng, model, sampler, state)
    DP = Turing.DynamicPPL
    current = evaluate!(Evaluation(state.sites, state.values), model)
    state.sweeps += 1
    ispow2(state.sweeps) && find_interactions!(rng, model, state, current, sampler.limit)
    state.sweeps <= sampler.warmup ? merge_links!(state) : report_links!(state)
    for label in unique(state.labels)
        group = findall(==(label), state.labels)
        current = draw_group(rng, model, state, group, current, sampler.limit)
    end
    allequal(state.labels) || (current = propose_all(rng, model, state, current))
    state.impossible = current.impossible > 0 ? state.impossible + 1 : 0
    state.impossible > 100 && error(
        "no values of $(group_name(state, eachindex(state.values))) are possible given the other parameters; " *
        "set initial_params to values with nonzero density",
    )
    state.values = current.values
    final = Evaluation(state.sites, state.values)
    accs = DP.OnlyAccsVarInfo(DP.RawValueAccumulator(false))
    state.raw = DP.get_raw_values(last(DP.init!!(rng, model, accs, final, DP.UnlinkAll())))
    return state
end

function exact_state(rng, model, sampler, raw)
    sites = Dict{VarName,UnitRange{Int}}()
    values = Any[]
    for (vn, value) in pairs(raw)
        owns(sampler, vn) || throw(ChangingParameter(vn))
        sites[vn] = (length(values) + 1):(length(values) + length(value))
        append!(values, value)
    end
    # A parameter always depends on its own prior, whose range another one can move.
    owners = Dict{Any,Int}((vn, i) => site for (vn, own) in sites for (i, site) in enumerate(own))
    state = ExactDrawState(
        sites, values, raw, collect(eachindex(values)), owners, Tuple{Int,Int}[], Set{VarName}(), false, 0, 0,
    )
    start = evaluate!(Evaluation(sites, values), model)
    combinations = prod(options -> Float64(length(something(options, 1:0))), start.options; init = 1.0)
    0 < combinations <= ONE_GROUP_LIMIT && fill!(state.labels, 1)
    probe_links!(rng, model, state, sampler.limit)
    return state
end

# `MH` takes over when a value turns up at which one of the block's own parameters comes or
# goes. It proposes them all from their prior, so it can add and remove them.
struct PlainMHState
    state::Any
end
function plain_mh(rng, model, initial_params; kwargs...)
    return PlainMHState(last(Turing.AbstractMCMC.step(rng, model, Turing.MH(); initial_params, kwargs...)))
end

function Turing.AbstractMCMC.step(
    rng::Random.AbstractRNG, model::Turing.DynamicPPL.Model, sampler::ExactDraw; initial_params, kwargs...,
)
    DP = Turing.DynamicPPL
    accs = DP.OnlyAccsVarInfo(DP.RawValueAccumulator(false))
    raw = try
        DP.get_raw_values(last(DP.init!!(rng, model, accs, initial_params, DP.UnlinkAll())))
    catch err
        added = added_parameter(err)
        added === nothing ? rethrow() : throw(ChangingParameter(added))
    end
    try
        return nothing, exact_state(rng, model, sampler, raw)
    catch err
        err isa ChangingParameter && owns(sampler, err.vn) || rethrow()
        return nothing, plain_mh(rng, model, DP.InitFromParams(raw); kwargs...)
    end
end

function Turing.AbstractMCMC.step(
    rng::Random.AbstractRNG, model::Turing.DynamicPPL.Model, sampler::ExactDraw, state::ExactDrawState;
    kwargs...,
)
    try
        return nothing, exact_step(rng, model, sampler, state)
    catch err
        err isa ChangingParameter && owns(sampler, err.vn) || rethrow()
        return nothing, plain_mh(rng, model, Turing.DynamicPPL.InitFromParams(state.raw); kwargs...)
    end
end

function Turing.AbstractMCMC.step(
    rng::Random.AbstractRNG, model::Turing.DynamicPPL.Model, ::ExactDraw, state::PlainMHState; kwargs...,
)
    return nothing, PlainMHState(last(Turing.AbstractMCMC.step(rng, model, Turing.MH(), state.state; kwargs...)))
end

function update_others!(state::ExactDrawState, values)
    state.others = Set{VarName}(vn for vn in keys(values) if !haskey(state.sites, vn))
    return state
end

# Turing has renamed parts of this interface. Before 0.44 it was a different one, and `MH`
# keeps every block.
const INFERENCE = Turing.Inference
const HAS_GIBBS_INTERFACE = isdefined(INFERENCE, :gibbs_update_state!!)
@static if HAS_GIBBS_INTERFACE
    INFERENCE.gibbs_update_state!!(
        ::ExactDraw, state::ExactDrawState, ::Turing.DynamicPPL.Model, values::Turing.DynamicPPL.VarNamedTuple,
    ) = update_others!(state, values)
    INFERENCE.gibbs_update_state!!(
        ::ExactDraw, state::PlainMHState, model::Turing.DynamicPPL.Model, values::Turing.DynamicPPL.VarNamedTuple,
    ) = PlainMHState(INFERENCE.gibbs_update_state!!(Turing.MH(), state.state, model, values))
end
@static if isdefined(INFERENCE, :supports_gibbs)
    INFERENCE.supports_gibbs(::ExactDraw) = true
elseif isdefined(INFERENCE, :isgibbscomponent)
    INFERENCE.isgibbscomponent(::ExactDraw) = true
end
@static if isdefined(INFERENCE, :gibbs_get_parameter_values)
    INFERENCE.gibbs_get_parameter_values(state::ExactDrawState) = state.raw
    INFERENCE.gibbs_get_parameter_values(state::PlainMHState) = INFERENCE.gibbs_get_parameter_values(state.state)
elseif isdefined(INFERENCE, :gibbs_get_raw_values)
    INFERENCE.gibbs_get_raw_values(state::ExactDrawState) = state.raw
    INFERENCE.gibbs_get_raw_values(state::PlainMHState) = INFERENCE.gibbs_get_raw_values(state.state)
end
@static if isdefined(INFERENCE, :keeps_linked_layout)
    INFERENCE.keeps_linked_layout(::ExactDraw) = false
end
@static if isdefined(INFERENCE, :allow_varying_dimension)
    INFERENCE.allow_varying_dimension(::ExactDraw) = true
end
@static if isdefined(INFERENCE, :ReshapedBlock)
    INFERENCE.gibbs_update_state!!(
        ::ExactDraw, ::ExactDrawState, ::Turing.DynamicPPL.Model, ::Turing.DynamicPPL.VarNamedTuple, ::INFERENCE.ReshapedBlock,
    ) = error("another Gibbs block changes how many discrete parameters there are; put them in one block")
    INFERENCE.gibbs_update_state!!(
        ::ExactDraw, state::PlainMHState, model::Turing.DynamicPPL.Model, values::Turing.DynamicPPL.VarNamedTuple,
        block::INFERENCE.ReshapedBlock,
    ) = PlainMHState(INFERENCE.gibbs_update_state!!(Turing.MH(), state.state, model, values, block))
end

# Gives every finite discrete parameter a value that its prior may make rare, and one of
# them a chosen value.
struct AnyValue <: Turing.DynamicPPL.AbstractInitStrategy
    name::Any
    part::Int
    value::Any
end
AnyValue() = AnyValue(nothing, 0, nothing)
function Turing.DynamicPPL.init(rng::Random.AbstractRNG, vn::VarName, dist::Distribution, any::AnyValue)
    value = rand(rng, dist)
    if has_finite_values(dist)
        drawn = [rand(rng, finite_values(part)) for part in independent_parts(dist)]
        vn == any.name && any.part <= length(drawn) && (drawn[any.part] = any.value)
        value = value isa AbstractArray ? convert(typeof(value), reshape(drawn, size(value))) : only(drawn)
    end
    return Turing.DynamicPPL.TransformedValue(value, Turing.DynamicPPL.NoTransform())
end

# The distribution of every parameter at random values, or `nothing` if the model cannot be
# evaluated there.
function parameter_distributions(model, seed, strategy)
    DP = Turing.DynamicPPL
    try
        accs = DP.OnlyAccsVarInfo((DP.PriorDistributionAccumulator(),))
        accs = last(DP.init!!(StableRNG(seed), model, accs, strategy, DP.UnlinkAll()))
        return collect(Any, pairs(DP.getacc(accs, Val(:PriorDistributionAccumulator)).values))
    catch err
        err isa InterruptException && rethrow()
        return nothing
    end
end

# Whether a block holds the same finite discrete parameters at random values, and at every
# value of each one of them.
function always_finite(names, model)
    DP = Turing.DynamicPPL
    function block(seed, strategy)
        dists = parameter_distributions(model, seed, strategy)
        dists === nothing && return nothing
        return [vn => dist for (vn, dist) in dists if any(own -> DP.subsumes(own, vn), names)]
    end
    shape(dists) = Dict(vn => size(dist) for (vn, dist) in dists)
    first_seen = nothing
    function same(dists)
        dists === nothing && return true
        !isempty(dists) && all(has_finite_values ∘ last, dists) || return false
        first_seen === nothing && (first_seen = dists)
        return shape(dists) == shape(first_seen)
    end
    for seed in 1:5, strategy in (DP.InitFromPrior(), AnyValue())
        same(block(seed, strategy)) || return false
    end
    first_seen === nothing && return false
    for (vn, dist) in first_seen, (i, part) in enumerate(independent_parts(dist)), value in finite_values(part)
        same(block(1, AnyValue(vn, i, value))) || return false
    end
    return true
end

# Draw the `MH` blocks that hold only finite discrete parameters by their exact
# conditionals, and as one block, because parameters in two may have to change at once.
# `MH` keeps a block with any other parameter, or one whose parameters come and go.
function draw_discrete_exactly(sampler::Turing.Gibbs, model, warmup)
    HAS_GIBBS_INTERFACE && !Turing.DynamicPPL.requires_threadsafe(model) || return sampler
    varnames, samplers = collect(Any, sampler.varnames), collect(Any, sampler.samplers)
    exact = findall(i -> samplers[i] isa Turing.MH && always_finite(varnames[i], model), eachindex(samplers))
    isempty(exact) && return sampler
    names = collect(VarName, reduce(vcat, varnames[exact]))
    varnames[first(exact)] = names
    samplers[first(exact)] = ExactDraw(names, EXACT_DRAW_LIMIT, warmup)
    deleteat!(varnames, exact[2:end])
    deleteat!(samplers, exact[2:end])
    return Turing.Gibbs(Tuple(varnames), Tuple(samplers))
end
draw_discrete_exactly(sampler, _model, _warmup) = sampler

# A parameter that each chain left at a value of its own: the chains cannot all be right,
# and R-hat does not exist for constant chains.
function stuck_discrete_warning(sampler::Turing.Gibbs, chn)
    stuck = String[]
    for spl in sampler.samplers
        spl isa ExactDraw || continue
        for vn in filter(vn -> owns(spl, vn), collect(FlexiChains.parameters(chn)))
            draws = chn[FlexiChains.Parameter(vn)]
            (size(draws, 1) < 100 || any(ismissing, draws)) && continue
            for i in eachindex(first(draws))
                columns = [getindex.(draws[:, chain], i) for chain in axes(draws, 2)]
                all(allequal, columns) && !allequal(map(first, columns)) || continue
                push!(stuck, first(draws) isa AbstractArray ? "$vn[$i]" : string(vn))
            end
        end
    end
    isempty(stuck) && return nothing
    more = length(stuck) > 3 ? " and $(length(stuck) - 3) more" : ""
    return "$(join(first(stuck, 3), ", "))$more never changed within a chain but differed between chains, " *
        "so these results are wrong even where R-hat looks fine. Use PG with many particles for their Gibbs block."
end
stuck_discrete_warning(_sampler, _chn) = nothing
