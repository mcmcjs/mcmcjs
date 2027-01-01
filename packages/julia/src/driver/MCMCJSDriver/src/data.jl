# Request data, converted to what Turing and JuliaBUGS models read.

# Binds the data so a model can read a variable as a property (`data.y`) or by
# index (`data["y"]` / `data[:y]`), with `haskey`/`keys` supported, so models
# written in either idiom run unchanged. The underlying NamedTuple is reached
# via getfield to avoid colliding with a data variable also named `nt`.
struct ModelData{HasMissing}
    nt::NamedTuple
end
ModelData(nt::NamedTuple) = ModelData{any(has_missing, values(nt))}(nt)
Base.getproperty(d::ModelData, k::Symbol) = getproperty(getfield(d, :nt), k)
Base.getindex(d::ModelData, k::Symbol) = getproperty(getfield(d, :nt), k)
Base.getindex(d::ModelData, k::AbstractString) = getproperty(getfield(d, :nt), Symbol(k))
Base.haskey(d::ModelData, k::Symbol) = haskey(getfield(d, :nt), k)
Base.haskey(d::ModelData, k::AbstractString) = haskey(getfield(d, :nt), Symbol(k))
Base.keys(d::ModelData) = keys(getfield(d, :nt))
Base.propertynames(d::ModelData) = propertynames(getfield(d, :nt))

has_missing(v) = v === missing || (v isa AbstractVector && any(has_missing, v))

# Turing writes the value it samples for a missing entry into the array itself, so it
# copies an argument with missing entries before each evaluation. Without this method
# it does not see the ones inside ModelData, and the first value stays in the data.
Turing.DynamicPPL.hasmissing(::Type{ModelData{true}}) = true

# Lets DynamicPPL's ignored-data check see the data inside ModelData. The function is
# internal, so a pinned version without it gives no warning instead of a failed fit.
if PROVENANCE_EXT !== nothing && isdefined(PROVENANCE_EXT, :_dualize_input)
    PROVENANCE_EXT._dualize_input(d::ModelData) =
        ModelData(map(PROVENANCE_EXT._dualize_input, getfield(d, :nt)))
end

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

parse_varname(name) = eval(:(Turing.@varname($(Meta.parse(name)))))
