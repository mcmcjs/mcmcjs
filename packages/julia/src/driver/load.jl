# Loads the MCMCJSDriver package beside this file into the active project.
push!(LOAD_PATH, @__DIR__)

# Julia keeps one compiled copy of a package per project and depot. A depot beside
# the driver keeps the copies of two installed driver versions apart.
let depots = [joinpath(@__DIR__, "depot")]
    compiled = joinpath("compiled", "v$(VERSION.major).$(VERSION.minor)", "MCMCJSDriver")
    try
        mktemp(Returns(nothing), mkpath(joinpath(only(depots), compiled)))
    catch
        # A read-only depot may still hold a compiled copy, so it stays in the list.
        pushfirst!(depots, mktempdir())
    end
    prepend!(DEPOT_PATH, depots)
    @eval import MCMCJSDriver
    # The user's depot comes first again for the model file. Distributed workers start
    # with this list and find the compiled copy at its end.
    append!(DEPOT_PATH, splice!(DEPOT_PATH, eachindex(depots)))
end
