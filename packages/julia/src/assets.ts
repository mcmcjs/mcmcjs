import driver from "./driver/driver.jl";
import fitlib from "./driver/fitlib.jl";
import worker from "./driver/worker.jl";
import manifest from "./julia-env/Manifest.toml";
import project from "./julia-env/Project.toml";

/** The Julia driver and pinned environment, by the path each is written to. */
export const JULIA_ASSETS: Record<string, string> = {
  "driver.jl": driver,
  "worker.jl": worker,
  "fitlib.jl": fitlib,
  "julia-env/Project.toml": project,
  "julia-env/Manifest.toml": manifest,
};
