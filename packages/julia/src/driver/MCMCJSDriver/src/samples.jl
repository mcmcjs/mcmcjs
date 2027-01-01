# The samples file, read into and written from a FlexiChain.

# Rebuild a posterior VNChain from our samples wire so it can feed Turing's predict and
# pointwise log-likelihoods. The wire has one column per scalar leaf, but Turing looks a
# parameter up under the name the model samples it by: theta for a whole vector, theta[2]
# or y[2][1] for one element. Running the model at the first draw gives those names, and the
# integer types the wire lost. Columns it does not cover keep their leaf name and stay Float64,
# and its structure lets Turing assemble them.
function wire_to_vnchain(wire, model)
    sz = wire["size"]
    nIter, total, nChains = Int(sz[1]), Int(sz[2]), Int(sz[3])
    flat = wire["value_flat"]
    index = Dict(n => i for (i, n) in enumerate(wire["parameters"]))
    cell(name, i, c) =
        Float64(something(flat[i + (index[name] - 1) * nIter + (c - 1) * nIter * total], NaN))
    column(name) = [cell(name, i, c) for i in 1:nIter, c in 1:nChains]
    remaining = Dict(n => parse_varname(n) for n in wire["name_map"]["parameters"])
    draw = first_draw(model, Dict(vn => cell(n, 1, 1) for (n, vn) in remaining))
    dict = Dict{FlexiChains.ParameterOrExtra{<:VarName},Matrix}()
    for (vn, value) in pairs(draw)
        leaves, values = leaf_columns(vn, value)
        found = count(in(keys(remaining)), leaves)
        found == 0 && continue
        # A prior draw in place of a fitted value means Turing could not use the samples,
        # for example because the data makes the parameter longer than it was in the fit.
        found == length(leaves) && all(zip(leaves, values)) do (name, v)
            fitted = cell(name, 1, 1)
            isnan(fitted) || v ≈ fitted
        end || error("the posterior samples do not fit $(vn) in this model; refit before using them")
        value isa Union{Real,AbstractArray{<:Real}} || continue
        columns = [as_integer.(eltype(value), column(name)) for name in leaves]
        dict[FlexiChains.Parameter(vn)] = value isa Real ? only(columns) :
            [reshape([col[i, c] for col in columns], size(value)) for i in 1:nIter, c in 1:nChains]
        foreach(name -> delete!(remaining, name), leaves)
    end
    for (name, vn) in remaining
        dict[FlexiChains.Parameter(vn)] = column(name)
    end
    return FlexiChains.FlexiChain{VarName}(
        nIter, nChains, dict; structures = fill(draw, nIter, nChains)
    )
end

function leaf_columns(vn, value)
    leaves = collect(Turing.DynamicPPL.varname_and_value_leaves(vn, value))
    return string.(first.(leaves)), last.(leaves)
end

# The wire stores every value as Float64, which a model cannot use as an index (`m[z[i]]`).
# The distribution says whether the sampler drew integers. A value its type cannot hold is
# kept as it is, such as the NaN of a draw without the variable.
struct InitWithIntegers{S} <: Turing.DynamicPPL.AbstractInitStrategy
    strategy::S
end
function Turing.DynamicPPL.init(rng::Random.AbstractRNG, vn::VarName, dist::Distribution, init::InitWithIntegers)
    DP = Turing.DynamicPPL
    drawn = DP.init(rng, vn, dist, init.strategy)
    eltype(dist) <: Integer || return drawn
    return DP.TransformedValue(as_integer.(eltype(dist), DP.get_internal_value(drawn)), DP.NoTransform())
end

as_integer(T, v) = T <: Integer && isinteger(v) && typemin(T) <= v <= typemax(T) ? T(v) : v

# The model's variables at the given leaf values. A prior draw has the same structure but
# can fail under a diffuse prior. Turing warns that it guesses array sizes from the leaves,
# which only matters for the values this reads once.
function first_draw(model, leaves)
    DP = Turing.DynamicPPL
    vi = DP.setacc!!(DP.VarInfo(), DP.RawValueAccumulator(false))
    return Logging.with_logger(Logging.NullLogger()) do
        strategy = InitWithIntegers(DP.InitFromParams(leaves, DP.InitFromPrior()))
        DP.get_raw_values(last(DP.init!!(model, vi, strategy, DP.UnlinkAll())))
    end
end

# Drops the variables whose every leaf was given, so a prediction holds only new ones.
# Turing drops those the chain stores under the same name, which leaves out a vector stored
# by element.
function drop_given(chn, given)
    new = filter(FlexiChains.parameters(chn)) do vn
        value = first(skipmissing(chn[FlexiChains.Parameter(vn)]))
        !issubset(first(leaf_columns(vn, value)), given)
    end
    return chn[vcat(FlexiChains.Parameter.(new), FlexiChains.extras(chn))]
end

# JSON has no Inf/NaN; a non-finite value (e.g. 1/sqrt(tau) under a diffuse
# prior) becomes null, which the TypeScript parsers read back as NaN.
wire_value(v) = v === missing || !isfinite(v) ? nothing : Float64(v)

# A model may name a variable after a sampler statistic (`step_size`, or `lp` in
# JuliaBUGS). The statistic is then written as `sampler_<name>`, so the variable
# keeps its own name and the two stay separate columns.
stat_name(name, params) = name in params ? "sampler_$name" : name

# The internals section: one scalar column per sampler statistic, as
# (name, (iter, chain) -> value) pairs. An array-valued statistic (a slice
# sampler reports a proposal count per coordinate) splits into name[i] columns
# the way array parameters do, so nothing the sampler reported is dropped.
function extra_columns(chn)
    cols = Tuple{String,Function}[]
    for e in FlexiChains.extras(chn)
        m = chn[e]
        name = string(FlexiChains.get_name(e))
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
    enames = stat_name.(first.(extras), Ref(Set(pnames)))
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
