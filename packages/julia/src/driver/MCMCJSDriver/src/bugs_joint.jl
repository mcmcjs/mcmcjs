# The exact joint draw of a JuliaBUGS model's finite discrete parameters.

# Two discrete states that must agree can only change together, so updating them in
# separate blocks leaves every chain on its starting values, which R-hat cannot see.
# This `Gibbs` component draws its parameters together. Where that is too costly it draws
# the spec's own blocks in turn, or halves when the spec wrote none, and a block the spec
# wrote is never split. The cost never depends on the values being drawn, which keeps the
# draw exact.
struct JointDraw <: JuliaBUGS.AbstractMCMC.AbstractSampler
    model::Any
    vns::Vector{VarName}
    groups::Vector{Vector{VarName}}
    limit::Float64
    block::Any
    plan::Any
    parts::Ref{Any}
    lock::ReentrantLock
    was_split::Threads.Atomic{Bool}
end

# Threaded sampling copies the sampler for each thread. A draw never changes its block, so
# the chains share it, and with it the parts they build and the record that they did.
Base.deepcopy_internal(draw::JointDraw, ::IdDict) = draw

# The most value combinations one draw may visit, at about 3 microseconds each. Drawing
# each variable on its own takes a pass over the graph per variable, so a joint draw may
# take as many passes, up to 30.
joint_limit(model, vns) =
    Float64(max(5_000, min(30, length(vns)) * length(model.graph_evaluation_data.sorted_nodes)))

# A block the spec wrote may take about 3 seconds a draw before it is refused.
const WHOLE_BLOCK_LIMIT = 1.0e6

# `groups` are the spec's blocks; a single one is the whole draw.
function JointDraw(model, vns; groups = Vector{VarName}[])
    require_juliabugs(v"0.17.1", "drawing discrete parameters needs")
    limit = length(groups) == 1 ? WHOLE_BLOCK_LIMIT : joint_limit(model, vns)
    others = setdiff(JuliaBUGS.model_parameters(model), vns)
    block = isempty(others) ? model : JuliaBUGS.AbstractPPL.condition(model, others)
    block = set_bugs_mode(block, "marginalized")
    block.marginalization_cache === nothing &&
        error("JuliaBUGS cannot draw $(join(vns, ", ")) from their exact distribution")
    plan = Base.invokelatest(elimination_plan, block, others, limit)
    if plan !== nothing
        cache = JuliaBUGS.BangBang.setproperties!!(
            block.marginalization_cache,
            (; marginalization_order = plan.order, minimal_cache_keys = plan.frontiers),
        )
        block = JuliaBUGS.BangBang.setproperty!!(block, :marginalization_cache, cache)
    end
    return JointDraw(
        model, vns, groups, limit, block, plan, Ref{Any}(nothing), ReentrantLock(), Threads.Atomic{Bool}(false),
    )
end

function fits(draw::JointDraw, env = draw.block.evaluation_env)
    length(draw.vns) == 1 && return true
    draw.plan === nothing && return false
    states = draw.plan.range_moves ? joint_states(draw.block, draw.plan, env, draw.limit) : draw.plan.states
    return states <= draw.limit
end

function parts(draw::JointDraw)
    length(draw.groups) == 1 && error(
        "the Gibbs block of $(join(draw.vns, ", ")) has too many combinations of values to draw together; " *
        "split it, keeping parameters that must change together in one block",
    )
    return lock(draw.lock) do
        if draw.parts[] === nothing
            middle = length(draw.vns) ÷ 2
            draw.parts[] = isempty(draw.groups) ?
                [JointDraw(draw.model, draw.vns[1:middle]), JointDraw(draw.model, draw.vns[(middle + 1):end])] :
                [JointDraw(draw.model, group; groups = [group]) for group in draw.groups]
        end
        draw.parts[]
    end
end

function draw_jointly(rng, draw::JointDraw, env)
    if fits(draw, env)
        block = JuliaBUGS.BangBang.setproperty!!(draw.block, :evaluation_env, env)
        return first(JuliaBUGS.gibbs_internal(rng, block, JuliaBUGS.EnumeratedSampler()))
    end
    pieces = parts(draw)
    draw.was_split[] = true
    for piece in pieces
        env = Base.invokelatest(draw_jointly, rng, piece, env)
    end
    return env
end

# An older Turing brings a JuliaBUGS that lacks some of this, and its fits load this file too.
if isdefined(JuliaBUGS, :_select_gibbs_component_sampler) && isdefined(JuliaBUGS, :gibbs_internal)
    JuliaBUGS._select_gibbs_component_sampler(_node_types, draw::JointDraw) = draw
    JuliaBUGS.gibbs_internal(
        rng::Random.AbstractRNG, model::JuliaBUGS.BUGSModel, draw::JointDraw, _state = nothing,
    ) = (draw_jointly(rng, draw, model.evaluation_env), nothing)
end

# A latent's possible values over every combination of the latents its distribution
# depends on. Only a range that can depend on them, such as a binomial's, is enumerated.
function latent_range(block, env, latent, ranges)
    gd = block.graph_evaluation_data
    distribution(e) = gd.node_function_vals[latent.index](e, gd.loop_vars_vals[latent.index])
    support(d) = collect(JuliaBUGS.Model._enumerate_discrete_values(d))
    (latent.fixed_range || isempty(latent.parents)) && return support(distribution(env))
    found = Set{Any}()
    for combination in Iterators.product((ranges[p] for p in latent.parents)...)
        e = env
        for (p, value) in zip(latent.parents, combination)
            e = JuliaBUGS.BangBang.setindex!!(e, value, gd.sorted_nodes[p])
        end
        # Ranges are combined freely here, so a combination may be one that never occurs.
        try
            for i in latent.between
                value = gd.node_function_vals[i](e, gd.loop_vars_vals[i])
                e = JuliaBUGS.BangBang.setindex!!(e, value, gd.sorted_nodes[i])
            end
            union!(found, support(distribution(e)))
        catch
        end
    end
    return collect(found)
end

scratch_env(block, env) = JuliaBUGS.Model.smart_copy_evaluation_env(env, block.mutable_symbols)

# How many value combinations the draw visits from `env`, or Inf once the ranges alone
# would take more than `limit`.
function joint_states(block, plan, env, limit)
    env = scratch_env(block, env)
    ranges = Dict{Int,Vector{Any}}()
    for latent in plan.latents
        prod(p -> Float64(length(ranges[p])), latent.parents; init = 1.0) > limit && return Inf
        ranges[latent.index] = latent_range(block, env, latent, ranges)
    end
    return count_states(plan.frontiers, ranges)
end

count_states(frontiers, ranges) =
    sum(f -> prod(i -> Float64(length(ranges[i])), f; init = 1.0), values(frontiers))

# The order to sum the latents out in, or nothing when it visits more than `limit`
# combinations. JuliaBUGS follows the order of the graph, which for a chain of states
# declared apart from its observations holds every state open at once. Here each step
# takes the latent that leaves the fewest combinations of open latents, those some later
# distribution still needs, and every other node follows the last latent it depends on.
function elimination_plan(block, others, limit)
    gd = block.graph_evaluation_data
    nodes = gd.sorted_nodes
    index = Dict(vn => i for (i, vn) in enumerate(nodes))
    node_types = block.marginalization_cache.node_types
    is_latent = [
        node_types[i] === :discrete_finite && !gd.is_observed_vals[i] &&
        gd.variable_types[i] == JuliaBUGS.Model.ModelParameter for i in eachindex(nodes)
    ]
    others = Set(others)
    env = scratch_env(block, block.evaluation_env)

    scopes = Dict{Int,Vector{Int}}()
    used_in = Dict(i => Int[] for i in eachindex(nodes) if is_latent[i])
    latents = Dict{Int,Any}()
    range_moves = false
    for i in eachindex(nodes)
        gd.is_stochastic_vals[i] || continue
        found, between = JuliaBUGS.dfs_find_stochastic_boundary_and_deterministic_variables_en_route(
            block.g, nodes[i], JuliaBUGS.MetaGraphsNext.inneighbor_labels,
        )
        parents = sort!([index[vn] for vn in found if is_latent[index[vn]]])
        scopes[i] = is_latent[i] ? [parents; i] : parents
        foreach(p -> push!(used_in[p], i), scopes[i])
        is_latent[i] || continue
        fixed_range = gd.node_function_vals[i](env, gd.loop_vars_vals[i]) isa Union{Bernoulli,Categorical}
        between = sort!([index[vn] for vn in between])
        latents[i] = (; index = i, parents, between, fixed_range)
        range_moves |= !fixed_range && any(in(others), found)
    end

    ranges = Dict{Int,Vector{Any}}()
    range_of(i) = get!(() -> latent_range(block, env, latents[i], ranges), ranges, i)
    unplaced = Dict(i => length(scope) for (i, scope) in scopes)
    pending = Dict(i => length(uses) for (i, uses) in used_in)
    placed = Int[]
    open = Int[]
    is_placed = falses(length(nodes))
    ready(i) = !is_placed[i] && all(p -> is_placed[p], latents[i].parents)
    # The open latents that placing `i` closes, `i` itself included.
    function closed_by(i)
        finished = Dict{Int,Int}()
        for f in used_in[i]
            unplaced[f] == 1 && foreach(p -> finished[p] = get(finished, p, 0) + 1, scopes[f])
        end
        return [p for (p, n) in finished if n == pending[p]]
    end
    growth(i) = log(length(range_of(i))) - sum(p -> log(length(range_of(p))), closed_by(i); init = 0.0)

    waiting = sort!(collect(keys(latents)))
    first_waiting = 1
    while length(placed) < length(waiting)
        linked = unique(l for o in open for f in used_in[o] for l in scopes[f] if ready(l))
        next = if isempty(linked)
            while !ready(waiting[first_waiting])
                first_waiting += 1
            end
            waiting[first_waiting]
        else
            argmin(i -> (growth(i), i), linked)
        end
        range_of(next)
        closed = closed_by(next)
        for f in used_in[next]
            unplaced[f] -= 1
            unplaced[f] == 0 && foreach(p -> pending[p] -= 1, scopes[f])
        end
        is_placed[next] = true
        push!(placed, next)
        push!(open, next)
        filter!(!in(closed), open)
        prod(i -> Float64(length(ranges[i])), open; init = 1.0) > min(limit, 1e7) && return nothing
    end

    position = Dict(i => n for (n, i) in enumerate(placed))
    rank = zeros(Int, length(nodes))
    for i in eachindex(nodes)
        rank[i] = get(position, i) do
            parents = JuliaBUGS.MetaGraphsNext.inneighbor_labels(block.g, nodes[i])
            # An observed or conditioned parent has its value already, so nothing waits for it.
            maximum(p -> gd.is_observed_vals[p] ? 0 : rank[p], (index[vn] for vn in parents); init = 0)
        end
    end
    order = sortperm(rank; alg = MergeSort)
    parents = [get(scopes, i, Int[]) for i in eachindex(nodes)]
    frontiers = JuliaBUGS.Model._precompute_minimal_cache_keys(block, order, node_types, parents)
    states = count_states(frontiers, ranges)
    return (; order, frontiers, states, range_moves, latents = [latents[i] for i in placed])
end
