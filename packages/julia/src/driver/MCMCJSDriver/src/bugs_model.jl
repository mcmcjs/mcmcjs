# JuliaBUGS models: evaluation mode, starting values, and the gradient they sample with.

# A package pinned to an older version can bring an older JuliaBUGS with it.
function require_juliabugs(version, what)
    found = pkgversion(JuliaBUGS)
    found >= version || error("$what JuliaBUGS $version or newer, but this project has $found")
    return nothing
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

# A gradient or slice step takes a discrete parameter off its support, where the density
# is zero, so the parameter would keep its starting value in every draw.
function check_continuous_target(model, sampler)
    model.evaluation_mode isa JuliaBUGS.UseAutoMarginalization && return model
    types = bugs_node_types(model)
    discrete = filter(vn -> types[vn] !== :continuous, JuliaBUGS.model_parameters(model))
    isempty(discrete) && return model
    names = join(unique(JuliaBUGS.AbstractPPL.getsym.(discrete)), ", ")
    return error(
        "$(get(sampler, "algorithm", "NUTS")) cannot move discrete parameters ($names); " *
        "use the MH sampler, or Gibbs with an MH block for them",
    )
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
    check_continuous_target(base, sampler)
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

# A gradient sampler keeps the initialized values by itself but redraws the other
# parameters for each chain, so the whole starting vector that `finite_start` chose
# is handed to it. The environment-based samplers start from the model's own
# environment, which `initialize!` has already set.
function bugs_initial_params(model, sampler)
    haskey(sampler, "initial_params") || return nothing
    get(sampler, "algorithm", "NUTS") in ENV_BASED_BUGS_SAMPLERS && return nothing
    return Base.invokelatest(JuliaBUGS.getparams, base_bugs(model))
end

# Compiling draws every parameter it is not given from its prior, and a draw from a
# vague prior such as dgamma(0.001, 0.001) can underflow into a Weibull scale of zero
# or a Poisson rate of NaN before sampling starts. An entry that takes the starting
# values as a second argument gets them at compile time.
function build_bugs_model(entry, data, sampler)
    haskey(sampler, "initial_params") && applicable(entry, data, (;)) || return entry(data)
    return entry(data, bugs_namedtuple(sampler["initial_params"]))
end
