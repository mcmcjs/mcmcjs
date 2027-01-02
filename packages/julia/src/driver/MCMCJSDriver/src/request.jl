# Model loading and the handler that runs one request.

function provenance()
    packages = Dict{String,String}()
    # Pkg.dependencies() gives the same versions, but fails in a read-only depot.
    for (id, mod) in Base.loaded_modules
        if id.name in
           ("Turing", "FlexiChains", "DynamicPPL", "AbstractMCMC", "JuliaBUGS", "AdvancedHMC", "SliceSampling", "ForwardDiff", "Mooncake", "ADTypes")
            packages[id.name] = string(pkgversion(mod))
        end
    end
    manifest = joinpath(dirname(Base.active_project()), "Manifest.toml")
    return Dict(
        "julia_version" => string(VERSION),
        "packages" => packages,
        "manifest_sha256" => isfile(manifest) ? bytes2hex(sha256(read(manifest))) : "",
    )
end

# Load the user's model file into a throwaway module. Isolation keeps repeated
# requests in the persistent worker from colliding on names (e.g. two models each
# defining `const model_def`), and confines the model's globals to their own scope.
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

# Resolve the model entry function: use the requested name, falling back to the
# conventional build_model. This lets a request leave the entry implicit, or name a
# custom entry that a given model file does not define (then build_model is used).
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
# {"ok": false, "error": ..., "stage": ...}; never throws. `loaded` is the model file
# when it is already loaded, from `load_for_chains`. `before_sampling()` is called once
# the model is built and the checkpoint is read.
function handle_request(request; loaded = nothing, before_sampling = Returns(nothing))
    out = request["out"]
    mode = get(request, "mode", "fit")
    backend = get(get(request, "backend", Dict()), "id", "turing")
    stage = "compile"
    warnings = String[]
    # Chains that share this process each count their own batches.
    loaded === nothing && empty!(SENT_BATCHES)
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
        backend == "juliabugs" && require_juliabugs(v"0.15", "JuliaBUGS models need")
        Random.seed!(Int(request["seed"]))
        rng = StableRNG(Int(request["seed"]))
        modelmod = if loaded === nothing
            load_model_module(request["model"]["file"]; checkpoint = checkpointing)
        else
            copy!(Random.default_rng(), loaded.rng)
            loaded.mod
        end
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
                chn = Base.invokelatest(wire_to_vnchain, JSON.parsefile(request["samples"]), model)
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
                chn = Base.invokelatest(wire_to_vnchain, JSON.parsefile(request["samples"]), model)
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
                posterior = JSON.parsefile(request["samples"])
                targets = request["predict"]["targets"]
                is_target(n) = any(t -> n == t || startswith(n, t * "["), targets)
                given = Set(filter!(!is_target, posterior["name_map"]["parameters"]))
                rchn = Base.invokelatest(wire_to_vnchain, posterior, model)
                stage = "predict"
                pp = Base.invokelatest(predict, rng, model, rchn; include_all = false)
                pp = drop_given(pp, given)
                isempty(FlexiChains.parameters(pp)) &&
                    error("no variables predicted; check that [predict].targets name unconditioned outcomes")
                vnchain_to_wire(pp; keep = !in(given))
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
                    initial_params = Base.invokelatest(bugs_initial_params, model, sampler_conf)
                    before_sampling()
                    sampled = Base.invokelatest(
                        sample_bugs, model, sampler, warmup, draws, chains, rng;
                        callback = cb, thin = Int(get(request["sampler"], "thin", 1)), threads,
                        resume = resumed, chain_selection, initial_params,
                    )
                    if sampler isa JuliaBUGS.Gibbs
                        was_split(sampler) && push!(warnings, SPLIT_DISCRETE_WARNING)
                        stuck = Base.invokelatest(stuck_parameters_warning, model, sampled)
                        stuck === nothing || push!(warnings, stuck)
                    end
                    sampled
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
                chn = Base.invokelatest(
                    build_and_sample, entry, data, sampler, draws, chains, rng;
                    callback = cb, extra, parallel, resume = resumed, chain_selection,
                    visible_warmup, total_warmup = warmup, warnings, before_sampling,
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

        sent = lock(() -> deepcopy(SENT_BATCHES), PROGRESS_IO_LOCK)
        details = Dict("warnings" => warnings, "draw_batches" => sent)
        return Dict("ok" => true, "provenance" => merge(provenance(), details))
    catch err
        return Dict("ok" => false, "error" => sprint(showerror, err), "stage" => stage)
    end
end

# Load the model file once for several chains. The file may use the random numbers that
# the seed starts, so each chain continues from where loading left them.
function load_for_chains(request)
    Random.seed!(Int(request["seed"]))
    mod = load_model_module(request["model"]["file"]; checkpoint = true)
    return (; mod, rng = copy(Random.default_rng()))
end

# Whether code that holds `value` could change it in place. An `Expr`, such as the program
# that `@bugs` returns, is only read.
changeable(::Union{Type,Module,Symbol,AbstractString,Expr}) = false
function changeable(value)
    ismutable(value) && return true
    return any(1:nfields(value)) do i
        isdefined(value, i) && changeable(getfield(value, i))
    end
end

# The name of a global of the model file that its code could change, or nothing. It can
# name one that is only read, such as a table in an array. A variable without `const` counts
# only when `reassigns` says that the file has code that could give it another value.
function changeable_global(mod, reassigns)
    for name in names(mod; all = true)
        # Julia keeps the docstrings of a module in this constant.
        name === Base.Docs.META && continue
        # Declared, but given a value only later.
        isdefined(mod, name) || return string(name)
        value = getfield(mod, name)
        if value isa Module
            value !== mod && parentmodule(value) === mod || continue
            inner = changeable_global(value, reassigns)
            inner === nothing || return "$name.$inner"
        elseif changeable(value) ||
               (reassigns && !isconst(mod, name) && !(value isa Union{Function,Type}))
            return string(name)
        end
    end
    return nothing
end

mentions(found, ex) = found(ex)
mentions(found, ex::QuoteNode) = mentions(found, ex.value)
mentions(found, ex::Expr) = found(ex) || any(arg -> mentions(found, arg), ex.args)

# Besides the `global` keyword, these can give a global another value. An included file is
# not read, so it could hold any of them.
const REASSIGNING = (
    :setglobal!, :swapglobal!, :modifyglobal!, :replaceglobal!,
    :eval, Symbol("@eval"), :include, :include_string,
)

struct SharedGlobalsError <: Exception
    name::String
end
Base.showerror(io::IO, err::SharedGlobalsError) = print(
    io, "the chains cannot share one process, because the model file could change its global ",
    err.name, " while it runs",
)

function check_globals(mod, path)
    code = endswith(lowercase(path), ".bugs") ? nothing : Meta.parseall(read(path, String))
    name = Base.invokelatest(changeable_global, mod, mentions(in(REASSIGNING), code))
    name === nothing || throw(SharedGlobalsError("`$name`"))
    # Giving a function or type another value takes the keyword too.
    mentions(ex -> Meta.isexpr(ex, :global), code) && throw(SharedGlobalsError("variables"))
end

# The request of one chain: its own entry in `chains` over the fields they share.
function chain_request(request, entry)
    run = merge(Dict{String,Any}(request), Dict{String,Any}(entry))
    delete!(run, "chains")
    return run
end

# Runs several checkpointed chains of one fit in this process, so the model is loaded and
# compiled once. Every checkpoint is verified before any chain samples. After that, a
# chain that fails leaves the others running. Calls `report(chain, result)` as each chain
# ends, with the result of handle_request. Never throws.
function handle_chains(report, request)
    runs = [chain_request(request, entry) for entry in request["chains"]]
    chain = nothing
    loaded = try
        all(run -> haskey(run, "resume_from") || haskey(run, "chain_selection"), runs) ||
            error("each chain needs a checkpoint or a chain selection")
        loaded = load_for_chains(request)
        length(runs) > 1 && check_globals(loaded.mod, request["model"]["file"])
        for run in runs
            haskey(run, "resume_from") || continue
            chain = run["chain"]
            saved = Base.invokelatest(read_checkpoint, run, checkpoint_identity(run))
            saved["chain"] == chain || error("the checkpoint belongs to chain $(saved["chain"])")
        end
        loaded
    catch err
        message = sprint(showerror, err)
        failure = Dict(
            "ok" => false, "stage" => "compile",
            "error" => chain === nothing ? message : "chain $chain: $message",
        )
        err isa SharedGlobalsError && (failure["reason"] = "shared_globals")
        return failure
    end

    of = maximum(run -> run["chain"], runs) + 1
    report_lock = ReentrantLock()
    function run_chain(run; before_sampling = Returns(nothing))
        index = run["chain"]
        label = Dict("chain" => index + 1, "of" => of)
        result = task_local_storage(() -> handle_request(run; loaded, before_sampling), CHAIN_LABEL, label)
        result["ok"] || (result["error"] = "chain $index: $(result["error"])")
        @lock report_lock report(index, result)
    end
    if get(request["sampler"], "parallel", "serial") == "threads"
        # Compiling a JuliaBUGS model and reading a checkpoint define new code. If that
        # happens while Mooncake builds a gradient for another chain, the gradient fails.
        # So the chains get ready one by one, and only then sample at the same time.
        all_ready = Base.Event()
        slots = Base.Semaphore(Threads.nthreads())
        @sync begin
            for run in runs
                ready = Base.Event()
                Threads.@spawn begin
                    sampling = false
                    function before_sampling()
                        notify(ready)
                        wait(all_ready)
                        Base.acquire(slots)
                        sampling = true
                    end
                    try
                        run_chain(run; before_sampling)
                    finally
                        notify(ready)
                        sampling && Base.release(slots)
                    end
                end
                wait(ready)
            end
            notify(all_ready)
        end
    else
        foreach(run_chain, runs)
    end
    return Dict("ok" => true)
end
