// Installs and precompiles the managed Julia project for the pinned Julia, which
// a first fit would otherwise do. Needs `pnpm build` and `mcmc setup` first.
import { DEFAULT_JULIA_CHANNEL } from "../packages/core/dist/index.js";
import { createRunner } from "../packages/engine/dist/index.js";
import { ensureProject, managedProjectDir, resolveJulia } from "../packages/julia/dist/index.js";

const run = createRunner(45 * 60_000);
const julia = await resolveJulia(DEFAULT_JULIA_CHANNEL, run);
const dir = managedProjectDir(julia.version);
await ensureProject(julia.command, run, dir, undefined, { version: julia.version });
console.log(`provisioned Julia ${julia.version} at ${dir}`);
