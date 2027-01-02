import driver from "./driver/driver.jl";
import load from "./driver/load.jl";
import driverProject from "./driver/MCMCJSDriver/Project.toml";
import bugsJoint from "./driver/MCMCJSDriver/src/bugs_joint.jl";
import bugsModel from "./driver/MCMCJSDriver/src/bugs_model.jl";
import bugsPosterior from "./driver/MCMCJSDriver/src/bugs_posterior.jl";
import bugsSample from "./driver/MCMCJSDriver/src/bugs_sample.jl";
import checkpoints from "./driver/MCMCJSDriver/src/checkpoints.jl";
import data from "./driver/MCMCJSDriver/src/data.jl";
import mcmcjsDriver from "./driver/MCMCJSDriver/src/MCMCJSDriver.jl";
import progress from "./driver/MCMCJSDriver/src/progress.jl";
import request from "./driver/MCMCJSDriver/src/request.jl";
import samples from "./driver/MCMCJSDriver/src/samples.jl";
import turing from "./driver/MCMCJSDriver/src/turing.jl";
import turingExact from "./driver/MCMCJSDriver/src/turing_exact.jl";
import worker from "./driver/worker.jl";
import manifest from "./julia-env/Manifest.toml";
import project from "./julia-env/Project.toml";

/** The Julia driver and pinned environment, by the path each is written to. */
export const JULIA_ASSETS: Record<string, string> = {
  "driver.jl": driver,
  "load.jl": load,
  "worker.jl": worker,
  "MCMCJSDriver/Project.toml": driverProject,
  "MCMCJSDriver/src/MCMCJSDriver.jl": mcmcjsDriver,
  "MCMCJSDriver/src/progress.jl": progress,
  "MCMCJSDriver/src/data.jl": data,
  "MCMCJSDriver/src/samples.jl": samples,
  "MCMCJSDriver/src/turing.jl": turing,
  "MCMCJSDriver/src/turing_exact.jl": turingExact,
  "MCMCJSDriver/src/bugs_model.jl": bugsModel,
  "MCMCJSDriver/src/bugs_joint.jl": bugsJoint,
  "MCMCJSDriver/src/bugs_sample.jl": bugsSample,
  "MCMCJSDriver/src/bugs_posterior.jl": bugsPosterior,
  "MCMCJSDriver/src/checkpoints.jl": checkpoints,
  "MCMCJSDriver/src/request.jl": request,
  "julia-env/Project.toml": project,
  "julia-env/Manifest.toml": manifest,
};
