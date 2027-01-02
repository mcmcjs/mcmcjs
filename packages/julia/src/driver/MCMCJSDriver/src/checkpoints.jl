# Sampler state saved during a fit, and read back to resume it.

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

# Compare what the checkpoint was written for with this fit. `written` also lists package
# versions, except in older checkpoints.
function check_identity(written, identity)
    for key in sort!(collect(keys(identity)))
        get(written, key, nothing) == identity[key] && continue
        packages = get(written, "packages", Dict())
        changed = [
            "$name $(packages[name]) instead of $version" for
            (name, version) in sort!(collect(provenance()["packages"])) if
            get(packages, name, version) != version
        ]
        error(
            "checkpoint $key does not match this fit",
            isempty(changed) ? "" : ". It was written with $(join(changed, ", "))",
        )
    end
end

function read_checkpoint(request, identity)
    path = request["resume_from"]
    expected = get(request, "resume_sha256", nothing)
    expected isa AbstractString || error("resume_sha256 is required to verify a checkpoint")
    bytes = read(path)
    bytes2hex(sha256(bytes)) == expected || error("checkpoint SHA-256 does not match")
    io = IOBuffer(bytes)
    saved = try
        Serialization.deserialize(io)
    catch err
        error(
            "checkpoint cannot be read ($(nameof(typeof(err)))). ",
            "It was probably written with other package versions",
        )
    end
    if saved isa String
        # Other package versions may fail to read the state, so the identity comes first.
        check_identity(JSON.parse(saved), identity)
        saved = Serialization.deserialize(io)
    else
        # Older checkpoints hold the identity and the state in one value.
        check_identity(saved, identity)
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

# Turing's HMC state holds the log density with its compiled gradient. Julia cannot
# save the gradient that Mooncake compiles, so a checkpoint leaves the log density out
# and resuming builds it again the way Turing's first step does.
saved_state(state) = state
function saved_state(state::Turing.Inference.HMCState)
    kept = filter(f -> !(f in (:hamiltonian, :ldf)), fieldnames(typeof(state)))
    return (; metric = state.hamiltonian.metric, (f => getfield(state, f) for f in kept)...)
end

restored_state(saved, _model, _sampler) = saved
function restored_state(saved::NamedTuple, model, sampler)
    DP = Turing.DynamicPPL
    ldf = DP.LogDensityFunction(
        model, DP.getlogjoint_internal, DP.LinkAll(); adtype = sampler.adtype,
    )
    hamiltonian = AdvancedHMC.Hamiltonian(
        saved.metric,
        Base.Fix1(DP.LogDensityProblems.logdensity, ldf),
        Base.Fix1(DP.LogDensityProblems.logdensity_and_gradient, ldf),
    )
    fields = merge(saved, (; hamiltonian, ldf))
    return Turing.Inference.HMCState((fields[f] for f in fieldnames(Turing.Inference.HMCState))...)
end

function checkpoint_writer(dir, identity; offset = 0, chain_base = 0, phase = "sampling")
    mkpath(dir)
    header = JSON.json(merge(identity, Dict("packages" => provenance()["packages"])))
    return function (rng, state, chain, iteration, seq; extra = Dict())
        chain_id = chain + chain_base
        absolute_iteration = iteration + offset
        path = phase == "warmup" ?
            joinpath(dir, "chain-$(chain_id)-warmup-$(absolute_iteration).bin") :
            joinpath(dir, "chain-$(chain_id)-iteration-$(absolute_iteration).bin")
        isfile(path) && error("checkpoint already exists: $path")
        tmp = tempname(dir)
        saved = merge(
            Dict{String,Any}(
                "chain" => chain_id,
                "iteration" => phase == "warmup" ? 0 : absolute_iteration,
                "next_seq" => phase == "warmup" ? 0 : seq + 1,
                "rng" => deepcopy(rng), "state" => saved_state(state),
            ),
            phase == "warmup" ? Dict("phase" => phase, "warmup_iteration" => absolute_iteration) : Dict(),
            extra,
        )
        try
            open(tmp, "w") do io
                Serialization.serialize(io, header)
                Serialization.serialize(io, saved)
            end
            digest = bytes2hex(sha256(read(tmp)))
            mv(tmp, path)
            return Dict("path" => path, "sha256" => digest)
        finally
            isfile(tmp) && rm(tmp)
        end
    end
end
