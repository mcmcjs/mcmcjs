# JuliaBUGS log-likelihood, observed values and predictions from saved samples.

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
