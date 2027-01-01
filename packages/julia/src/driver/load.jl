# Loads the MCMCJSDriver package beside this file into the active project.
push!(LOAD_PATH, @__DIR__)
# Julia compiles the package on first use, which fails in a read-only depot.
try
    mktemp((_, _) -> nothing, mkpath(joinpath(first(DEPOT_PATH), "compiled")))
catch
    pushfirst!(DEPOT_PATH, joinpath(@__DIR__, "depot"))
end
import MCMCJSDriver
