# MCMC.js driver package, shared by the one-shot driver (driver.jl) and the
# persistent worker (worker.jl). handle_request runs one fit or predict request
# (Turing or JuliaBUGS) and writes the draws as the @mcmcjs/core samples
# artifact (a flat JSON wire). This is the only place that touches the backend
# chain type (FlexiChains), so a chain-type change is contained here.
module MCMCJSDriver

using JSON
using Logging
import Distributed
using Random
using StableRNGs
using Turing
using Turing: VarName
using SHA
import Serialization
# Imported (not `using`) so their exports do not clash with Turing's.
import JuliaBUGS
import AdvancedHMC
# Loading SliceSampling activates JuliaBUGS's extension for its derivative-free samplers.
import SliceSampling
import ForwardDiff
# Loading Mooncake activates AbstractPPL's native extension for AutoMooncake.
import Mooncake
# Loading ReverseDiff activates the DynamicPPL extension for AutoReverseDiff.
import ReverseDiff
import FlexiChains
import DimensionalData

include("progress.jl")
include("data.jl")
include("samples.jl")
include("turing_exact.jl")
include("turing.jl")
include("bugs_model.jl")
include("bugs_joint.jl")
include("bugs_sample.jl")
include("bugs_posterior.jl")
include("checkpoints.jl")
include("request.jl")

# A stream saved in the precompiled image does not work in a new process.
__init__() = (PROGRESS_IO[] = stderr)

end
