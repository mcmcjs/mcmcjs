# Turing fits: sampler options, sampling, streamed draws and observed values.

# A Turing model file may declare the AD backend it needs by exporting, e.g.,
# `const MCMC_DEFAULTS = (; adtype = "mooncake")`. A spec or flag adtype wins;
# the model default fills in only when the request leaves adtype unset.
function apply_model_defaults(sampler, mod)
    haskey(sampler, "adtype") && return sampler
    # Only the gradient samplers take an AD backend.
    get(sampler, "algorithm", "NUTS") in ("NUTS", "HMC", "HMCDA", "Gibbs", "External") ||
        return sampler
    Base.invokelatest(isdefined, mod, :MCMC_DEFAULTS) || return sampler
    defaults = Base.invokelatest(getfield, mod, :MCMC_DEFAULTS)
    hasproperty(defaults, :adtype) || return sampler
    merged = copy(sampler)
    merged["adtype"] = String(defaults.adtype)
    return merged
end

function build_adtype(name)
    name == "forwarddiff" && return Turing.ADTypes.AutoForwardDiff()
    name == "reversediff" && return Turing.ADTypes.AutoReverseDiff()
    name == "mooncake" && return Turing.ADTypes.AutoMooncake(; config = nothing)
    error("unsupported adtype: $name")
end

function build_sampler(sampler, modelmod = nothing)
    algorithm = get(sampler, "algorithm", "NUTS")
    # Prior draws are iid: no warmup, no adaptation. The JuliaBUGS path samples
    # ancestrally (sample_bugs_prior) instead of going through a sampler object.
    algorithm == "Prior" && return Turing.Prior(), 0
    warmup = Int(get(sampler, "warmup", 1000))
    adapt_delta = Float64(get(sampler, "adapt_delta", 0.8))
    algorithm == "MH" && return Turing.MH(), warmup
    algorithm == "ESS" && return Turing.ESS(), warmup
    algorithm == "SMC" && return Turing.SMC(), warmup
    algorithm == "PG" && return Turing.PG(Int(sampler["particles"])), warmup
    adkw = haskey(sampler, "adtype") ? (; adtype = build_adtype(sampler["adtype"])) : (;)
    depthkw = haskey(sampler, "max_depth") ? (; max_depth = Int(sampler["max_depth"])) : (;)
    algorithm == "NUTS" && return Turing.NUTS(warmup, adapt_delta; depthkw..., adkw...), warmup
    algorithm == "HMC" &&
        return Turing.HMC(Float64(sampler["step_size"]), Int(sampler["leapfrog_steps"]); adkw...),
        warmup
    algorithm == "HMCDA" &&
        return Turing.HMCDA(warmup, adapt_delta, Float64(sampler["lambda"]); adkw...), warmup
    algorithm == "Gibbs" && return build_gibbs(sampler, adkw, warmup), warmup
    if algorithm == "External"
        modelmod === nothing && error("the External algorithm applies to Turing models only")
        Base.invokelatest(isdefined, modelmod, :MCMC_SAMPLER) ||
            error("algorithm External needs the model file to define MCMC_SAMPLER")
        ext = Base.invokelatest(getfield, modelmod, :MCMC_SAMPLER)
        return Turing.externalsampler(ext; adkw...), warmup
    end
    error("unsupported sampler algorithm: $algorithm")
end

# One Gibbs component: the block's variables get the block's sampler. A single
# variable keys by symbol, several by tuple, matching Turing's constructor.
function block_sampler(block, adkw, warmup)
    algorithm = get(block, "algorithm", "NUTS")
    adapt_delta = Float64(get(block, "adapt_delta", 0.8))
    algorithm == "MH" && return Turing.MH()
    algorithm == "ESS" && return Turing.ESS()
    algorithm == "PG" && return Turing.PG(Int(block["particles"]))
    depthkw = haskey(block, "max_depth") ? (; max_depth = Int(block["max_depth"])) : (;)
    algorithm == "NUTS" && return Turing.NUTS(warmup, adapt_delta; depthkw..., adkw...)
    algorithm == "HMC" &&
        return Turing.HMC(Float64(block["step_size"]), Int(block["leapfrog_steps"]); adkw...)
    algorithm == "HMCDA" &&
        return Turing.HMCDA(warmup, adapt_delta, Float64(block["lambda"]); adkw...)
    error("unsupported Gibbs block algorithm: $algorithm")
end

function build_gibbs(sampler, adkw, warmup)
    pairs = map(sampler["blocks"]) do block
        vars = Symbol.(block["variables"])
        key = length(vars) == 1 ? vars[1] : Tuple(vars)
        key => block_sampler(block, adkw, warmup)
    end
    return Turing.Gibbs(pairs...)
end

# Extra keyword arguments for AbstractMCMC.sample, from the request's sampler
# table: thinning, burn-in for the non-adaptive samplers (NUTS and HMCDA discard
# their own adaptation), and named starting values replicated across chains.
function sampling_kwargs(sampler, warmup, chains)
    kw = (;)
    thin = Int(get(sampler, "thin", 1))
    thin > 1 && (kw = merge(kw, (; thinning = thin)))
    algorithm = get(sampler, "algorithm", "NUTS")
    if algorithm in ("MH", "HMC", "ESS", "PG", "Gibbs", "External") && warmup > 0
        kw = merge(kw, (; discard_initial = warmup))
    end
    # AdvancedHMC-style external samplers adapt only when told how many steps to
    # use; without n_adapts a chain can freeze at its initial point.
    if algorithm == "External" && warmup > 0
        kw = merge(kw, (; n_adapts = warmup))
    end
    # NUTS/HMCDA blocks inside Gibbs adapt only through the sample-level nadapts
    # keyword (the constructor's count is ignored there); without it the block
    # never tunes its step size and can freeze.
    if algorithm == "Gibbs" && warmup > 0
        blocks = get(sampler, "blocks", Any[])
        if any(get(b, "algorithm", "NUTS") in ("NUTS", "HMCDA") for b in blocks)
            kw = merge(kw, (; nadapts = warmup))
        end
    end
    if haskey(sampler, "initial_params")
        nt = (; (Symbol(k) => narrow(v) for (k, v) in sampler["initial_params"])...)
        strategy = Turing.DynamicPPL.InitFromParams(nt)
        kw = merge(kw, (; initial_params = fill(strategy, chains)))
    end
    return kw
end

# Expand one sampler transition to canonical scalar leaves (theta -> theta[1], ...),
# the same names the final samples file uses, so streamed batches reconstruct it.
# Sampler statistics (acceptance rate, tree depth, ...) ride along under the same
# names the samples file records as internals, so consumers get per-draw
# diagnostics without a second channel; Bool stats become 0/1.
function flatten_draw(transition)
    out = Pair{String,Union{Float64,Nothing}}[]
    for (vn, val) in pairs(transition.params)
        for (leaf, leafval) in Turing.DynamicPPL.varname_and_value_leaves(vn, val)
            push!(out, string(leaf) => wire_value(leafval))
        end
    end
    if hasproperty(transition, :stats)
        params = Set(first.(out))
        for (name, value) in pairs(transition.stats)
            value isa Real && push!(out, stat_name(string(name), params) => wire_value(value))
        end
    end
    return out
end

# A per-draw callback that emits {"mcmcjs":"draws",...} batches on PROGRESS_IO as
# sampling proceeds. AbstractMCMC passes the 1-based chain index as `chain_number`;
# each batch carries a per-chain monotonic seq, and a chain's batches concatenate
# (by leaf name) to the final samples file. Each chain owns its buffer because
# threaded callbacks can run at the same time.
mutable struct DrawStreamState
    lock::ReentrantLock
    seq::Int
    names::Vector{String}
    buffer::Dict{String,Vector{Union{Float64,Nothing}}}
    filled::Int
end
DrawStreamState() =
    DrawStreamState(ReentrantLock(), 0, String[], Dict{String,Vector{Union{Float64,Nothing}}}(), 0)

function draw_streamer(
    draws_per_chain::Int, batch_size::Int, chains::Int;
    report_progress = false, checkpoint = nothing,
    chain_base = 0, iteration_offset = 0, seq_offset = 0,
    warmup = 0, warmup_offset = 0, total_warmup = warmup,
    warmup_checkpoint = nothing,
)
    batch_size > 0 || error("draw batch size must be positive")
    states = [DrawStreamState() for _ in 1:chains]
    for state in states
        state.seq = seq_offset
    end
    function emit(state, chain, iteration, checkpoint_info)
        state.filled == 0 && return
        cols = Dict(n => copy(state.buffer[n]) for n in state.names)
        payload = Dict(
            "mcmcjs" => "draws",
            "chain" => chain + chain_base,
            "seq" => state.seq,
            "iteration" => iteration + iteration_offset,
            "draws" => cols,
        )
        checkpoint_info === nothing || (payload["checkpoint"] = checkpoint_info)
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
        state.seq += 1
        for n in state.names
            empty!(state.buffer[n])
        end
        state.filled = 0
    end
    return function (_rng, _model, _sampler, transition, _state, iteration; chain_number = 1, _kwargs...)
        c = Int(chain_number) - 1
        state = states[c + 1]
        lock(state.lock) do
            if iteration <= warmup
                if warmup_checkpoint !== nothing &&
                   (iteration % batch_size == 0 || iteration == warmup)
                    info = warmup_checkpoint(_rng, _state, c, iteration, 0)
                    emit_wire(Dict(
                        "mcmcjs" => "warmup_checkpoint", "chain" => c + chain_base,
                        "iteration" => iteration + warmup_offset,
                        "warmup" => total_warmup, "checkpoint" => info,
                    ))
                end
                return
            end
            iteration -= warmup
            for (n, v) in flatten_draw(transition)
                column = get!(state.buffer, n) do
                    push!(state.names, n)
                    Vector{Union{Float64,Nothing}}(nothing, state.filled)
                end
                push!(column, v)
            end
            state.filled += 1
            # A draw can leave out a variable (a branch not taken, a shorter
            # array). null holds its place, as it does in the samples file.
            for column in values(state.buffer)
                length(column) < state.filled && push!(column, nothing)
            end
            if state.filled >= batch_size || iteration >= draws_per_chain
                info = checkpoint === nothing ? nothing : checkpoint(_rng, _state, c, iteration, state.seq)
                emit(state, c, iteration, info)
            end
        end
    end
end

# Turing observes a variable only when its name is a model argument. A dict-reading
# model (`y = data["y"]; y[i] ~ dist`) would otherwise SAMPLE its outcome instead of
# observing it, so condition the built model on the data columns to turn each such
# `~` into an observation. Columns that are already model arguments are skipped: they
# are observed by construction, and conditioning one that is also an argument errors.
# Do not probe the model to find latent columns (e.g. via VarInfo): evaluating a
# dict-reading model assigns prior draws into the array the data is read from,
# corrupting it before we condition. Predictor columns carry no `~`, so conditioning
# on them is a harmless no-op. A missing entry is left out, so Turing samples it.
function condition_on_data(model, data)
    nt = data isa ModelData ? getfield(data, :nt) : data
    nt isa NamedTuple || return model
    argnames = keys(model.args)
    observed = Turing.DynamicPPL.VarNamedTuple()
    for (k, v) in pairs(nt)
        Base.isidentifier(string(k)) && !(k in argnames) || continue
        name = VarName{k}()
        entries = has_missing(v) ? Turing.DynamicPPL.varname_and_value_leaves(name, v) : ((name, v),)
        for (vn, x) in entries
            x === missing && continue
            observed = Turing.DynamicPPL.templated_setindex!!(observed, x, vn, v)
        end
    end
    isempty(observed) && return model
    return Turing.DynamicPPL.condition(model, observed)
end

# Build the model and sample in one call so both run in the latest world age:
# the model methods are defined by `include` at runtime, so a plain call from
# this (older) world would fail with "method too new". invokelatest fixes that.
# With a callback, draws stream.
function build_and_sample(
    entry, data, sampler, draws, chains, rng;
    callback = nothing, extra = (;), parallel = "serial", resume = nothing,
    chain_selection = nothing, visible_warmup = 0, total_warmup = 0, warnings = String[],
    before_sampling = Returns(nothing),
)
    model = condition_on_data(entry(data), data)
    sampler = draw_discrete_exactly(sampler, model, get(extra, :discard_initial, 0))
    # Turing before 0.45 defaults to an MCMCChains chain, and 0.50 to no chain at all.
    kw = merge((; chain_type = FlexiChains.VNChain), extra)
    callback === nothing || (kw = merge(kw, (; callback)))
    ensemble = parallel == "threads" ? MCMCThreads() :
        parallel == "distributed" ? MCMCDistributed() : MCMCSerial()
    progress_enabled = !(parallel == "threads" && callback !== nothing)
    before_sampling()
    chn = Logging.with_logger(JSONProgressLogger(warnings)) do
        if chain_selection !== nothing
            seeds = rand(rng, UInt, chain_selection["count"])
            Random.seed!(rng, seeds[chain_selection["index"] + 1])
            selected_kw = haskey(kw, :initial_params) ?
                merge(kw, (; initial_params = only(kw.initial_params))) : kw
            sample(
                rng, model, sampler, draws + visible_warmup;
                progress = progress_enabled,
                (visible_warmup > 0 ? (; discard_adapt = false) : (;))...,
                selected_kw...,
            )
        elseif resume === nothing
            sample(
                rng, model, sampler, ensemble, draws + visible_warmup, chains;
                progress = progress_enabled,
                (visible_warmup > 0 ? (; discard_adapt = false) : (;))...,
                kw...,
            )
        elseif get(resume, "phase", nothing) == "warmup"
            # `sample` checks the model, `mcmcsample` does not.
            Turing.DynamicPPL.check_model(model)
            Turing.AbstractMCMC.mcmcsample(
                resume["rng"], model, sampler, draws + visible_warmup;
                initial_state = restored_state(resume["state"], model, sampler),
                nadapts = total_warmup, discard_initial = 0,
                progress = progress_enabled, kw...,
            )
        else
            sample(
                resume["rng"], model, sampler, draws;
                initial_state = restored_state(resume["state"], model, sampler),
                nadapts = 0, discard_adapt = false,
                progress = progress_enabled, kw...,
            )
        end
    end
    stuck = stuck_discrete_warning(sampler, chn)
    stuck === nothing || push!(warnings, stuck)
    return chn
end

# Distributed chains need the model's definitions on every process: workers load
# this package (ModelData and friends), then all processes include the model file
# into Main so the serialized model's references resolve identically everywhere.
function setup_distributed(chains, model_file)
    missing_workers = chains - Distributed.nworkers()
    if Distributed.nprocs() == 1 || missing_workers > 0
        Distributed.addprocs(
            Distributed.nprocs() == 1 ? chains : missing_workers;
            exeflags = ["--project=$(Base.active_project())", "--startup-file=no"],
        )
        # Workers start with this process's LOAD_PATH and DEPOT_PATH.
        Distributed.remotecall_eval(Main, Distributed.workers(), :(import MCMCJSDriver))
    end
    Distributed.remotecall_eval(Main, Distributed.procs(), :(Base.include(Main, $model_file)))
end

mutable struct ObservedSites <: Turing.DynamicPPL.AbstractAccumulator
    values::Vector{Pair{String,Any}}
end

Turing.DynamicPPL.accumulator_name(::ObservedSites) = :ObservedSites
Base.copy(acc::ObservedSites) = ObservedSites(deepcopy(acc.values))
Turing.DynamicPPL.reset(::ObservedSites) = ObservedSites(Pair{String,Any}[])
Turing.DynamicPPL.split(acc::ObservedSites) = Turing.DynamicPPL.reset(acc)
Turing.DynamicPPL.combine(a::ObservedSites, b::ObservedSites) =
    ObservedSites(vcat(a.values, b.values))
Turing.DynamicPPL.accumulate_assume!!(acc::ObservedSites, _args...) = acc
function Turing.DynamicPPL.accumulate_observe!!(acc::ObservedSites, _right, left, vn, _template)
    vn isa VarName || error("an observed site has no variable name")
    push!(acc.values, string(vn) => deepcopy(left))
    return acc
end

function observed_value(value, name)
    if value isa AbstractArray
        return map(v -> observed_value(v, name), value)
    elseif value isa Bool || value isa AbstractString
        return value
    elseif value isa Real && isfinite(value)
        return value
    end
    error("observed value for $name is not a finite JSON scalar or array")
end

function observed_terms(values)
    seen = Set{String}()
    terms = Dict{String,Any}[]
    for (name, value) in values
        name in seen && error("observed site $name was recorded more than once")
        push!(seen, name)
        push!(terms, Dict("name" => name, "value" => observed_value(value, name)))
    end
    isempty(terms) && error("the model has no observed variables")
    sort!(terms; by = t -> t["name"])
    return terms
end

function observed_turing(model, posterior)
    DP = Turing.DynamicPPL
    reference = nothing
    for chain in FlexiChains.chain_indices(posterior), iter in FlexiChains.iter_indices(posterior)
        vi = DP.setacc!!(DP.VarInfo(), ObservedSites(Pair{String,Any}[]))
        _, vi = DP.init!!(model, vi, DP.InitFromParams(posterior, iter, chain, nothing), DP.UnlinkAll())
        terms = observed_terms(DP.getacc(vi, Val(:ObservedSites)).values)
        if reference === nothing
            reference = terms
        elseif !isequal(terms, reference)
            error("observed values change across posterior draws")
        end
    end
    reference === nothing && error("the posterior has no draws")
    return Dict("schema_version" => 1, "terms" => reference)
end
