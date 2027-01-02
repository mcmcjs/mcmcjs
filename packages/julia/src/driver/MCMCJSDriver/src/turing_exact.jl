# The exact draw of a Turing model's finite discrete parameters.

# This `Gibbs` component draws each finite discrete parameter from its full conditional
# distribution by evaluating the model at every value. Parameters that share a term of the
# log density are drawn together: two that must agree can only change together, so
# updating them one at a time leaves every chain on its starting values, which R-hat
# cannot see.
struct ExactDraw <: Turing.AbstractMCMC.AbstractSampler
    limit::Int
end

# The most combinations of values one draw may visit, each an evaluation of the model.
const EXACT_DRAW_LIMIT = 5_000

const EXACT_PROBES = 5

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
# could take, and every term of the log density under a name that is the same in each
# evaluation. Parameters in `group` take the values in `path`, which grows as the model
# reaches them, because the values of one can depend on another.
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
    unnamed::Int
    logp::Float64
    impossible::Int
end

function Evaluation(sites, values, group = Int[], path = Choice[])
    return Evaluation(
        sites, copy(values), Vector{Any}(nothing, length(values)), Int[], group, path, 0,
        Any[], Float64[], 0, 0.0, 0,
    )
end

function Turing.DynamicPPL.init(_rng::Random.AbstractRNG, vn::VarName, dist::Distribution, run::Evaluation)
    sites = get(run.sites, vn, nothing)
    parts = independent_parts(dist)
    (sites === nothing || parts === nothing || length(parts) != length(sites)) &&
        error(changing_parameters(vn))
    T = eltype(dist)
    for (site, part) in zip(sites, parts)
        options = finite_values(part)
        options === nothing && error(changing_parameters(vn))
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
    isnan(value) && error("the log density is NaN at $(name_of(name))")
    value == Inf && error("the log density is infinite at $(name_of(name))")
    push!(run.names, name)
    push!(run.terms, value)
    value == -Inf ? (run.impossible += 1) : (run.logp += value)
    return
end
name_of(name::Tuple) = first(name) isa VarName ? string(first(name)) : "a term of the model"

function add_terms!(run::Evaluation, dist, value, vn)
    name = vn isa VarName ? vn : (run.unnamed += 1)
    add_parts!(run, independent_parts(dist), dist, value, name)
    return
end
add_parts!(run, ::Nothing, dist, value, name) =
    add_term!(run, (name, 0), Distributions.loglikelihood(dist, value))
function add_parts!(run, parts, dist, value, name)
    length(parts) == length(value) || return add_parts!(run, nothing, dist, value, name)
    for (i, (part, x)) in enumerate(zip(parts, value))
        add_term!(run, (name, i), logpdf(part, x))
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
    acc.run.unnamed += 1
    add_term!(acc.run, (acc.run.unnamed, 0), value)
    return acc
end

function evaluate!(run::Evaluation, model)
    accs = (TermAccumulator{:LogPrior}(run), TermAccumulator{:LogLikelihood}(run))
    try
        Turing.DynamicPPL.init!!(
            Random.default_rng(), model, Turing.DynamicPPL.OnlyAccsVarInfo(accs), run, Turing.DynamicPPL.UnlinkAll(),
        )
    catch err
        # Past a term with zero density, a value may be out of bounds for the code after it.
        (run.impossible > 0 && !(err isa InterruptException)) || rethrow()
    end
    return run
end

changing_parameters(vn) =
    "the discrete parameters change whether $vn exists, its length or its kind of distribution, so they " *
    "cannot be drawn exactly; put them and $vn in one Gibbs block with PG"

mutable struct ExactDrawState
    sites::Dict{VarName,UnitRange{Int}}
    values::Vector{Any}
    raw::Any
    # Parameters with the same label are drawn together. Labels only ever merge, and a link
    # found during a sweep waits for the next one, so the draws settle on fixed groups.
    labels::Vector{Int}
    owners::Dict{Any,Int}
    links::Vector{Tuple{Int,Int}}
    others::Set{VarName}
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

# Record the terms that changed between two evaluations as depending on `site`.
function record_links!(state, site, before, after)
    claim(name) = begin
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
    old = Dict(zip(before.names, before.terms))
    new = Dict(zip(after.names, after.terms))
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

# Every evaluation with nonzero density must reach the same parameters.
function check_same_parameters(state, before, after)
    after.impossible == 0 || return
    if length(after.reached) != length(state.values)
        missed = setdiff(eachindex(state.values), after.reached)
        error(changing_parameters(site_name(state, first(missed))))
    end
    (before.impossible > 0 || before.names == after.names) && return
    for (name, _) in symdiff(before.names, after.names)
        name isa VarName && name in state.others && error(changing_parameters(name))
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
        "$limit combinations of values, too many to draw together; use PG for their Gibbs block",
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

# Look for parameters that share a term at scattered values, since some links only show
# away from the starting values.
function probe_links!(rng, model, state)
    for _ in 1:EXACT_PROBES
        start = evaluate!(Evaluation(state.sites, state.values), model)
        for site in start.reached
            rand(rng, Bool) && (start.values[site] = rand(rng, start.options[site]))
        end
        start = try
            evaluate!(Evaluation(state.sites, start.values), model)
        catch err
            err isa InterruptException && rethrow()
            continue
        end
        for site in start.reached
            others = filter(!isequal(start.values[site]), collect(Any, start.options[site]))
            length(others) > 10 && (others = rand(rng, others, 10))
            for value in others
                run = Evaluation(state.sites, start.values, [site], [Choice([value], 1)])
                try
                    record_links!(state, site, start, evaluate!(run, model))
                catch err
                    err isa InterruptException && rethrow()
                end
            end
        end
    end
    return
end

function Turing.AbstractMCMC.step(
    rng::Random.AbstractRNG, model::Turing.DynamicPPL.Model, ::ExactDraw; initial_params, kwargs...,
)
    DP = Turing.DynamicPPL
    accs = DP.OnlyAccsVarInfo(DP.RawValueAccumulator(false))
    raw = DP.get_raw_values(last(DP.init!!(rng, model, accs, initial_params, DP.UnlinkAll())))
    sites = Dict{VarName,UnitRange{Int}}()
    values = Any[]
    for (vn, value) in pairs(raw)
        sites[vn] = (length(values) + 1):(length(values) + length(value))
        append!(values, value)
    end
    # A parameter always depends on its own prior, whose range another one can move.
    owners = Dict{Any,Int}((vn, i) => site for (vn, own) in sites for (i, site) in enumerate(own))
    state = ExactDrawState(
        sites, values, raw, collect(eachindex(values)), owners, Tuple{Int,Int}[], Set{VarName}(), 0,
    )
    probe_links!(rng, model, state)
    return nothing, state
end

function Turing.AbstractMCMC.step(
    rng::Random.AbstractRNG, model::Turing.DynamicPPL.Model, sampler::ExactDraw, state::ExactDrawState;
    kwargs...,
)
    DP = Turing.DynamicPPL
    merge_links!(state)
    current = evaluate!(Evaluation(state.sites, state.values), model)
    for label in unique(state.labels)
        group = findall(==(label), state.labels)
        current = draw_group(rng, model, state, group, current, sampler.limit)
    end
    state.impossible = current.impossible > 0 ? state.impossible + 1 : 0
    state.impossible > 100 && error(
        "no values of $(group_name(state, eachindex(state.values))) are possible given the other parameters; " *
        "set initial_params to values with nonzero density",
    )
    state.values = current.values
    final = Evaluation(state.sites, state.values)
    accs = DP.OnlyAccsVarInfo(DP.RawValueAccumulator(false))
    state.raw = DP.get_raw_values(last(DP.init!!(rng, model, accs, final, DP.UnlinkAll())))
    return nothing, state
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
end
@static if isdefined(INFERENCE, :supports_gibbs)
    INFERENCE.supports_gibbs(::ExactDraw) = true
elseif isdefined(INFERENCE, :isgibbscomponent)
    INFERENCE.isgibbscomponent(::ExactDraw) = true
end
@static if isdefined(INFERENCE, :gibbs_get_parameter_values)
    INFERENCE.gibbs_get_parameter_values(state::ExactDrawState) = state.raw
elseif isdefined(INFERENCE, :gibbs_get_raw_values)
    INFERENCE.gibbs_get_raw_values(state::ExactDrawState) = state.raw
end
@static if isdefined(INFERENCE, :keeps_linked_layout)
    INFERENCE.keeps_linked_layout(::ExactDraw) = false
end
@static if isdefined(INFERENCE, :ReshapedBlock)
    INFERENCE.gibbs_update_state!!(
        ::ExactDraw, ::ExactDrawState, ::Turing.DynamicPPL.Model, ::Turing.DynamicPPL.VarNamedTuple, ::INFERENCE.ReshapedBlock,
    ) = error("another Gibbs block changes how many discrete parameters there are; put them in one block with PG")
end

# Gives every finite discrete parameter a value that its prior may make rare.
struct AnyValue <: Turing.DynamicPPL.AbstractInitStrategy end
function Turing.DynamicPPL.init(rng::Random.AbstractRNG, ::VarName, dist::Distribution, ::AnyValue)
    value = rand(rng, dist)
    if has_finite_values(dist)
        drawn = [rand(rng, finite_values(part)) for part in independent_parts(dist)]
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

# Draw the `MH` blocks that hold only finite discrete parameters exactly, and together,
# because parameters in two blocks may have to change at once. `MH` keeps a block with any
# other parameter, or one whose parameters come and go, which it can handle.
function draw_discrete_exactly(sampler::Turing.Gibbs, model)
    HAS_GIBBS_INTERFACE || return sampler
    blocks = findall(spl -> spl isa Turing.MH, collect(Any, sampler.samplers))
    (isempty(blocks) || Turing.DynamicPPL.requires_threadsafe(model)) && return sampler
    draws = filter(!isnothing, [
        parameter_distributions(model, seed, strategy)
        for seed in 1:EXACT_PROBES for strategy in (Turing.DynamicPPL.InitFromPrior(), AnyValue())
    ])
    isempty(draws) && return sampler
    exact = filter(blocks) do block
        found = map(draws) do dists
            [vn => dist for (vn, dist) in dists if any(own -> Turing.DynamicPPL.subsumes(own, vn), sampler.varnames[block])]
        end
        all(dists -> !isempty(dists) && all(has_finite_values ∘ last, dists), found) &&
            allequal(Dict(vn => size(dist) for (vn, dist) in dists) for dists in found)
    end
    isempty(exact) && return sampler
    varnames, samplers = collect(Any, sampler.varnames), collect(Any, sampler.samplers)
    varnames[first(exact)] = reduce(vcat, varnames[exact])
    samplers[first(exact)] = ExactDraw(EXACT_DRAW_LIMIT)
    deleteat!(varnames, exact[2:end])
    deleteat!(samplers, exact[2:end])
    return Turing.Gibbs(Tuple(varnames), Tuple(samplers))
end
draw_discrete_exactly(sampler, _model) = sampler
