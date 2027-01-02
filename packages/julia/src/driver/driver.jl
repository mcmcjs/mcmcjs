# MCMC.js one-shot fit driver. Reads a run-request JSON file and runs it via
# MCMCJSDriver's handle_request. On success a single line of provenance JSON is
# printed to stdout; failures print one-line JSON to stderr ({error, stage})
# and exit nonzero. Progress streams to stderr as {"mcmcjs":"progress"} lines.
# A request with "chains" prints one {"mcmcjs":"chain"} line to stdout as each ends.
include(joinpath(@__DIR__, "load.jl"))
using MCMCJSDriver: handle_chains, handle_request, JSON

function print_chain(chain, result)
    line = JSON.json(merge(result, Dict("mcmcjs" => "chain", "chain" => chain)))
    # One write, so text that the model prints from another thread cannot split it.
    print(stdout, line * "\n")
    flush(stdout)
end

function main()
    request = JSON.parsefile(ARGS[1])
    chains = haskey(request, "chains")
    result = chains ? handle_chains(print_chain, request) : handle_request(request)
    chains && result["ok"] && return
    if result["ok"]
        println(JSON.json(result["provenance"]))
    else
        println(stderr, JSON.json(Dict("error" => result["error"], "stage" => result["stage"])))
        exit(1)
    end
end

main()
