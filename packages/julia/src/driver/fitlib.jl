# MCMC.js fit library, shared by the one-shot driver (driver.jl) and the
# persistent worker (worker.jl). handle_request runs one fit or predict request
# (Turing or JuliaBUGS) and writes the draws as the @mcmcjs/core samples
# artifact (a flat JSON wire). This is the only place that touches the backend
# chain type (FlexiChains), so a chain-type change is contained here.
using JSON
using Logging
import Distributed
using Random
using StableRNGs
using Turing
using Turing: VarName
using SHA
using Pkg
import Serialization
# Imported (not `using`) so they do not pull `@model` etc. into Main and clash
# with Turing's exports, which would break Turing model files on include.
import JuliaBUGS
import AdvancedHMC
# Loading SliceSampling activates JuliaBUGS's extension for its derivative-free samplers.
import SliceSampling
import ForwardDiff
# Loading Mooncake activates AbstractPPL's native extension for AutoMooncake.
import Mooncake
# Loading ReverseDiff activates the DynamicPPL extension for AutoReverseDiff.
import ReverseDiff
import FlexiChains
import DimensionalData

# Workers include this file to mirror the master's definitions (ModelData, the
# helpers a deserialized model may reference) when sampling MCMCDistributed.
const FITLIB_FILE = @__FILE__

# AbstractMCMC reports sampling progress through ProgressLogging (reachable via
# Turing's dependency, no extra package in the managed env).
const ProgressLogging = Turing.AbstractMCMC.ProgressLogging

# Where progress JSON lines go: the driver leaves this on stderr; the worker
# points it at the client socket for the duration of a request.
const PROGRESS_IO = Ref{IO}(stderr)
const PROGRESS_IO_LOCK = ReentrantLock()

function emit_wire(payload)
    line = JSON.json(payload)
    lock(PROGRESS_IO_LOCK) do
        println(PROGRESS_IO[], line)
        flush(PROGRESS_IO[])
    end
end

# Translates ProgressLogging records into one JSON line per update
# ({"mcmcjs":"progress",...}). The TypeScript side filters these out of the
# failure protocol's stderr buffer. Info-and-above records pass through to a
# plain console logger; Debug records (AdvancedHMC step-size search) are dropped.
struct JSONProgressLogger <: Logging.AbstractLogger
    fallback::Logging.AbstractLogger
    last::Dict{Int,Float64}
    lock::ReentrantLock
end
JSONProgressLogger() =
    JSONProgressLogger(Logging.ConsoleLogger(stderr, Logging.Info), Dict{Int,Float64}(), ReentrantLock())

Logging.min_enabled_level(::JSONProgressLogger) = Logging.BelowMinLevel
Logging.shouldlog(::JSONProgressLogger, args...) = true
Logging.catch_exceptions(::JSONProgressLogger) = true

function emit_progress(logger::JSONProgressLogger, name, fraction, done)
    m = match(r"Chain (\d+) of (\d+)", String(name))
    chain = m === nothing ? 1 : parse(Int, m.captures[1])
    of = m === nothing ? 1 : parse(Int, m.captures[2])
    f = done ? 1.0 : fraction === nothing ? 0.0 : Float64(fraction)
    # AbstractMCMC already steps by 1%; the dedupe guards chattier emitters.
    lock(logger.lock) do
        if done || f - get(logger.last, chain, -1.0) >= 0.01
            logger.last[chain] = f
            emit_wire(
                Dict(
                    "mcmcjs" => "progress",
                    "chain" => chain,
                    "of" => of,
                    "fraction" => round(f; digits = 4),
                    "done" => done,
                ),
            )
        end
    end
end

function Logging.handle_message(
    logger::JSONProgressLogger, level, message, _module, group, id, file, line; kwargs...
)
    progress = message isa ProgressLogging.ProgressString ? message.progress :
        message isa ProgressLogging.Progress ? message : nothing
    if progress !== nothing
        emit_progress(logger, progress.name, progress.fraction, progress.done)
        return
    end
    if haskey(kwargs, :progress) && (kwargs[:progress] isa Real || kwargs[:progress] == "done")
        value = kwargs[:progress]
        emit_progress(logger, string(message), value == "done" ? nothing : value, value == "done")
        return
    end
    level >= Logging.Info || return
    Logging.handle_message(logger.fallback, level, message, _module, group, id, file, line; kwargs...)
end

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

# Binds the data so a model can read a variable as a property (`data.y`) or by
# index (`data["y"]` / `data[:y]`), with `haskey`/`keys` supported, so models
# written in either idiom run unchanged. The underlying NamedTuple is reached
# via getfield to avoid colliding with a data variable also named `nt`.
struct ModelData
    nt::NamedTuple
end
Base.getproperty(d::ModelData, k::Symbol) = getproperty(getfield(d, :nt), k)
Base.getindex(d::ModelData, k::Symbol) = getproperty(getfield(d, :nt), k)
Base.getindex(d::ModelData, k::AbstractString) = getproperty(getfield(d, :nt), Symbol(k))
Base.haskey(d::ModelData, k::Symbol) = haskey(getfield(d, :nt), k)
Base.haskey(d::ModelData, k::AbstractString) = haskey(getfield(d, :nt), Symbol(k))
Base.keys(d::ModelData) = keys(getfield(d, :nt))
Base.propertynames(d::ModelData) = propertynames(getfield(d, :nt))

# JuliaBUGS requires dense arrays with a concrete numeric eltype, but JSON parses
# them as Vector{Any} (and nested arrays as vectors of vectors). narrow promotes a
# numeric array to a concrete eltype and stacks equal-sized nested arrays into a
# dense array; an empty array becomes Float64[].
function narrow(v::AbstractVector)
    isempty(v) && return Float64[]
    elems = [narrow(x) for x in v]
    if all(e -> e isa AbstractArray, elems) && allequal(size.(elems))
        return stack(elems; dims = 1)
    end
    return eltype(elems) <: Real && !isconcretetype(eltype(elems)) ? float.(elems) : elems
end
narrow(x) = x

# JSON null arrives as `nothing`; map it to `missing`, which both PPLs read as an
# unobserved entry: a sampling statement rather than an observation.
to_missing(x) = x === nothing ? missing : (x isa AbstractVector ? map(to_missing, x) : x)
to_namedtuple(data) = (; (Symbol(k) => to_missing(v) for (k, v) in data)...)

# JuliaBUGS backs an array's unobserved entries with the eltype of its observed
# ones, so an integer censoring time would leave a continuous latent an Int slot
# to live in. Float64 holds a count just as exactly, so it holds either.
function allow_missing(v::AbstractArray)
    any(ismissing, v) || return v
    return convert(AbstractArray{Union{Missing,Float64}}, v)
end
allow_missing(x) = x

bugs_namedtuple(data) =
    (; (Symbol(k) => allow_missing(narrow(to_missing(v))) for (k, v) in data)...)

# Rebuild a posterior VNChain (latents only) from our samples wire so it can feed
# Turing's predict. Scalar leaves are regrouped into their array-valued VarName
# (theta[1..8] -> @varname(theta) holding an 8-vector), so predict matches the
# model's parameters exactly instead of relying on leaf reconstruction. Target
# outcome columns are excluded.
function wire_to_vnchain(wire, targets)
    sz = wire["size"]
    nIter, total, nChains = Int(sz[1]), Int(sz[2]), Int(sz[3])
    flat = wire["value_flat"]
    index = Dict(n => i for (i, n) in enumerate(wire["parameters"]))
    is_target(n) = any(t -> n == t || startswith(n, t * "["), targets)
    keep = [n for n in wire["name_map"]["parameters"] if !is_target(n)]
    cell(name, i, c) = begin
        p = index[name]
        v = flat[i + (p - 1) * nIter + (c - 1) * nIter * total]
        v === nothing ? NaN : Float64(v)
    end
    base_of(n) = (b = findfirst('[', n); b === nothing ? n : n[1:prevind(n, b)])
    idx_of(n) = begin
        b = findfirst('[', n)
        b === nothing && return Int[]
        inner = n[nextind(n, b):prevind(n, findlast(']', n))]
        parse.(Int, split(inner, ','))
    end
    groups = Dict{String,Vector{String}}()
    for n in keep
        push!(get!(groups, base_of(n), String[]), n)
    end
    dict = Dict{FlexiChains.ParameterOrExtra{<:VarName},Array}()
    for (base, names) in groups
        vn = eval(:(Turing.@varname($(Meta.parse(base)))))
        if length(names) == 1 && isempty(idx_of(names[1]))
            m = Matrix{Float64}(undef, nIter, nChains)
            for c in 1:nChains, i in 1:nIter
                m[i, c] = cell(names[1], i, c)
            end
            dict[FlexiChains.Parameter(vn)] = m
        else
            idxs = [idx_of(n) for n in names]
            D = length(idxs[1])
            dims = ntuple(d -> maximum(ix[d] for ix in idxs), D)
            m = Matrix{Array{Float64,D}}(undef, nIter, nChains)
            for c in 1:nChains, i in 1:nIter
                a = Array{Float64,D}(undef, dims...)
                for (n, ix) in zip(names, idxs)
                    a[ix...] = cell(n, i, c)
                end
                m[i, c] = a
            end
            dict[FlexiChains.Parameter(vn)] = m
        end
    end
    return FlexiChains.FlexiChain{VarName}(nIter, nChains, dict)
end

# JSON has no Inf/NaN; a non-finite value (e.g. 1/sqrt(tau) under a diffuse
# prior) becomes null, which the TypeScript parsers read back as NaN.
wire_value(v) = v === missing || !isfinite(v) ? nothing : Float64(v)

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
        for (name, value) in pairs(transition.stats)
            value isa Real && push!(out, string(name) => wire_value(value))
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
            leaves = flatten_draw(transition)
            if isempty(state.names)
                for (n, _) in leaves
                    push!(state.names, n)
                    state.buffer[n] = Union{Float64,Nothing}[]
                end
            end
            for (n, v) in leaves
                push!(get!(state.buffer, n, Union{Float64,Nothing}[]), v)
            end
            state.filled += 1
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
# on them is a harmless no-op.
function condition_on_data(model, data)
    nt = data isa ModelData ? getfield(data, :nt) : data
    nt isa NamedTuple || return model
    argnames = keys(model.args)
    pairs = [k => getproperty(nt, k) for k in keys(nt) if Base.isidentifier(string(k)) && !(k in argnames)]
    isempty(pairs) && return model
    return Turing.DynamicPPL.condition(model, (; pairs...))
end

# What each `~` site's variable held just before the statement ran, in one
# evaluation of the model. DynamicPPL passes accumulators the container of an
# indexed site (`y` for `y[i] ~ dist`) but nothing for a whole variable
# (`y ~ dist`), so `whole` carries those values from the instrumented model.
struct SiteValues
    held::Vector{Float64}
    supplied::Vector{Float64}
    source::Base.RefValue{Union{Nothing,Symbol}}
    scalar::Base.RefValue{Union{Nothing,Real}}
    was_set::Base.RefValue{Bool}
end
SiteValues() = SiteValues(
    Float64[], Float64[], Ref{Union{Nothing,Symbol}}(nothing),
    Ref{Union{Nothing,Real}}(nothing), Ref(false),
)

struct SiteProbe
    sampled::Dict{String,SiteValues}
    observed::Dict{String,SiteValues}
    whole::Dict{Symbol,Any}
    arrays::Vector{Pair{Symbol,AbstractArray}}
    lock::ReentrantLock
end
SiteProbe(nt) = SiteProbe(
    Dict{String,SiteValues}(), Dict{String,SiteValues}(), Dict{Symbol,Any}(),
    [k => a for k in keys(nt) for a in data_arrays(nt[k])], ReentrantLock(),
)

data_arrays(_) = AbstractArray[]
data_arrays(v::AbstractArray) =
    eltype(v) <: Union{Missing,Real} ? AbstractArray[v] :
    foldl((out, x) -> append!(out, data_arrays(x)), v; init = AbstractArray[v])

struct ProbeSites <: Turing.DynamicPPL.AbstractAccumulator
    probe::SiteProbe
end
Turing.DynamicPPL.accumulator_name(::ProbeSites) = :ProbeSites
Base.copy(acc::ProbeSites) = acc
Turing.DynamicPPL.reset(acc::ProbeSites) = acc
Turing.DynamicPPL.split(acc::ProbeSites) = acc
Turing.DynamicPPL.combine(a::ProbeSites, ::ProbeSites) = a
function Turing.DynamicPPL.accumulate_assume!!(acc::ProbeSites, _val, _tval, _logjac, vn, _right, template)
    record_site!(acc.probe, acc.probe.sampled, vn, template, nothing)
    return acc
end
function Turing.DynamicPPL.accumulate_observe!!(acc::ProbeSites, _right, left, vn, template)
    vn isa VarName && record_site!(acc.probe, acc.probe.observed, vn, template, left)
    return acc
end

numbers!(out, x) = out
numbers!(out, x::Real) = (isfinite(x) && push!(out, Float64(x)); out)
numbers!(out, x::AbstractArray) = begin
    for i in eachindex(x)
        isassigned(x, i) && numbers!(out, x[i])
    end
    out
end

# The variable's name without its indices, and what the container holds at the site.
# In a submodel the name leads with a prefix that is not part of the container, and
# the template says how many steps to skip.
function site_value(vn, template)
    DP, APPL = Turing.DynamicPPL, Turing.DynamicPPL.AbstractPPL
    optic = APPL.getoptic(vn)
    if template isa DP.SkipTemplate
        for _ in 1:skipped(template)
            optic = APPL.otail(optic)
        end
        template = template.value
    end
    template isa DP.NoTemplate && return string(vn), nothing, nothing
    name = chopsuffix(string(vn), chopprefix(string(VarName{:_}(optic)), "_"))
    value = try
        optic(template)
    catch
        nothing # not assigned yet
    end
    return string(name), template, value
end
skipped(::Turing.DynamicPPL.SkipTemplate{N}) where {N} = N

function record_site!(probe, sites, vn, template, supplied)
    lock(probe.lock) do
        whole = template isa Turing.DynamicPPL.NoTemplate
        name, template, value = site_value(vn, template)
        whole && (template = value = pop!(probe.whole, Symbol(name), nothing))
        site = get!(SiteValues, sites, name)
        template === nothing || (site.was_set[] = true)
        before = length(site.held)
        numbers!(site.held, value)
        if length(site.held) > before && site.source[] === nothing && template isa AbstractArray
            i = findfirst(p -> Base.mightalias(last(p), template), probe.arrays)
            i === nothing || (site.source[] = first(probe.arrays[i]))
        elseif whole && value isa Real
            site.scalar[] = value
        end
        numbers!(site.supplied, supplied)
    end
    return nothing
end

note_whole!(whole, name, value) = (whole[name] = value; nothing)

function note_whole_sites(ex, whole)
    ex isa Expr && ex.head !== :quote || return ex
    noted = Expr(ex.head, map(a -> note_whole_sites(a, whole), ex.args)...)
    Meta.isexpr(ex, :call, 3) && ex.args[1] === :~ && ex.args[2] isa Symbol || return noted
    y = ex.args[2]
    return :(begin
        $note_whole!($whole, $(QuoteNode(y)), @isdefined($y) ? $y : nothing)
        $noted
    end)
end

function model_definitions!(out, ex, name)
    ex isa Expr || return out
    if ex.head === :macrocall && last(split(string(ex.args[1]), '.')) == "@model"
        definition = ex.args[end]
        Meta.isexpr(definition, (:function, :(=)), 2) &&
            signature_name(definition.args[1]) === name && push!(out, ex)
    else
        foreach(a -> model_definitions!(out, a, name), ex.args)
    end
    return out
end

signature_name(ex) = ex isa Expr ? signature_name(ex.args[1]) : ex
rename_signature(ex, name) =
    ex isa Expr ? Expr(ex.head, rename_signature(ex.args[1], name), ex.args[2:end]...) : name

# The same model, with each whole-variable `y ~ dist` preceded by a note of what `y`
# held. `nothing` when its definition cannot be evaluated on its own, as for a model
# defined inside a function.
function noting_model(model, whole)
    try
        method = first(methods(model.f))
        source = Meta.parseall(read(String(method.file), String); filename = String(method.file))
        definitions = model_definitions!(Expr[], source, nameof(model.f))
        isempty(definitions) && return nothing
        name = gensym(nameof(model.f))
        for ex in definitions
            signature, body = ex.args[end].args
            noted = Expr(:function, rename_signature(signature, name), note_whole_sites(body, whole))
            Core.eval(method.module, Expr(:macrocall, ex.args[1:(end - 1)]..., noted))
        end
        f = Base.invokelatest(getfield, method.module, name)
        return Turing.DynamicPPL.Model{false}(f, model.args, model.defaults, model.context)
    catch
        return nothing
    end
end

function probe_sites(entry, data)
    DP = Turing.DynamicPPL
    data = deepcopy(data)
    probe = SiteProbe(getfield(data, :nt))
    model = condition_on_data(entry(data), data)
    noting = noting_model(model, probe.whole)
    try
        Base.invokelatest(
            DP.init!!, StableRNG(1), something(noting, model),
            DP.OnlyAccsVarInfo(ProbeSites(probe)), DP.InitFromPrior(), DP.UnlinkAll(),
        )
    catch
        # A prior draw can break a model that samples fine. The sites it reached still count.
    end
    return probe, noting !== nothing, keys(model.args)
end

# Values that move when the rows of the data are reordered came from the data, also
# through a transformation. Leftover memory in an uninitialised array does not.
moved(a, b) =
    length(a) == length(b) > 1 && !isapprox(a, b) && isapprox(sort(a), sort(b))

# A variable can hold data and still be sampled, which ignores the data without a
# word: conditioning goes by name, so `y = data["obs"]; y[i] ~ dist` observes nothing.
# The opposite also happens. A row count `N` that came with the data fixes a parameter
# named `N`, and data named `y` replaces a transformed local `y`. Refuse all three.
# The probe runs on copies, since evaluating a model overwrites the arrays it reads.
function check_data_use(entry, data)
    nt = getfield(data, :nt)
    isempty(nt) && return nothing
    global_rng = copy(Random.default_rng())
    problems = try
        data_use_problems(entry, data, nt)
    finally
        copy!(Random.default_rng(), global_rng)
    end
    isempty(problems) || error(join(problems, "\n"))
    return nothing
end

function data_use_problems(entry, data, nt)
    probe, noted, argnames = probe_sites(entry, data)
    problems = String[]
    as_argument = "pass the values as a model argument, which is always observed: " *
        "`@model function my_model(y)` with `build_model(data) = my_model(...)`"

    reordered = Ref{Union{Nothing,SiteProbe}}(nothing)
    function from_data(field, name, held)
        length(held) > 1 && !allequal(held) || return false
        if reordered[] === nothing
            flipped = map(v -> v isa AbstractArray ? reverse(v) : v, nt)
            reordered[] = first(probe_sites(entry, ModelData(flipped)))
        end
        other = get(getfield(reordered[], field), name, nothing)
        return other !== nothing && moved(held, other.held)
    end

    # A copy of an outcome, as storage for a latent, ignores nothing.
    also_observed(held) = any(values(probe.observed)) do site
        length(site.supplied) == length(held) && isapprox(sort(site.supplied), sort(held))
    end

    # Equal numbers can be a coincidence, so the held value has to follow the data's.
    function scalar_source(name, held)
        for (key, v) in pairs(nt)
            v isa Real && v == held || continue
            changed = v + max(one(v), abs(v))
            other = first(probe_sites(entry, ModelData(merge(nt, NamedTuple{(key,)}((changed,))))))
            haskey(other.sampled, name) && other.sampled[name].scalar[] == changed && return key
        end
        return nothing
    end

    for name in sort!(collect(keys(probe.sampled)))
        site = probe.sampled[name]
        isempty(site.held) && continue
        source = site.source[]
        if source === nothing && site.scalar[] !== nothing
            source = scalar_source(name, site.scalar[])
        end
        if source === nothing
            also_observed(site.held) && continue
            from_data(:sampled, name, site.held) || continue
        end
        from = source === nothing ? "values computed from the data" : "the data `$source`"
        push!(
            problems,
            "`$name` holds $from, but the model samples it, so the fit would ignore those values. " *
            "Data is observed when its key matches the variable name in `~`. " *
            "Use one name for both, or $as_argument.",
        )
    end

    for name in sort!(collect(keys(probe.observed)))
        site = probe.observed[name]
        Symbol(name) in argnames && continue
        length(site.held) == length(site.supplied) && !isapprox(site.held, site.supplied) || continue
        from_data(:observed, name, site.held) || continue
        push!(
            problems,
            "`$name` holds values computed from the data, but the data key `$name` has different " *
            "values and the fit would observe those instead. To observe the computed values, " *
            "$as_argument.",
        )
    end

    if noted && haskey(probe.observed, "N") && !(:N in argnames) && !probe.observed["N"].was_set[] &&
       nt.N isa Real && any(v -> v isa AbstractArray, nt) &&
       all(v -> !(v isa AbstractArray) || length(v) == nt.N, nt)
        push!(
            problems,
            "`N` is a variable in the model, but the data has `N` = $(nt.N), its row count " *
            "(a CSV file gets one automatically), so the fit would hold `N` at that value. " *
            "Rename the variable to sample it, or add `N = data[\"N\"]` to the model to observe it.",
        )
    end
    return problems
end

# Build the model and sample in one call so both run in the latest world age:
# the model methods are defined by `include` at runtime, so a plain call from
# this (older) world would fail with "method too new". invokelatest fixes that.
# Returns Turing's default chain type, a FlexiChain. With a callback, draws stream.
function build_and_sample(
    entry, data, sampler, draws, chains, rng;
    callback = nothing, extra = (;), parallel = "serial", resume = nothing,
    chain_selection = nothing, visible_warmup = 0, total_warmup = 0,
)
    model = condition_on_data(entry(data), data)
    kw = callback === nothing ? extra : merge(extra, (; callback))
    ensemble = parallel == "threads" ? MCMCThreads() :
        parallel == "distributed" ? MCMCDistributed() : MCMCSerial()
    progress_enabled = !(parallel == "threads" && callback !== nothing)
    return Logging.with_logger(JSONProgressLogger()) do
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
            Turing.AbstractMCMC.mcmcsample(
                resume["rng"], model, sampler, draws + visible_warmup;
                chain_type = FlexiChains.VNChain, initial_state = resume["state"],
                nadapts = total_warmup, discard_initial = 0,
                progress = progress_enabled, kw...,
            )
        else
            sample(
                resume["rng"], model, sampler, draws;
                initial_state = resume["state"], nadapts = 0, discard_adapt = false,
                progress = progress_enabled, kw...,
            )
        end
    end
end

# Distributed chains need the model's definitions on every process: workers get
# this file (ModelData and friends), then all processes include the model file
# into Main so the serialized model's references resolve identically everywhere.
function setup_distributed(chains, model_file)
    missing_workers = chains - Distributed.nworkers()
    if Distributed.nprocs() == 1 || missing_workers > 0
        Distributed.addprocs(
            Distributed.nprocs() == 1 ? chains : missing_workers;
            exeflags = ["--project=$(Base.active_project())", "--startup-file=no"],
        )
        Distributed.remotecall_eval(
            Main, Distributed.workers(), :(Base.include(Main, $FITLIB_FILE))
        )
    end
    Distributed.remotecall_eval(Main, Distributed.procs(), :(Base.include(Main, $model_file)))
end

# The internals section: one scalar column per sampler statistic, as
# (name, (iter, chain) -> value) pairs. An array-valued statistic (a slice
# sampler reports a proposal count per coordinate) splits into name[i] columns
# the way array parameters do, so nothing the sampler reported is dropped.
function extra_columns(chn)
    cols = Tuple{String,Function}[]
    for e in FlexiChains.extras(chn)
        m = chn[e]
        name = string(Symbol(e))
        if eltype(m) <: Union{Missing,Real}
            push!(cols, (name, (i, c) -> m[i, c]))
        elseif eltype(m) <: AbstractArray && eltype(eltype(m)) <: Union{Missing,Real}
            for idx in eachindex(m[1, 1])
                push!(cols, ("$name[$idx]", (i, c) -> m[i, c][idx]))
            end
        end
    end
    return cols
end

# FlexiChains-native wire writer. DimArray(chn) splits array-valued parameters
# into scalar leaves (theta -> theta[1], theta[2]) in the (iter, chain, param)
# orientation; the sampler's statistics become the internals section. `keep`
# decides by leaf name which columns are written; nothing keeps them all.
function vnchain_to_wire(chn; keep = nothing, drop_initial = 0)
    da = DimensionalData.DimArray(chn)
    names = string.(collect(DimensionalData.lookup(da, :param)))
    arr = parent(da)
    totalIter, nChains, _ = size(arr)
    0 <= drop_initial < totalIter || error("invalid initial draw count")
    nIter = totalIter - drop_initial
    kept = keep === nothing ? eachindex(names) : findall(keep, names)
    pnames = names[kept]
    nParams = length(kept)

    extras = extra_columns(chn)
    enames = first.(extras)
    total = nParams + length(extras)

    flat = Vector{Union{Float64,Nothing}}(undef, nIter * total * nChains)
    for c in 1:nChains, (p, src) in enumerate(kept), i in 1:nIter
        flat[i + (p - 1) * nIter + (c - 1) * nIter * total] = wire_value(arr[i + drop_initial, c, src])
    end
    for (k, (_, draw)) in enumerate(extras)
        p = nParams + k
        for c in 1:nChains, i in 1:nIter
            flat[i + (p - 1) * nIter + (c - 1) * nIter * total] = wire_value(draw(i + drop_initial, c))
        end
    end

    return Dict(
        "size" => [nIter, total, nChains],
        "value_flat" => flat,
        "parameters" => vcat(pnames, enames),
        "name_map" => Dict("parameters" => pnames, "internals" => enames),
    )
end

# A BUGSModel carries its own `base_model` field (the unconditioned model, or
# nothing), so unwrapping has to test the wrapper's type, not for the field.
base_bugs(model) = model isa JuliaBUGS.BUGSModelWithGradient ? model.base_model : model

# `[model].monitor` names the deterministic quantities worth storing; the model's
# parameters are always stored. Unset keeps every column the chain carries. The
# graph's parameter list is read rather than `model_parameters`, which in the
# marginalized mode leaves out the discrete latents the chain still carries.
function bugs_column_filter(request, model)
    monitor = get(request["model"], "monitor", nothing)
    monitor === nothing && return nothing
    keep = Set{String}(String.(monitor))
    for vn in base_bugs(model).graph_evaluation_data.model_parameters
        push!(keep, String(JuliaBUGS.AbstractPPL.getsym(vn)))
    end
    return name -> first(split(name, '['; limit = 2)) in keep
end

# JuliaBUGS samplers that propose in the evaluation environment, so they move the
# discrete latents themselves rather than needing them summed out.
const ENV_BASED_BUGS_SAMPLERS = ("MH", "Gibbs")

# Switches a model to the evaluation mode the spec names. The generated and
# marginalized modes read parameters in unconstrained space, so both need a
# transformed model first. invokelatest is needed because JuliaBUGS `Core.eval`s
# the model's node functions while compiling, putting them in a newer world than
# this frame; the generated mode `Core.eval`s a log-density function here too.
function set_bugs_mode(model, name)
    name == "graph" &&
        return Base.invokelatest(JuliaBUGS.set_evaluation_mode, model, JuliaBUGS.UseGraph())
    mode = name == "generated" ? JuliaBUGS.UseGeneratedLogDensityFunction() :
        name == "marginalized" ? JuliaBUGS.UseAutoMarginalization() :
        error("unsupported evaluation mode: $name")
    return Base.invokelatest(
        JuliaBUGS.set_evaluation_mode, JuliaBUGS.settrans(model, true), mode,
    )
end

# Named starting values, in constrained space, as the spec records them. A name
# the model does not have at all is an error, since `initialize!` would ignore it
# silently. A name that is a variable but not a parameter, an observed node or a
# deterministic one, is left out, as BUGS does with such initial values; the
# published inits of the classic examples carry them.
function initialize_bugs_model(model, sampler)
    haskey(sampler, "initial_params") || return model
    gd = base_bugs(model).graph_evaluation_data
    name(vn) = String(JuliaBUGS.AbstractPPL.getsym(vn))
    parameters = Set(name.(gd.model_parameters))
    known = Set(name.(gd.sorted_nodes))
    for k in keys(sampler["initial_params"])
        k in known || error("initial_params names $k, which is not a variable of this model")
    end
    inits = Dict(k => v for (k, v) in sampler["initial_params"] if k in parameters)
    isempty(inits) && return model
    # A JSON `0` arrives as an integer, and a continuous parameter initialized with it
    # gets an integer slot that the generated log density cannot write a float into.
    types = bugs_node_types(base_bugs(model))
    continuous(k) = all(t == :continuous for (vn, t) in types if name(vn) == k)
    as_float(v) = v isa AbstractArray{<:Real} || v isa Real ? float(v) : v
    values = bugs_namedtuple(inits)
    values = (; (k => (continuous(String(k)) ? as_float(v) : v) for (k, v) in pairs(values))...)
    model = Base.invokelatest(JuliaBUGS.initialize!, model, values)
    return finite_start(model, Set(String.(keys(values))))
end

# Published initial values rarely cover every parameter, and the rest come from prior
# draws, which under vague priors put Magnesium's start at -Inf every time. A start that
# is not finite has those uncovered parameters redrawn uniformly on (-2, 2) in
# unconstrained space, as Stan starts, keeping the given values.
function finite_start(model, given; attempts = 50)
    model.transformed || return model
    LDP = JuliaBUGS.LogDensityProblems
    x = Base.invokelatest(JuliaBUGS.getparams, model)
    isfinite(Base.invokelatest(LDP.logdensity, model, x)) && return model
    vars = model.evaluation_mode isa JuliaBUGS.UseAutoMarginalization ?
        model.marginalization_cache.continuous_model_parameters :
        Base.invokelatest(JuliaBUGS.model_parameters, model)
    rng = StableRNG(1)
    for _ in 1:attempts
        z = copy(x)
        pos = 1
        for vn in vars
            len = model.transformed_var_lengths[vn]
            String(JuliaBUGS.AbstractPPL.getsym(vn)) in given ||
                (z[pos:(pos + len - 1)] .= 4 .* rand(rng, len) .- 2)
            pos += len
        end
        isfinite(Base.invokelatest(LDP.logdensity, model, z)) &&
            return Base.invokelatest(JuliaBUGS.initialize!, model, z)
    end
    return model
end

# With no evaluation mode chosen, a gradient sampler gets the discrete finite
# latents summed out of the log density, since it cannot move them itself. A model
# that is discrete throughout has nothing left for it to sample.
function marginalize_if_discrete(base)
    base.evaluation_mode isa JuliaBUGS.UseGraph || return base
    marginalized = set_bugs_mode(base, "marginalized")
    cache = marginalized.marginalization_cache
    (cache === nothing || cache.n_discrete_finite == 0) && return base
    Base.invokelatest(JuliaBUGS.LogDensityProblems.dimension, marginalized) == 0 && error(
        "every parameter of this model is discrete, which a gradient sampler cannot move; use the MH sampler",
    )
    return marginalized
end

# An environment-based sampler starts from the model's evaluation environment and
# accepts on `logp_proposed - logp_current`, which is NaN when both are -Inf: from
# an impossible starting point the chain can never move. Say so, with the fix,
# rather than return draws that never left the start.
function check_bugs_start(model, sampler)
    logp = try
        last(Base.invokelatest(JuliaBUGS.AbstractPPL.evaluate!!, model))
    catch
        -Inf
    end
    isfinite(logp) && return model
    detail = haskey(sampler, "initial_params") ?
        "the given initial_params have zero probability under the model" :
        "the model's default starting values have zero probability under the data; " *
        "set [sampler.initial_params] to a state the data allows"
    return error("$(get(sampler, "algorithm", "MH")) cannot start: $detail")
end

# Applies the request's options to a compiled model: the spec's evaluation mode
# over whatever the model file chose, the initial values, and the AD backend. The
# gradient wrapper holds a prepared gradient over one base model, so it is rebuilt
# whenever the base changes.
function prepare_bugs_model(model, sampler, mode_name)
    base = base_bugs(model)
    if get(sampler, "algorithm", "NUTS") in ENV_BASED_BUGS_SAMPLERS
        # Marginalizing would sum out the very latents these samplers propose, so
        # they always run against the plain model under graph evaluation.
        base = initialize_bugs_model(set_bugs_mode(base, "graph"), sampler)
        return check_bugs_start(base, sampler)
    end
    base = mode_name === nothing ? marginalize_if_discrete(base) : set_bugs_mode(base, mode_name)
    # A derivative-free sampler wants the plain model: preparing a gradient it
    # never calls costs a compile, which for Mooncake runs into minutes.
    get(sampler, "algorithm", "NUTS") == "Slice" && return initialize_bugs_model(base, sampler)
    if !haskey(sampler, "adtype") && !(model isa JuliaBUGS.BUGSModelWithGradient) &&
       mode_name === nothing
        checked = checked_gradient(base, sampler)
        checked === nothing || return checked
    end
    adtype = haskey(sampler, "adtype") ? build_adtype(sampler["adtype"]) :
        model isa JuliaBUGS.BUGSModelWithGradient ? model.adtype :
        Turing.ADTypes.AutoForwardDiff()
    base = initialize_bugs_model(base, sampler)
    return Base.invokelatest(JuliaBUGS.BUGSModelWithGradient, base, adtype)
end

# With neither an evaluation mode nor an AD backend chosen, each candidate gradient is
# tried fastest first, and the first whose gradient at the starting point matches central
# differences of the same function is used. On the BUGS examples the generated log
# density under Mooncake takes 10 to 740 times less per gradient than ForwardDiff on the
# graph, and on marginalized models ForwardDiff is the faster by 13 to 18 times.
# Neither is right everywhere: ForwardDiff's Poisson derivative at rate zero is NaN
# (Leuk, Hearts) and Mooncake's Birats gradient is 6% off. Returns nothing when no
# candidate passes, and the model is then fitted as before.
function checked_gradient(base, sampler)
    forwarddiff = Turing.ADTypes.AutoForwardDiff()
    mooncake = Turing.ADTypes.AutoMooncake(; config = nothing)
    candidates = if base.evaluation_mode isa JuliaBUGS.UseGraph
        (("generated", mooncake),)
    elseif base.evaluation_mode isa JuliaBUGS.UseAutoMarginalization
        ((nothing, forwarddiff), (nothing, mooncake))
    else
        ()
    end
    for (mode, adtype) in candidates
        try
            # The generated function writes into the evaluation environment's arrays,
            # so each attempt gets its own copy and a failed one leaves `base` unchanged.
            candidate = deepcopy(base)
            if mode !== nothing
                candidate = set_bugs_mode(candidate, mode)
                candidate.evaluation_mode isa JuliaBUGS.UseGeneratedLogDensityFunction || continue
            end
            candidate = initialize_bugs_model(candidate, sampler)
            wrapped = Base.invokelatest(JuliaBUGS.BUGSModelWithGradient, candidate, adtype)
            x = Base.invokelatest(JuliaBUGS.getparams, candidate)
            gradient_matches_differences(wrapped, x) && return wrapped
        catch
        end
    end
    return nothing
end

function gradient_matches_differences(wrapped, x; rtol = 1e-4)
    LDP = JuliaBUGS.LogDensityProblems
    ld, grad = Base.invokelatest(LDP.logdensity_and_gradient, wrapped, x)
    (isfinite(ld) && all(isfinite, grad)) || return false
    f(z) = Base.invokelatest(LDP.logdensity, wrapped, z)
    diffs = similar(x)
    for i in eachindex(x)
        h = 1e-6 * max(1.0, abs(x[i]))
        step = zero(x)
        step[i] = h
        diffs[i] = (f(x .+ step) - f(x .- step)) / 2h
    end
    all(isfinite, diffs) || return false
    return sqrt(sum(abs2, grad .- diffs)) <= rtol * max(sqrt(sum(abs2, diffs)), 1.0)
end

# AdvancedHMC starts from a fresh draw unless handed a starting vector, so an
# initialized model's values reach a gradient sampler through this. The
# environment-based samplers start from the model's own environment, which
# `initialize!` has already set.
function bugs_initial_params(model, sampler)
    haskey(sampler, "initial_params") || return nothing
    get(sampler, "algorithm", "NUTS") in ENV_BASED_BUGS_SAMPLERS && return nothing
    return Base.invokelatest(JuliaBUGS.getparams, base_bugs(model))
end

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

# One block per parameter, each with the kernel its own support calls for. The
# convenience `Gibbs(model, sampler)` gives every block the same one.
function bugs_single_site_mh(model)
    node_types = bugs_node_types(model)
    pairs = [
        vn => bugs_mh_kernel(model, [vn], node_types) for
        vn in JuliaBUGS.model_parameters(model)
    ]
    return JuliaBUGS.Gibbs(model, JuliaBUGS.OrderedDict(pairs))
end

bugs_varname(name) = eval(:(Turing.@varname($(Meta.parse(name)))))

# One spec block becomes one entry of JuliaBUGS's sampler map, keyed by the
# block's variables together; gradient blocks must carry their AD backend as a
# tuple. JuliaBUGS checks that the map covers every parameter exactly once.
function build_bugs_gibbs(sampler, model)
    adtype = build_adtype(get(sampler, "adtype", "forwarddiff"))
    node_types = bugs_node_types(model)
    pairs = map(sampler["blocks"]) do block
        vars = [bugs_varname(v) for v in block["variables"]]
        key = length(vars) == 1 ? vars[1] : vars
        algorithm = get(block, "algorithm", "NUTS")
        component = algorithm == "MH" ? bugs_mh_kernel(model, vars, node_types) :
            algorithm == "Slice" ? bugs_slice_sampler(block) :
            (bugs_hmc_sampler(block), adtype)
        key => component
    end
    return JuliaBUGS.Gibbs(model, JuliaBUGS.OrderedDict(pairs))
end

# Unlike the Turing path this needs the model: JuliaBUGS's Gibbs validates its
# sampler map against the model's parameters as it is constructed.
function build_bugs_sampler(sampler, model)
    hmc = bugs_hmc_sampler(sampler)
    hmc === nothing || return hmc
    algorithm = get(sampler, "algorithm", "NUTS")
    algorithm == "Slice" && return bugs_slice_sampler(sampler)
    # Single-site Metropolis over every parameter: the WinBUGS-shaped sampler, and
    # the route to discrete latents that marginalization declines.
    algorithm == "MH" && return bugs_single_site_mh(model)
    algorithm == "Gibbs" && return build_bugs_gibbs(sampler, model)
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

# JuliaBUGS pointwise log-likelihood: restore each posterior draw into the
# evaluation environment, recompute the deterministic nodes in topological
# order, and record logpdf per observed node. Every unobserved stochastic node
# must be covered by the posterior columns, or log p(y | theta) would not be a
# function of the draw.
function loglik_bugs(model, posterior)
    model = base_bugs(model)
    APPL = JuliaBUGS.AbstractPPL
    gd = model.graph_evaluation_data

    sz = posterior["size"]
    nIter, nCols, nChains = Int(sz[1]), Int(sz[2]), Int(sz[3])
    flat = posterior["value_flat"]
    col = Dict(n => i for (i, n) in enumerate(posterior["parameters"]))
    posterior_names = Set(posterior["name_map"]["parameters"])
    cell(i, p, c) = begin
        v = flat[i + (p - 1) * nIter + (c - 1) * nIter * nCols]
        v === nothing ? NaN : Float64(v)
    end

    restore = Tuple{APPL.VarName,Int}[]
    for vn in JuliaBUGS.model_parameters(model)
        leaves = collect(APPL.varname_leaves(vn, APPL.getvalue(model.evaluation_env, vn)))
        found = count(l -> string(l) in posterior_names, leaves)
        found == length(leaves) ||
            error("the posterior samples do not cover $(vn); were they produced by fitting this spec?")
        append!(restore, [(l, col[string(l)]) for l in leaves])
    end
    observed = [
        (vn, i) for (i, vn) in enumerate(gd.sorted_nodes) if
        gd.is_stochastic_vals[i] && gd.is_observed_vals[i]
    ]
    isempty(observed) && error("the model has no observed variables to compute a log-likelihood for")

    pnames = string.(first.(observed))
    n = length(pnames)
    flat_out = Vector{Union{Float64,Nothing}}(undef, nIter * n * nChains)
    for c in 1:nChains, i in 1:nIter
        env = model.evaluation_env
        for (leaf, p) in restore
            env = JuliaBUGS.BangBang.setindex!!(env, cell(i, p, c), leaf)
        end
        for (k, node) in enumerate(gd.sorted_nodes)
            if !gd.is_stochastic_vals[k]
                env = JuliaBUGS.BangBang.setindex!!(
                    env, gd.node_function_vals[k](env, gd.loop_vars_vals[k]), node,
                )
            end
        end
        for (k, (vn, idx)) in enumerate(observed)
            dist = gd.node_function_vals[idx](env, gd.loop_vars_vals[idx])
            v = logpdf(dist, APPL.getvalue(env, vn))
            flat_out[i + (k - 1) * nIter + (c - 1) * nIter * n] = isfinite(v) ? Float64(v) : nothing
        end
    end
    return Dict(
        "size" => [nIter, n, nChains],
        "value_flat" => flat_out,
        "parameters" => pnames,
        "name_map" => Dict("parameters" => pnames, "internals" => String[]),
    )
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
        params = FlexiChains.parameters_at(posterior; iter, chain)
        vi = DP.setacc!!(DP.VarInfo(), ObservedSites(Pair{String,Any}[]))
        _, vi = DP.init!!(model, vi, DP.InitFromParams(params, nothing), DP.UnlinkAll())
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

function observed_bugs(model)
    model = base_bugs(model)
    gd = model.graph_evaluation_data
    APPL = JuliaBUGS.AbstractPPL
    values = Pair{String,Any}[
        string(vn) => APPL.getvalue(model.evaluation_env, vn) for (i, vn) in enumerate(gd.sorted_nodes)
        if gd.is_stochastic_vals[i] && gd.is_observed_vals[i]
    ]
    return Dict("schema_version" => 1, "terms" => observed_terms(values))
end

# JuliaBUGS posterior prediction: condition the (target-blanked) model on the
# posterior parameter columns, then evaluate!! ancestral-samples the remaining
# latents once per posterior draw. No sampler or gradient runs.
function predict_bugs(model, posterior, targets, rng)
    model = base_bugs(model)
    APPL = JuliaBUGS.AbstractPPL
    target_syms = Set(Symbol.(targets))
    is_target(vn) = APPL.getsym(vn) in target_syms

    sz = posterior["size"]
    nIter, nCols, nChains = Int(sz[1]), Int(sz[2]), Int(sz[3])
    flat = posterior["value_flat"]
    col = Dict(n => i for (i, n) in enumerate(posterior["parameters"]))
    posterior_names = Set(posterior["name_map"]["parameters"])
    cell(i, p, c) = begin
        v = flat[i + (p - 1) * nIter + (c - 1) * nIter * nCols]
        v === nothing ? NaN : Float64(v)
    end

    # Nodes fully covered by posterior columns are conditioned; anything
    # uncovered stays latent and is forward-sampled, like Turing.predict.
    gd = model.graph_evaluation_data
    conditioned = APPL.VarName[]
    restore = Tuple{APPL.VarName,Int}[]
    for (i, vn) in enumerate(gd.sorted_nodes)
        (gd.is_stochastic_vals[i] && !gd.is_observed_vals[i] && !is_target(vn)) || continue
        leaves = collect(APPL.varname_leaves(vn, APPL.getvalue(model.evaluation_env, vn)))
        found = count(l -> string(l) in posterior_names, leaves)
        if found == length(leaves)
            push!(conditioned, vn)
            append!(restore, [(l, col[string(l)]) for l in leaves])
        elseif found > 0
            error("the posterior samples cover $(vn) only partially; refit before predicting")
        end
    end
    isempty(conditioned) &&
        error("the posterior samples share no parameters with the model; were they produced by fitting this spec?")
    cond = APPL.condition(model, conditioned)

    any(is_target, cond.graph_evaluation_data.sorted_nodes) ||
        error("no variables predicted; check that [predict].targets name model variables")

    out_leaves = APPL.VarName[]
    arr = Array{Float64,3}(undef, 0, 0, 0)
    for c in 1:nChains, i in 1:nIter
        env = cond.evaluation_env
        for (leaf, p) in restore
            env = JuliaBUGS.BangBang.setindex!!(env, cell(i, p, c), leaf)
        end
        cond = JuliaBUGS.BangBang.setproperty!!(cond, :evaluation_env, env)
        drawn, _ = APPL.evaluate!!(rng, cond)
        if isempty(out_leaves)
            out_leaves = [
                l for vn in cond.graph_evaluation_data.sorted_nodes if is_target(vn)
                for l in APPL.varname_leaves(vn, APPL.getvalue(drawn, vn))
            ]
            arr = Array{Float64,3}(undef, nIter, length(out_leaves), nChains)
        end
        for (k, leaf) in enumerate(out_leaves)
            arr[i, k, c] = Float64(APPL.getvalue(drawn, leaf))
        end
    end

    pnames = string.(out_leaves)
    n = length(pnames)
    flat_out = Vector{Union{Float64,Nothing}}(undef, nIter * n * nChains)
    for c in 1:nChains, p in 1:n, i in 1:nIter
        v = arr[i, p, c]
        flat_out[i + (p - 1) * nIter + (c - 1) * nIter * n] = isfinite(v) ? v : nothing
    end
    return Dict(
        "size" => [nIter, n, nChains],
        "value_flat" => flat_out,
        "parameters" => pnames,
        "name_map" => Dict("parameters" => pnames, "internals" => String[]),
    )
end

function provenance()
    packages = Dict{String,String}()
    for (_, info) in Pkg.dependencies()
        if info.name in
           ("Turing", "FlexiChains", "DynamicPPL", "AbstractMCMC", "JuliaBUGS", "AdvancedHMC", "SliceSampling", "ForwardDiff", "Mooncake", "ADTypes") &&
           info.version !== nothing
            packages[info.name] = string(info.version)
        end
    end
    manifest = joinpath(dirname(Base.active_project()), "Manifest.toml")
    return Dict(
        "julia_version" => string(VERSION),
        "packages" => packages,
        "manifest_sha256" => isfile(manifest) ? bytes2hex(sha256(read(manifest))) : "",
    )
end

# Resolve the model entry function: use the requested name, falling back to the
# conventional build_model. This lets a request leave the entry implicit, or name a
# custom entry that a given model file does not define (then build_model is used).
# Load the user's model file into a throwaway module. Isolation keeps repeated
# requests in the persistent worker from colliding on names (e.g. two models each
# defining `const model_def`), and confines the model's globals to their own scope.
# Compiling draws every parameter it is not given from its prior, and a draw from a
# vague prior such as dgamma(0.001, 0.001) can underflow into a Weibull scale of zero
# or a Poisson rate of NaN before sampling starts. An entry that takes the starting
# values as a second argument gets them at compile time.
function build_bugs_model(entry, data, sampler)
    haskey(sampler, "initial_params") && applicable(entry, data, (;)) || return entry(data)
    return entry(data, bugs_namedtuple(sampler["initial_params"]))
end

function load_model_module(path; checkpoint = false)
    mod = if checkpoint
        name = Symbol("MCMCJSModel_", bytes2hex(sha256(read(abspath(path))))[1:24])
        isdefined(Main, name) && error("checkpoint model module already loaded in this process")
        Core.eval(Main, :(module $name end))
        # Julia 1.12 requires this new binding to be read in its definition world.
        Base.invokelatest(getfield, Main, name)
    else
        Module(gensym(:UserModel))
    end
    if endswith(lowercase(path), ".bugs")
        # A bare BUGS program, parsed as the string form of `@bugs` parses it with
        # dotted names kept, and given the entry a Julia model file would define.
        model_def = JuliaBUGS.Parser._bugs_string_input(read(abspath(path), String), false)
        Core.eval(mod, :(using JuliaBUGS))
        Core.eval(mod, :(const model_def = $(Meta.quot(model_def))))
        Core.eval(
            mod, :(build_model(data, inits = (;)) = JuliaBUGS.compile(model_def, data, inits)),
        )
    else
        Base.include(mod, abspath(path))
    end
    return mod
end

function checkpoint_identity(request)
    project = Base.active_project()
    manifest = joinpath(dirname(project), "Manifest.toml")
    backend = get(get(request, "backend", Dict()), "id", "turing")
    # Keep Turing's format 2 identity unchanged so earlier checkpoints still restore.
    identity = Dict(
        "format" => backend == "juliabugs" ? 3 : 2,
        "julia_version" => string(VERSION),
        "checkpoint_scope_sha256" => request["checkpoint_scope_sha256"],
        "model_sha256" => bytes2hex(sha256(read(abspath(request["model"]["file"])))),
        "model_entry" => get(request["model"], "entry", nothing),
        "data_sha256" => request["data_sha256"],
        "project_sha256" => bytes2hex(sha256(read(project))),
        "manifest_sha256" => bytes2hex(sha256(read(manifest))),
        "sampler_config" => Dict(
            k => v for (k, v) in request["sampler"] if !(k in ("draws", "chains", "parallel"))
        ),
        "seed" => Int(request["seed"]),
    )
    if backend == "juliabugs"
        identity["backend"] = backend
        identity["evaluation_mode"] = get(request["model"], "evaluation_mode", nothing)
        identity["monitor"] = get(request["model"], "monitor", nothing)
    end
    return identity
end

function read_checkpoint(request, identity)
    path = request["resume_from"]
    expected = get(request, "resume_sha256", nothing)
    expected isa AbstractString || error("resume_sha256 is required to verify a checkpoint")
    bytes = read(path)
    bytes2hex(sha256(bytes)) == expected || error("checkpoint SHA-256 does not match")
    saved = Serialization.deserialize(IOBuffer(bytes))
    for (key, value) in identity
        get(saved, key, nothing) == value || error("checkpoint $key does not match this fit")
    end
    if get(saved, "phase", nothing) == "warmup"
        backend = get(get(request, "backend", Dict()), "id", "turing")
        backend == "turing" || error("warmup checkpoint requires Turing")
        count = Int(get(request["sampler"], "warmup", 1000))
        0 < get(saved, "warmup_iteration", 0) <= count ||
            error("checkpoint has no valid warmup state")
        get(saved, "iteration", -1) == 0 || error("warmup checkpoint has draws")
    else
        get(saved, "iteration", 0) > 0 || error("checkpoint has no completed draws")
    end
    get(saved, "chain", -1) >= 0 || error("checkpoint has no chain identity")
    get(saved, "next_seq", -1) >= 0 || error("checkpoint has no batch sequence")
    return saved
end

function checkpoint_writer(dir, identity; offset = 0, chain_base = 0, phase = "sampling")
    mkpath(dir)
    return function (rng, state, chain, iteration, seq; extra = Dict())
        chain_id = chain + chain_base
        absolute_iteration = iteration + offset
        path = phase == "warmup" ?
            joinpath(dir, "chain-$(chain_id)-warmup-$(absolute_iteration).bin") :
            joinpath(dir, "chain-$(chain_id)-iteration-$(absolute_iteration).bin")
        isfile(path) && error("checkpoint already exists: $path")
        tmp = tempname(dir)
        saved = merge(
            identity,
            Dict(
                "chain" => chain_id,
                "iteration" => phase == "warmup" ? 0 : absolute_iteration,
                "next_seq" => phase == "warmup" ? 0 : seq + 1,
                "rng" => deepcopy(rng), "state" => state,
            ),
            phase == "warmup" ? Dict("phase" => phase, "warmup_iteration" => absolute_iteration) : Dict(),
            extra,
        )
        try
            Serialization.serialize(tmp, saved)
            digest = bytes2hex(sha256(read(tmp)))
            mv(tmp, path)
            return Dict("path" => path, "sha256" => digest)
        finally
            isfile(tmp) && rm(tmp)
        end
    end
end

function resolve_entry(mod, requested)
    for name in (requested, "build_model")
        name === nothing && continue
        sym = Symbol(name)
        # The model was just include'd, so its bindings live in a newer world than
        # this frame; resolve them in the latest world to avoid a Julia 1.12
        # world-age warning on the access.
        Base.invokelatest(isdefined, mod, sym) && return Base.invokelatest(getfield, mod, sym)
    end
    error("model file defines no entry function (looked for $(requested) and build_model)")
end

# Runs one request end to end. Returns {"ok": true, "provenance": ...} or
# {"ok": false, "error": ..., "stage": ...}; never throws.
function handle_request(request)
    out = request["out"]
    mode = get(request, "mode", "fit")
    backend = get(get(request, "backend", Dict()), "id", "turing")
    stage = "compile"
    try
        checkpointing = haskey(request, "checkpoint_dir") || haskey(request, "resume_from")
        chain_selection = get(request, "chain_selection", nothing)
        if checkpointing
            sampler = request["sampler"]
            mode == "fit" && backend in ("turing", "juliabugs") &&
                get(sampler, "algorithm", "NUTS") == "NUTS" ||
                error("checkpoints currently support Turing and JuliaBUGS NUTS fits only")
            get(sampler, "parallel", "serial") != "distributed" ||
                error("distributed sampling cannot write checkpoints")
            Int(get(sampler, "thin", 1)) == 1 || error("checkpoint fits require thin = 1")
            if haskey(request, "resume_from")
                Int(get(sampler, "chains", 1)) == 1 ||
                    error("resume one chain at a time")
            end
        end
        if chain_selection !== nothing
            mode == "fit" && backend in ("turing", "juliabugs") && haskey(request, "checkpoint_dir") &&
                !haskey(request, "resume_from") && Int(get(request["sampler"], "chains", 1)) == 1 ||
                error("chain selection requires one checkpointed NUTS fit")
            index = Int(chain_selection["index"])
            count = Int(chain_selection["count"])
            count > 0 && 0 <= index < count || error("invalid chain selection")
            chain_selection = Dict("index" => index, "count" => count)
        end
        Random.seed!(Int(request["seed"]))
        rng = StableRNG(Int(request["seed"]))
        modelmod = load_model_module(request["model"]["file"]; checkpoint = checkpointing)
        entry = resolve_entry(modelmod, get(request["model"], "entry", nothing))

        wire = if mode == "observed"
            if backend == "juliabugs"
                model = Base.invokelatest(entry, bugs_namedtuple(request["data"]))
                stage = "observed"
                Base.invokelatest(observed_bugs, model)
            else
                data = ModelData(to_namedtuple(request["data"]))
                model = Base.invokelatest(entry, data)
                model = Base.invokelatest(condition_on_data, model, data)
                stage = "load_samples"
                chn = wire_to_vnchain(JSON.parsefile(request["samples"]), String[])
                stage = "observed"
                Base.invokelatest(observed_turing, model, chn)
            end
        elseif mode == "loglik"
            if backend == "juliabugs"
                model = Base.invokelatest(entry, bugs_namedtuple(request["data"]))
                stage = "load_samples"
                posterior = JSON.parsefile(request["samples"])
                stage = "loglik"
                Base.invokelatest(loglik_bugs, model, posterior)
            else
                data = ModelData(to_namedtuple(request["data"]))
                model = Base.invokelatest(entry, data)
                model = Base.invokelatest(condition_on_data, model, data)
                stage = "load_samples"
                chn = wire_to_vnchain(JSON.parsefile(request["samples"]), String[])
                stage = "loglik"
                pll = Base.invokelatest(Turing.DynamicPPL.pointwise_loglikelihoods, model, chn)
                isempty(FlexiChains.parameters(pll)) &&
                    error("the model has no observed variables to compute a log-likelihood for")
                vnchain_to_wire(pll)
            end
        elseif mode == "predict"
            if backend == "juliabugs"
                model = Base.invokelatest(entry, bugs_namedtuple(request["data"]))
                stage = "load_samples"
                posterior = JSON.parsefile(request["samples"])
                stage = "predict"
                Base.invokelatest(predict_bugs, model, posterior, request["predict"]["targets"], rng)
            else
                model = Base.invokelatest(entry, ModelData(to_namedtuple(request["data"])))
                stage = "load_samples"
                rchn = wire_to_vnchain(JSON.parsefile(request["samples"]), request["predict"]["targets"])
                stage = "predict"
                pp = Base.invokelatest(predict, rng, model, rchn; include_all = false)
                isempty(FlexiChains.parameters(pp)) &&
                    error("no variables predicted; check that [predict].targets name unconditioned outcomes")
                vnchain_to_wire(pp)
            end
        else
            data = backend == "juliabugs" ? bugs_namedtuple(request["data"]) : ModelData(to_namedtuple(request["data"]))
            parallel = get(request["sampler"], "parallel", "serial")
            chains = Int(get(request["sampler"], "chains", 4))
            if parallel == "distributed" && backend != "juliabugs"
                # Every process needs the model's definitions under the same
                # names; the module-per-request isolation gives way to Main.
                stage = "distribute"
                Base.invokelatest(setup_distributed, chains, request["model"]["file"])
                modelmod = Main
                entry = resolve_entry(Main, get(request["model"], "entry", nothing))
            end
            sampler_conf = apply_model_defaults(request["sampler"], modelmod)
            draws = Int(request["sampler"]["draws"])
            stage = "sample"
            if backend == "juliabugs"
                stage = "compile"
                model = Base.invokelatest(build_bugs_model, entry, data, sampler_conf)
                stage = "sample"
                chn = if get(sampler_conf, "algorithm", "NUTS") == "Prior"
                    Base.invokelatest(sample_bugs_prior, model, draws, chains, rng)
                else
                    model = Base.invokelatest(
                        prepare_bugs_model, model, sampler_conf,
                        get(request["model"], "evaluation_mode", nothing),
                    )
                    sampler = Base.invokelatest(build_bugs_sampler, sampler_conf, model)
                    warmup = Int(get(sampler_conf, "warmup", 1000))
                    threads = parallel == "threads"
                    identity = checkpointing ? checkpoint_identity(request) : nothing
                    resumed = haskey(request, "resume_from") ?
                        Base.invokelatest(read_checkpoint, request, identity) : nothing
                    checkpoint = haskey(request, "checkpoint_dir") ?
                        checkpoint_writer(
                            request["checkpoint_dir"], identity;
                            offset = resumed === nothing ? 0 : resumed["iteration"],
                            chain_base = resumed !== nothing ? resumed["chain"] :
                                chain_selection === nothing ? 0 : chain_selection["index"],
                        ) : nothing
                    # Reconstruction reads the plain BUGSModel; a gradient sampler runs wrapped.
                    cb = (get(request, "stream_draws", false) || checkpoint !== nothing) ?
                        bugs_draw_streamer(
                            base_bugs(model), sampler, draws,
                            Int(get(request, "draw_batch_size", 25)), chains;
                            keep = bugs_column_filter(request, model),
                            report_progress = threads, checkpoint, resume = resumed,
                            chain_base = resumed !== nothing ? resumed["chain"] :
                                chain_selection === nothing ? 0 : chain_selection["index"],
                        ) : nothing
                    Base.invokelatest(
                        sample_bugs, model, sampler, warmup, draws, chains, rng;
                        callback = cb, thin = Int(get(request["sampler"], "thin", 1)), threads,
                        resume = resumed, chain_selection,
                        initial_params = Base.invokelatest(
                            bugs_initial_params, model, sampler_conf,
                        ),
                    )
                end
                vnchain_to_wire(chn; keep = bugs_column_filter(request, model))
            else
                sampler, warmup = build_sampler(sampler_conf, modelmod)
                identity = checkpointing ? checkpoint_identity(request) : nothing
                # Deserialization reads the model module and its new function bindings.
                resumed = haskey(request, "resume_from") ?
                    Base.invokelatest(read_checkpoint, request, identity) : nothing
                checkpoint = haskey(request, "checkpoint_dir") ?
                    checkpoint_writer(
                        request["checkpoint_dir"], identity;
                        offset = resumed === nothing ? 0 : resumed["iteration"],
                        chain_base = resumed !== nothing ? resumed["chain"] :
                            chain_selection === nothing ? 0 : chain_selection["index"],
                    ) : nothing
                warmup_offset = resumed !== nothing && get(resumed, "phase", nothing) == "warmup" ?
                    resumed["warmup_iteration"] : 0
                visible_warmup = if resumed === nothing
                    checkpoint === nothing ? 0 : warmup
                elseif warmup_offset > 0
                    warmup - warmup_offset
                else
                    0
                end
                warmup_checkpoint = checkpoint !== nothing && visible_warmup > 0 ?
                    checkpoint_writer(
                        request["checkpoint_dir"], identity;
                        chain_base = resumed !== nothing ? resumed["chain"] :
                            chain_selection === nothing ? 0 : chain_selection["index"],
                        offset = warmup_offset,
                        phase = "warmup",
                    ) : nothing
                cb = (get(request, "stream_draws", false) || checkpoint !== nothing) && parallel != "distributed" ?
                    draw_streamer(
                        draws, Int(get(request, "draw_batch_size", 25)), chains;
                        report_progress = parallel == "threads", checkpoint,
                        chain_base = resumed !== nothing ? resumed["chain"] :
                            chain_selection === nothing ? 0 : chain_selection["index"],
                        iteration_offset = resumed === nothing ? 0 : resumed["iteration"],
                        seq_offset = resumed === nothing ? 0 : resumed["next_seq"],
                        warmup = visible_warmup, warmup_offset, total_warmup = warmup,
                        warmup_checkpoint,
                    ) : nothing
                extra = sampling_kwargs(request["sampler"], warmup, chains)
                if resumed !== nothing
                    extra = (; (k => v for (k, v) in pairs(extra) if k != :initial_params)...)
                end
                Base.invokelatest(check_data_use, entry, data)
                chn = Base.invokelatest(
                    build_and_sample, entry, data, sampler, draws, chains, rng;
                    callback = cb, extra, parallel, resume = resumed, chain_selection,
                    visible_warmup, total_warmup = warmup,
                )
                vnchain_to_wire(chn; drop_initial = visible_warmup)
            end
        end

        stage = "write"
        tmp = out * ".tmp"
        open(tmp, "w") do io
            JSON.print(io, wire)
        end
        mv(tmp, out; force = true)

        return Dict("ok" => true, "provenance" => provenance())
    catch err
        return Dict("ok" => false, "error" => sprint(showerror, err), "stage" => stage)
    end
end
