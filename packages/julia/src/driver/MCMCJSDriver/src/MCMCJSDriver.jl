# MCMC.js fit library, shared by the one-shot driver (driver.jl) and the
# persistent worker (worker.jl). handle_request runs one fit or predict request
# (Turing or JuliaBUGS) and writes the draws as the @mcmcjs/core samples
# artifact (a flat JSON wire). This is the only place that touches the backend
# chain type (FlexiChains), so a chain-type change is contained here.
using JSON
using Logging
import Distributed
using Random
using StableRNGs
using Turing
using Turing: VarName
using SHA
using Pkg
import Serialization
# Imported (not `using`) so they do not pull `@model` etc. into Main and clash
# with Turing's exports, which would break Turing model files on include.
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

# Workers include this file to mirror the master's definitions (ModelData, the
# helpers a deserialized model may reference) when sampling MCMCDistributed.
const DRIVER_FILE = @__FILE__

include("progress.jl")
include("data.jl")
include("samples.jl")
include("turing.jl")
include("bugs_model.jl")
include("bugs_sample.jl")
include("bugs_posterior.jl")
include("checkpoints.jl")
include("request.jl")
