import { type ChildProcess, execFile, spawn } from "node:child_process";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

// On POSIX the child is its own process group leader (detached), so Ctrl+C can
// take down the whole tree (Julia plus any precompile workers) in one signal.
const DETACHED = process.platform !== "win32";

/** Force-kills a child and, on POSIX, its whole process group. */
export function killTree(child: ChildProcess): void {
  const pid = child.pid;
  if (pid === undefined) return;
  try {
    if (DETACHED) process.kill(-pid, "SIGKILL");
    else child.kill("SIGKILL");
  } catch {
    try {
      child.kill("SIGKILL");
    } catch {
      // already gone
    }
  }
}

/**
 * Force-kills the child (and its group) when this process is interrupted, then
 * exits 130. Without it, Ctrl+C takes Node's default exit while a Julia child
 * that defers SIGINT (mid-sampling or mid-precompile) keeps running. Returns a
 * disposer that removes the handlers once the child has settled.
 */
export function interruptGuard(child: ChildProcess, cleanup?: () => void): () => void {
  const onSignal = () => {
    cleanup?.();
    killTree(child);
    process.exit(130);
  };
  process.once("SIGINT", onSignal);
  process.once("SIGTERM", onSignal);
  return () => {
    process.removeListener("SIGINT", onSignal);
    process.removeListener("SIGTERM", onSignal);
  };
}

/** Information about a detected command-line tool. */
export interface ToolInfo {
  found: boolean;
  version?: string;
  path?: string;
}

/** Runs a command and resolves its stdout. Injectable so callers stay testable. */
export type CommandRunner = (command: string, args: string[]) => Promise<string>;

/** Creates a runner backed by execFile with the given timeout in milliseconds. */
export function createRunner(timeoutMs = 10_000): CommandRunner {
  return async (command, args) => {
    const { stdout } = await execFileAsync(command, args, {
      timeout: timeoutMs,
      maxBuffer: 16 * 1024 * 1024,
    });
    return stdout;
  };
}

/**
 * A CommandRunner that streams the child's stdout and stderr straight to this
 * process's stderr, so the user sees the subprocess's native output live
 * (juliaup download bars, Pkg precompile logs) during a long install or
 * provision instead of a static line. The output is shown, not captured, so it
 * resolves with an empty string; use createRunner when the output must be
 * parsed. Routing to stderr (fd 2) keeps stdout clean for --json callers.
 */
export function createStreamingRunner(timeoutMs = 30 * 60_000): CommandRunner {
  return (command, args) =>
    new Promise<string>((resolve, reject) => {
      let settled = false;
      const child = spawn(command, args, { stdio: ["ignore", 2, 2], detached: DETACHED });
      const dispose = interruptGuard(child);
      const settle = (fn: () => void) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        dispose();
        fn();
      };
      const timer = setTimeout(() => {
        killTree(child);
        settle(() =>
          reject(new Error(`${command} timed out after ${Math.round(timeoutMs / 60_000)} min`)),
        );
      }, timeoutMs);
      child.on("error", (error) => settle(() => reject(error)));
      child.on("close", (code) => {
        settle(() =>
          code === 0 ? resolve("") : reject(new Error(`${command} exited with code ${code}`)),
        );
      });
    });
}

/** One sampling progress update streamed from a runtime subprocess. */
export interface FitProgress {
  chain: number;
  of: number;
  fraction: number;
  done: boolean;
}

/**
 * A batch of sampled draws emitted as sampling proceeds. `draws` maps each
 * parameter's leaf name to the values produced in this batch (array-valued
 * parameters flatten to indexed leaves, e.g. `theta[1]`). `seq` is monotonic
 * per (run, chain) from 0, so a consumer can resume after a given batch;
 * concatenating a chain's batches in `seq` order reconstructs its draws.
 */
export interface DrawBatch {
  /** 0-based chain index. */
  chain: number;
  /** Monotonic per (run, chain), starting at 0. */
  seq: number;
  /** Iteration index at the end of this batch, or null. */
  iteration: number | null;
  /** Parameter leaf name -> the values produced in this batch. */
  draws: Record<string, number[]>;
  /** Immutable checkpoint for this batch boundary, when requested. */
  checkpoint?: { path: string; sha256: string };
}

/** A sampler state saved before the first retained draw. */
export interface WarmupCheckpoint {
  chain: number;
  iteration: number;
  warmup: number;
  checkpoint: { path: string; sha256: string };
}

/** Captures stdout, stderr, and exit code without throwing on a nonzero exit. */
export type FitRunner = (
  command: string,
  args: string[],
  opts?: {
    timeoutMs?: number;
    onProgress?: (progress: FitProgress) => void;
    /** A returned Promise holds the producer until the batch is consumed. */
    onDraws?: (batch: DrawBatch) => unknown;
    /** A returned Promise holds the producer until the checkpoint is consumed. */
    onWarmupCheckpoint?: (checkpoint: WarmupCheckpoint) => unknown;
    /** Raw console lines from the sampler (the structured progress/draws lines
     * are filtered out), as they arrive. For surfacing solver logs live. */
    onLog?: (line: string, stream: "stdout" | "stderr") => void;
    /** Aborts the run: the child (and its group) is killed and `cancelled` is set. */
    signal?: AbortSignal;
  },
) => Promise<{ stdout: string; stderr: string; code: number; cancelled?: boolean }>;

/** Parses an mcmcjs progress line; undefined for any other stderr content. */
export function parseProgressLine(line: string): FitProgress | undefined {
  const text = line.trim();
  if (!text.startsWith("{") || !text.includes('"mcmcjs"')) return undefined;
  let doc: unknown;
  try {
    doc = JSON.parse(text);
  } catch {
    return undefined;
  }
  const record = doc as Record<string, unknown>;
  if (record.mcmcjs !== "progress") return undefined;
  return {
    chain: Number(record.chain ?? 1),
    of: Number(record.of ?? 1),
    fraction: Number(record.fraction ?? 0),
    done: Boolean(record.done),
  };
}

/** Parses an mcmcjs draw-batch line; undefined for any other stderr content. */
export function parseDrawBatchLine(line: string): DrawBatch | undefined {
  const text = line.trim();
  if (!text.startsWith("{") || !text.includes('"mcmcjs"')) return undefined;
  let doc: unknown;
  try {
    doc = JSON.parse(text);
  } catch {
    return undefined;
  }
  const record = doc as Record<string, unknown>;
  if (record.mcmcjs !== "draws") return undefined;
  const draws: Record<string, number[]> = {};
  for (const [name, values] of Object.entries((record.draws ?? {}) as Record<string, unknown>)) {
    // JSON null denotes a missing draw; Number(null) would invent zero.
    draws[name] = Array.isArray(values)
      ? values.map((value) => (typeof value === "number" ? value : Number.NaN))
      : [];
  }
  const iteration = record.iteration;
  const checkpoint = record.checkpoint as Record<string, unknown> | undefined;
  return {
    chain: Number(record.chain ?? 0),
    seq: Number(record.seq ?? 0),
    iteration: iteration === null || iteration === undefined ? null : Number(iteration),
    draws,
    ...(checkpoint && typeof checkpoint.path === "string" && typeof checkpoint.sha256 === "string"
      ? { checkpoint: { path: checkpoint.path, sha256: checkpoint.sha256 } }
      : {}),
  };
}

/** Parses an mcmcjs warmup-checkpoint line. */
export function parseWarmupCheckpointLine(line: string): WarmupCheckpoint | undefined {
  const text = line.trim();
  if (!text.startsWith("{") || !text.includes('"mcmcjs"')) return undefined;
  let doc: unknown;
  try {
    doc = JSON.parse(text);
  } catch {
    return undefined;
  }
  const record = doc as Record<string, unknown>;
  const checkpoint = record.checkpoint as Record<string, unknown> | undefined;
  if (
    record.mcmcjs !== "warmup_checkpoint" ||
    typeof record.chain !== "number" ||
    !Number.isInteger(record.chain) ||
    typeof record.iteration !== "number" ||
    !Number.isInteger(record.iteration) ||
    typeof record.warmup !== "number" ||
    !Number.isInteger(record.warmup) ||
    !checkpoint ||
    typeof checkpoint.path !== "string" ||
    typeof checkpoint.sha256 !== "string"
  )
    return undefined;
  return {
    chain: record.chain as number,
    iteration: record.iteration as number,
    warmup: record.warmup as number,
    checkpoint: { path: checkpoint.path, sha256: checkpoint.sha256 },
  };
}

/**
 * Splits a line into the text a model printed without a newline and the mcmcjs record
 * that follows it. Undefined when the line holds no such record.
 */
function splitPrintedText(line: string): { text: string; record: string } | undefined {
  if (!line.includes('"mcmcjs"')) return undefined;
  for (let at = line.indexOf("{", 1); at !== -1; at = line.indexOf("{", at + 1)) {
    const record = line.slice(at);
    try {
      const doc = JSON.parse(record);
      if ("mcmcjs" in doc) return { text: line.slice(0, at), record };
    } catch {}
  }
  return undefined;
}

const MAX_CAPTURE = 64 * 1024 * 1024;

/**
 * Creates a FitRunner backed by spawn, suited to long-running inference
 * processes. stderr is consumed line by line as it arrives: progress lines go
 * to onProgress and are kept out of the returned stderr, so the failure
 * protocol's last-JSON-line parse never sees them.
 */
export function createFitRunner(timeoutMs = 30 * 60_000): FitRunner {
  return (command, args, opts) =>
    new Promise((done) => {
      let stdout = "";
      let stderr = "";
      let stdoutLine = "";
      let pending = "";
      let timedOut = false;
      let cancelled = false;
      let settled = false;
      let draining = false;
      let closed = false;
      let exitCode = 1;
      let streamError: Error | undefined;

      const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"], detached: DETACHED });
      // When the caller passes a signal it owns interruption (it can abort on
      // Ctrl+C itself), so the hard-exit guard would only race it; install the
      // guard only for the legacy no-signal path.
      const signal = opts?.signal;
      const onAbort = () => {
        cancelled = true;
        killTree(child);
      };
      const dispose = signal
        ? () => signal.removeEventListener("abort", onAbort)
        : interruptGuard(child);
      if (signal) {
        if (signal.aborted) onAbort();
        else signal.addEventListener("abort", onAbort, { once: true });
      }
      const settle = (result: {
        stdout: string;
        stderr: string;
        code: number;
        cancelled: boolean;
      }) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        dispose();
        done(result);
      };

      const timer = setTimeout(() => {
        timedOut = true;
        killTree(child);
      }, opts?.timeoutMs ?? timeoutMs);

      const takeRecord = async (line: string): Promise<boolean> => {
        const progress = parseProgressLine(line);
        if (progress) {
          opts?.onProgress?.(progress);
          return true;
        }
        const batch = parseDrawBatchLine(line);
        if (batch) {
          await opts?.onDraws?.(batch);
          return true;
        }
        const warmup = parseWarmupCheckpointLine(line);
        if (warmup) {
          await opts?.onWarmupCheckpoint?.(warmup);
          return true;
        }
        return false;
      };

      const takeLine = async (raw: string) => {
        if (await takeRecord(raw)) return;
        const split = splitPrintedText(raw);
        const line = split && (await takeRecord(split.record)) ? split.text : raw;
        opts?.onLog?.(line, "stderr");
        if (stderr.length < MAX_CAPTURE) stderr += `${line}\n`;
      };

      // Decoding on the stream keeps a character split across two chunks whole.
      child.stdout.setEncoding("utf8");
      child.stderr.setEncoding("utf8");
      child.stdout.on("data", (chunk: string) => {
        if (stdout.length < MAX_CAPTURE) stdout += chunk;
        if (!opts?.onLog) return;
        const lines = chunk.split("\n");
        lines[0] = stdoutLine + lines[0];
        stdoutLine = lines.pop() ?? "";
        for (const line of lines) opts.onLog(line, "stdout");
      });
      child.stdout.on("end", () => {
        if (stdoutLine) opts?.onLog?.(stdoutLine, "stdout");
        stdoutLine = "";
      });
      const drain = async () => {
        if (draining) return;
        if (streamError) {
          if (closed) settle({ stdout, stderr: streamError.message, code: 1, cancelled });
          return;
        }
        draining = true;
        child.stderr.pause();
        try {
          for (;;) {
            const at = pending.indexOf("\n");
            if (at === -1 && (!closed || !pending)) break;
            const line = at === -1 ? pending : pending.slice(0, at);
            pending = at === -1 ? "" : pending.slice(at + 1);
            await takeLine(line);
          }
        } catch (error) {
          streamError = error instanceof Error ? error : new Error(String(error));
          killTree(child);
        } finally {
          draining = false;
          if (closed) {
            settle({
              stdout,
              stderr:
                streamError?.message ??
                (timedOut ? `${stderr}process timed out and was killed\n` : stderr),
              code: streamError ? 1 : exitCode,
              cancelled,
            });
          } else if (!streamError) {
            child.stderr.resume();
          }
        }
      };
      child.stderr.on("data", (chunk: string) => {
        pending += chunk;
        void drain();
      });
      child.on("error", (error) => {
        settle({ stdout, stderr: stderr || error.message, code: 1, cancelled });
      });
      child.on("close", (code) => {
        closed = true;
        exitCode = code ?? 1;
        void drain();
      });
    });
}
