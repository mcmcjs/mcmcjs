# Progress and draw lines sent to the caller as JSON, one object per line.

# AbstractMCMC reports sampling progress through ProgressLogging (reachable via
# Turing's dependency, no extra package in the managed env).
const ProgressLogging = Turing.AbstractMCMC.ProgressLogging

# Where progress JSON lines go: the driver leaves this on stderr; the worker
# points it at the client socket for the duration of a request.
const PROGRESS_IO = Ref{IO}(stderr)
const PROGRESS_IO_LOCK = ReentrantLock()

# The `seq` of every draw batch sent, by chain. The result carries them, so the caller can
# tell when one did not arrive.
const SENT_BATCHES = Dict{Int,Vector{Int}}()

# Set in the task of each chain that `handle_chains` runs. Such a chain samples on its
# own, so its progress would otherwise say "chain 1 of 1".
const CHAIN_LABEL = :mcmcjs_chain_label

function emit_wire(payload)
    label = get(task_local_storage(), CHAIN_LABEL, nothing)
    label === nothing || payload["mcmcjs"] != "progress" || (payload = merge(payload, label))
    line = JSON.json(payload)
    lock(PROGRESS_IO_LOCK) do
        # One write, so text that the model prints from another thread cannot split it.
        print(PROGRESS_IO[], line * "\n")
        flush(PROGRESS_IO[])
        if payload["mcmcjs"] == "draws"
            push!(get!(Vector{Int}, SENT_BATCHES, payload["chain"]), payload["seq"])
        end
    end
end

# Translates ProgressLogging records into one JSON line per update
# ({"mcmcjs":"progress",...}). The TypeScript side filters these out of the
# failure protocol's stderr buffer. Info-and-above records pass through to a
# plain console logger; Debug records (AdvancedHMC step-size search) are dropped.
# DynamicPPL's ignored-data warnings are collected so the result can carry them.
struct JSONProgressLogger <: Logging.AbstractLogger
    fallback::Logging.AbstractLogger
    last::Dict{Int,Float64}
    lock::ReentrantLock
    warnings::Vector{String}
end
JSONProgressLogger(warnings = String[]) =
    JSONProgressLogger(Logging.ConsoleLogger(stderr, Logging.Info), Dict{Int,Float64}(), ReentrantLock(), warnings)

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

# DynamicPPL's check that a sampled variable does not overwrite a model input.
# Absent when a spec pins a version older than 0.42.12.
const PROVENANCE_EXT = Base.get_extension(Turing.DynamicPPL, :DynamicPPLInputProvenanceExt)

# DynamicPPL warns once per element (`y[1]`, `y[2]`, ...); name the variable once.
function ignored_data_warning(message)
    m = match(r"^Variable (.+?) has a value derived", message)
    m === nothing && return message
    name = replace(m.captures[1], r"\[.*" => "")
    return "the model samples $name, so the data values already stored in $name are ignored. " *
        "To observe them, use the same name for the data and the variable left of ~, " *
        "or pass the data as a model argument."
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
    if PROVENANCE_EXT !== nothing && _module === PROVENANCE_EXT
        warning = ignored_data_warning(string(message))
        warning in logger.warnings || push!(logger.warnings, warning)
        return
    end
    Logging.handle_message(logger.fallback, level, message, _module, group, id, file, line; kwargs...)
end
