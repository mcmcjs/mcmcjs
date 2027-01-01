# JuliaBUGS fits: samplers, sampling, prior draws and streamed draws.

# The AdvancedHMC sampler for a NUTS/HMC/HMCDA configuration, whole or per Gibbs
# block; nothing for any other algorithm. Adaptation runs off `sample`'s n_adapts,
# so no constructor here takes a step count.
function bugs_hmc_sampler(conf)
    algorithm = get(conf, "algorithm", "NUTS")
    adapt_delta = Float64(get(conf, "adapt_delta", 0.8))
    depthkw = haskey(conf, "max_depth") ? (; max_depth = Int(conf["max_depth"])) : (;)
    algorithm == "NUTS" && return AdvancedHMC.NUTS(adapt_delta; depthkw...)
    algorithm == "HMC" &&
        return AdvancedHMC.HMC(Float64(conf["step_size"]), Int(conf["leapfrog_steps"]))
    algorithm == "HMCDA" && return AdvancedHMC.HMCDA(adapt_delta, Float64(conf["lambda"]))
    return nothing
end

# SliceSampling's univariate samplers move one coordinate at a time, so a
# multi-parameter target needs a multivariate strategy around them. RandPermGibbs
# cycles the coordinates in a random order, and reduces to the plain univariate
# update when a Gibbs block leaves only one.
function bugs_slice_sampler(conf)
    width = Float64(conf["slice_width"])
    return SliceSampling.RandPermGibbs(SliceSampling.SliceSteppingOut(width))
end

# The support of each variable, as `Gibbs` itself classifies it. The stored value
# does not say: JuliaBUGS keeps a latent count in a Float64 array, so a count
# reads as continuous and would draw a Gaussian proposal it cannot represent.
function bugs_node_types(model)
    gd = model.graph_evaluation_data
    return Dict(zip(gd.sorted_nodes, Base.invokelatest(JuliaBUGS.Model._compute_node_types, model)))
end

# A Gaussian step never lands on an integer, so a block of counts gets a lattice
# walk. `Gibbs` draws a finite discrete block exactly instead, whatever it is
# given here.
function bugs_mh_kernel(model, vns, node_types)
    expanded = JuliaBUGS.expand_variables(vns, model.graph_evaluation_data.model_parameters)
    all(vn -> get(node_types, vn, :continuous) === :discrete_infinite, expanded) ||
        return JuliaBUGS.AdvancedMH.RobustAdaptiveMetropolis()
    return JuliaBUGS.AdvancedMH.RWMH([DiscreteUniform(-1, 1) for _ in expanded])
end

# The most value combinations one exact draw may visit, at about 3 microseconds each.
const MAX_JOINT_STATES = 5_000

# How many value combinations an exact joint draw of `vns` visits. JuliaBUGS sums the
# latents out in graph order, so independent states and chains of states cost little
# however many there are, and states that share one observation multiply.
function joint_draw_states(model, vns)
    others = setdiff(JuliaBUGS.model_parameters(model), vns)
    block = isempty(others) ? model : JuliaBUGS.AbstractPPL.condition(model, others)
    block = set_bugs_mode(block, "marginalized")
    cache = block.marginalization_cache
    cache === nothing && return Inf
    gd = block.graph_evaluation_data
    states(i) = length(
        JuliaBUGS.Model._enumerate_discrete_values(
            gd.node_function_vals[i](block.evaluation_env, gd.loop_vars_vals[i]),
        ),
    )
    return sum(values(cache.minimal_cache_keys)) do frontier
        prod(i -> Float64(states(i)), frontier; init = 1.0)
    end
end

# Drawing each variable on its own costs a pass over the graph per variable, so a joint
# draw no dearer than that is always worth it.
function can_draw_jointly(model, vns)
    length(vns) > 1 || return true
    limit = max(MAX_JOINT_STATES, length(vns) * length(model.graph_evaluation_data.sorted_nodes))
    return Base.invokelatest(joint_draw_states, model, vns) <= limit
end

function joint_blocks(model, vns)
    can_draw_jointly(model, vns) && return [vns]
    half = length(vns) ÷ 2
    return [joint_blocks(model, vns[1:half]); joint_blocks(model, vns[(half + 1):end])]
end

# Two discrete states that must agree can only change together, so updating them in
# separate blocks leaves every chain on its starting values, which R-hat cannot see.
# The finite ones are therefore drawn together, and in groups where that is too costly.
split_discrete_warning(n) =
    "the finite discrete parameters are too strongly connected to draw together, so they are drawn in $n groups. " *
    "Parameters in different groups that must change together can stay at their starting values, and R-hat cannot show it. " *
    "Put such parameters in one Gibbs block."

function bugs_mh(model, warnings)
    node_types = bugs_node_types(model)
    parameters = JuliaBUGS.model_parameters(model)
    finite = filter(vn -> node_types[vn] === :discrete_finite, parameters)
    blocks = isempty(finite) ? [] : joint_blocks(model, finite)
    length(blocks) > 1 && push!(warnings, split_discrete_warning(length(blocks)))
    append!(blocks, [[vn] for vn in parameters if node_types[vn] !== :discrete_finite])
    return JuliaBUGS.Gibbs(
        model,
        JuliaBUGS.OrderedDict(vns => bugs_mh_kernel(model, vns, node_types) for vns in blocks),
    )
end

# A count or continuous parameter that no chain ever moved: the same trap as above, in
# the parameters that cannot be drawn exactly.
function stuck_parameters_warning(model, chn)
    node_types = bugs_node_types(model)
    stuck = filter(JuliaBUGS.model_parameters(model)) do vn
        node_types[vn] === :discrete_finite && return false
        draws = chn[FlexiChains.Parameter(vn)]
        return length(draws) > 1 && all(isequal(first(draws)), draws)
    end
    isempty(stuck) && return nothing
    return "$(join(stuck, ", ")) had the same value in every draw of every chain, " *
        "so these results may be wrong even where R-hat looks fine."
end

# One spec block becomes one entry of JuliaBUGS's sampler map, keyed by the
# block's variables together; gradient blocks must carry their AD backend as a
# tuple. JuliaBUGS checks that the map covers every parameter exactly once. Blocks of
# finite discrete variables are merged into one, for the reason given above.
function build_bugs_gibbs(sampler, model, warnings)
    adtype = build_adtype(get(sampler, "adtype", "forwarddiff"))
    node_types = bugs_node_types(model)
    pairs = map(sampler["blocks"]) do block
        vars = [parse_varname(v) for v in block["variables"]]
        key = length(vars) == 1 ? vars[1] : vars
        algorithm = get(block, "algorithm", "NUTS")
        component = algorithm == "MH" ? bugs_mh_kernel(model, vars, node_types) :
            algorithm == "Slice" ? bugs_slice_sampler(block) :
            (bugs_hmc_sampler(block), adtype)
        key => component
    end
    parameters = JuliaBUGS.model_parameters(model)
    expand(key) = JuliaBUGS.expand_variables(key isa Vector ? key : [key], parameters)
    # A block that names nothing in the model is left for JuliaBUGS to refuse.
    function is_finite(pair)
        members = expand(first(pair))
        return !isempty(members) && all(vn -> node_types[vn] === :discrete_finite, members)
    end
    finite = filter(is_finite, pairs)
    if length(finite) > 1
        vns = reduce(vcat, expand.(first.(finite)))
        if can_draw_jointly(model, vns)
            pairs = [filter(!is_finite, pairs); vns => last(first(finite))]
        else
            push!(warnings, split_discrete_warning(length(finite)))
        end
    end
    return JuliaBUGS.Gibbs(model, JuliaBUGS.OrderedDict(pairs))
end

# Unlike the Turing path this needs the model: JuliaBUGS's Gibbs validates its
# sampler map against the model's parameters as it is constructed.
function build_bugs_sampler(sampler, model, warnings)
    hmc = bugs_hmc_sampler(sampler)
    hmc === nothing || return hmc
    algorithm = get(sampler, "algorithm", "NUTS")
    algorithm == "Slice" && return bugs_slice_sampler(sampler)
    # Metropolis over each count and continuous parameter in turn, and the route to
    # discrete latents that marginalization declines.
    algorithm == "MH" && return bugs_mh(model, warnings)
    algorithm == "Gibbs" && return build_bugs_gibbs(sampler, model, warnings)
    return error("the juliabugs backend does not support the $algorithm sampler")
end

# JuliaBUGS compiles the model at runtime, so building and sampling must run in
# separate latest-world frames; merging them reintroduces a world-age error.
# Returns a FlexiChain like the Turing path; gen_chains recovers generated
# quantities (unobserved nodes with no observed descendants) after sampling.
# With a callback, draws stream (see bugs_draw_streamer).
function sample_bugs(
    model, sampler, warmup, draws, chains, rng;
    callback = nothing, thin = 1, threads = false, initial_params = nothing,
    resume = nothing, chain_selection = nothing,
)
    kw = callback === nothing ? (;) : (; callback)
    thin > 1 && (kw = merge(kw, (; thinning = thin)))
    # Ensemble sampling wants one starting point per chain; every chain starts from
    # the values the spec named, and diverges from there through its own stream.
    if initial_params !== nothing && resume === nothing
        selected = chain_selection === nothing ? fill(initial_params, chains) : initial_params
        kw = merge(kw, (; initial_params = selected))
    end
    ensemble = threads ? JuliaBUGS.AbstractMCMC.MCMCThreads() : JuliaBUGS.AbstractMCMC.MCMCSerial()
    # The threaded callback path passes ChannelProgress to a JuliaBUGS Bool check.
    progress_enabled = !(threads && callback !== nothing)
    return Logging.with_logger(JSONProgressLogger()) do
        if chain_selection !== nothing
            seeds = rand(rng, UInt, chain_selection["count"])
            Random.seed!(rng, seeds[chain_selection["index"] + 1])
            JuliaBUGS.AbstractMCMC.sample(
                rng, model, sampler, draws;
                chain_type = FlexiChains.VNChain, n_adapts = warmup, discard_initial = warmup,
                progress = progress_enabled, kw...,
            )
        elseif resume === nothing
            JuliaBUGS.AbstractMCMC.sample(
                rng, model, sampler, ensemble, draws, chains;
                chain_type = FlexiChains.VNChain, n_adapts = warmup, discard_initial = warmup,
                progress = progress_enabled, kw...,
            )
        else
            JuliaBUGS.AbstractMCMC.sample(
                resume["rng"], model, sampler, draws;
                chain_type = FlexiChains.VNChain, n_adapts = 0, discard_initial = 0,
                initial_state = resume["state"], progress = progress_enabled, kw...,
            )
        end
    end
end

# JuliaBUGS prior sampling: each draw is one ancestral pass (evaluate!! with an
# rng samples every unobserved stochastic node from its prior and recomputes the
# deterministic ones; observed data stays fixed). The collected variables are the
# model parameters plus generated quantities, the same columns a posterior fit
# produces through gen_chains.
function sample_bugs_prior(model, draws, chains, rng)
    model = base_bugs(model)
    APPL = JuliaBUGS.AbstractPPL
    vars = vcat(JuliaBUGS.model_parameters(model), JuliaBUGS.generated_quantities(model))
    isempty(vars) && error("the model has no parameters or generated quantities to sample")
    grab(env, vn) = (v = APPL.getvalue(env, vn); v isa AbstractArray ? copy(v) : v)
    columns = Dict(vn => Vector{Any}(undef, draws * chains) for vn in vars)
    for c in 1:chains, i in 1:draws
        env, _ = APPL.evaluate!!(rng, model)
        for vn in vars
            columns[vn][i + (c - 1) * draws] = grab(env, vn)
        end
    end
    dict = Dict{FlexiChains.ParameterOrExtra{<:VarName},Array}(
        FlexiChains.Parameter(vn) =>
            [columns[vn][i + (c - 1) * draws] for i in 1:draws, c in 1:chains] for vn in vars
    )
    return FlexiChains.FlexiChain{VarName}(draws, chains, dict)
end

# The JuliaBUGS counterpart to draw_streamer. A JuliaBUGS transition carries an
# unconstrained parameter vector (or, for the environment-based samplers, an
# evaluation environment), so (unlike the Turing path) draws cannot be read off it
# directly: the generated quantities and any marginalized discrete latents are
# reconstructed only when the draws are laid out. Per batch we therefore build a
# small FlexiChain through the same bundle_transitions + vnchain_to_wire path the
# final file uses, so the streamed leaf names match the file exactly, on a copy of
# the model so reconstruction never perturbs the sampler's state. AbstractMCMC
# passes the 1-based chain index as chain_number; each chain's batches carry a
# per-chain monotonic seq.
function bugs_draw_streamer(
    model, sampler, draws_per_chain::Int, batch_size::Int, chains::Int;
    keep = nothing, report_progress = false, checkpoint = nothing, resume = nothing,
    chain_base = 0,
)
    states = [
        (;
            lock = ReentrantLock(),
            recon = resume === nothing ? deepcopy(model) : resume["recon"],
            side_rng = resume === nothing ? StableRNG(0) : resume["side_rng"],
            seq = Ref(resume === nothing ? 0 : resume["next_seq"]), transitions = Any[],
        ) for _ in 1:chains
    ]
    function emit(state, chain, iteration, rng, sampler_state)
        isempty(state.transitions) && return
        chn = JuliaBUGS.bundle_transitions(
            FlexiChains.VNChain, state.recon, state.transitions, sampler; rng = state.side_rng,
        )
        wire = vnchain_to_wire(chn; keep)
        nIter, total, _ = wire["size"]
        flat = wire["value_flat"]
        params = wire["parameters"]
        cols = Dict(params[p] => [flat[i + (p - 1) * nIter] for i in 1:nIter] for p in 1:total)
        info = checkpoint === nothing ? nothing : checkpoint(
            rng, sampler_state, chain, iteration, state.seq[];
            extra = Dict("recon" => state.recon, "side_rng" => deepcopy(state.side_rng)),
        )
        payload = Dict(
            "mcmcjs" => "draws",
            "chain" => chain + chain_base,
            "seq" => state.seq[],
            "iteration" => iteration + (resume === nothing ? 0 : resume["iteration"]),
            "draws" => cols,
        )
        info === nothing || (payload["checkpoint"] = info)
        emit_wire(payload)
        if report_progress
            emit_wire(
                Dict(
                    "mcmcjs" => "progress", "chain" => chain + 1, "of" => chains,
                    "fraction" => round(min(1, iteration / draws_per_chain); digits = 4),
                    "done" => iteration >= draws_per_chain,
                ),
            )
        end
        state.seq[] += 1
        empty!(state.transitions)
    end
    return function (_rng, _model, _sampler, transition, _state, iteration; chain_number = 1, _kwargs...)
        c = Int(chain_number) - 1
        state = states[c + 1]
        lock(state.lock) do
            push!(state.transitions, deepcopy(transition))
            if length(state.transitions) >= batch_size || iteration >= draws_per_chain
                emit(state, c, iteration, _rng, _state)
            end
        end
    end
end
