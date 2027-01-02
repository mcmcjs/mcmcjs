import { spawn } from "node:child_process";
import { describe, expect, it } from "vitest";
import {
  createFitRunner,
  createStreamingRunner,
  type DrawBatch,
  type FitProgress,
  interruptGuard,
  killTree,
  parseDrawBatchLine,
  parseProgressLine,
  parseWarmupCheckpointLine,
} from "../src/runner";

const DETACHED = process.platform !== "win32";

describe("interruptGuard", () => {
  it("registers SIGINT/SIGTERM handlers and removes them on dispose", () => {
    const before = process.listenerCount("SIGINT");
    const beforeTerm = process.listenerCount("SIGTERM");
    // A fake child: the guard only kills it on a signal, which this test never sends.
    const dispose = interruptGuard({ pid: undefined, kill: () => true } as never);
    expect(process.listenerCount("SIGINT")).toBe(before + 1);
    expect(process.listenerCount("SIGTERM")).toBe(beforeTerm + 1);
    dispose();
    expect(process.listenerCount("SIGINT")).toBe(before);
    expect(process.listenerCount("SIGTERM")).toBe(beforeTerm);
  });
});

describe("killTree", () => {
  it("force-kills a running child", async () => {
    const child = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], {
      detached: DETACHED,
      stdio: "ignore",
    });
    const closed = new Promise<void>((res) => child.on("close", () => res()));
    // A live child never closes on its own here; resolution proves the kill worked.
    killTree(child);
    await expect(closed).resolves.toBeUndefined();
  });
});

describe("createStreamingRunner", () => {
  it("resolves on a zero exit (output streamed, not captured)", async () => {
    const run = createStreamingRunner();
    await expect(
      run(process.execPath, ["-e", "process.stderr.write('precompiling...\\n')"]),
    ).resolves.toBe("");
  });

  it("rejects with the exit code on a nonzero exit", async () => {
    const run = createStreamingRunner();
    await expect(run(process.execPath, ["-e", "process.exit(2)"])).rejects.toThrow(
      /exited with code 2/,
    );
  });

  it("rejects when the command cannot be spawned", async () => {
    const run = createStreamingRunner();
    await expect(run("/does/not/exist-mcmcjs", [])).rejects.toThrow();
  });

  it("kills and rejects on timeout", async () => {
    const run = createStreamingRunner(200);
    await expect(run(process.execPath, ["-e", "setTimeout(() => {}, 60_000)"])).rejects.toThrow(
      /timed out/,
    );
  });
});

describe("parseProgressLine", () => {
  it("parses an mcmcjs progress line", () => {
    expect(
      parseProgressLine('{"mcmcjs":"progress","chain":2,"of":4,"fraction":0.45,"done":false}'),
    ).toEqual({ chain: 2, of: 4, fraction: 0.45, done: false });
  });

  it("ignores other stderr content, including other JSON", () => {
    expect(parseProgressLine("Found initial step size")).toBeUndefined();
    expect(parseProgressLine('{"error":"boom","stage":"sample"}')).toBeUndefined();
    expect(parseProgressLine('{"mcmcjs":"other"}')).toBeUndefined();
    expect(parseProgressLine("{not json")).toBeUndefined();
    expect(parseProgressLine("")).toBeUndefined();
  });
});

describe("parseDrawBatchLine", () => {
  it("parses an mcmcjs draw-batch line", () => {
    expect(
      parseDrawBatchLine(
        '{"mcmcjs":"draws","chain":0,"seq":2,"iteration":75,"draws":{"mu":[0.1,0.2],"theta[1]":[1,2]}}',
      ),
    ).toEqual({ chain: 0, seq: 2, iteration: 75, draws: { mu: [0.1, 0.2], "theta[1]": [1, 2] } });
  });

  it("keeps missing draw values as NaN", () => {
    const batch = parseDrawBatchLine(
      '{"mcmcjs":"draws","chain":0,"seq":0,"iteration":2,"draws":{"mu":[null,1]}}',
    );
    expect(batch?.draws.mu?.[0]).toBeNaN();
    expect(batch?.draws.mu?.[1]).toBe(1);
  });

  it("allows a null iteration and defaults missing fields", () => {
    expect(parseDrawBatchLine('{"mcmcjs":"draws","chain":1,"seq":0,"iteration":null}')).toEqual({
      chain: 1,
      seq: 0,
      iteration: null,
      draws: {},
    });
  });

  it("keeps the checkpoint attached to its draw batch", () => {
    expect(
      parseDrawBatchLine(
        '{"mcmcjs":"draws","chain":1,"seq":3,"iteration":40,"draws":{"mu":[1]},"checkpoint":{"path":"/tmp/chain-1-iteration-40.bin","sha256":"abc"}}',
      ),
    ).toEqual({
      chain: 1,
      seq: 3,
      iteration: 40,
      draws: { mu: [1] },
      checkpoint: { path: "/tmp/chain-1-iteration-40.bin", sha256: "abc" },
    });
  });

  it("ignores progress lines and other content", () => {
    expect(parseDrawBatchLine('{"mcmcjs":"progress","chain":1}')).toBeUndefined();
    expect(parseDrawBatchLine("plain note")).toBeUndefined();
    expect(parseDrawBatchLine("{not json")).toBeUndefined();
  });
});

describe("parseWarmupCheckpointLine", () => {
  it("parses a warmup checkpoint", () => {
    expect(
      parseWarmupCheckpointLine(
        '{"mcmcjs":"warmup_checkpoint","chain":1,"iteration":6,"warmup":10,"checkpoint":{"path":"/tmp/warmup.bin","sha256":"abc"}}',
      ),
    ).toEqual({
      chain: 1,
      iteration: 6,
      warmup: 10,
      checkpoint: { path: "/tmp/warmup.bin", sha256: "abc" },
    });
  });

  it("rejects a checkpoint without an iteration", () => {
    expect(
      parseWarmupCheckpointLine(
        '{"mcmcjs":"warmup_checkpoint","chain":1,"warmup":10,"checkpoint":{"path":"/tmp/warmup.bin","sha256":"abc"}}',
      ),
    ).toBeUndefined();
  });
});

describe("createFitRunner (streaming)", () => {
  it("waits for an asynchronous draw sink before reading the next batch or finishing", async () => {
    const script = [0, 1]
      .map(
        (seq) =>
          `process.stderr.write(${JSON.stringify(`{"mcmcjs":"draws","chain":0,"seq":${seq},"iteration":${seq + 1},"draws":{"mu":[${seq}]}}\n`)});`,
      )
      .join("");
    let release!: () => void;
    const gate = new Promise<void>((resolve) => {
      release = resolve;
    });
    let firstSeen!: () => void;
    const first = new Promise<void>((resolve) => {
      firstSeen = resolve;
    });
    const seen: number[] = [];
    let finished = false;
    const fit = createFitRunner()(process.execPath, ["-e", script], {
      onDraws: async (batch) => {
        seen.push(batch.seq);
        if (batch.seq === 0) {
          firstSeen();
          await gate;
        }
      },
    }).then((result) => {
      finished = true;
      return result;
    });
    await first;
    expect(seen).toEqual([0]);
    expect(finished).toBe(false);
    release();
    expect((await fit).code).toBe(0);
    expect(seen).toEqual([0, 1]);
  });

  it("stops the sampler when an asynchronous draw sink fails", async () => {
    const script = [
      'process.stderr.write(\'{"mcmcjs":"draws","chain":0,"seq":0,"iteration":1,"draws":{"mu":[0.1]}}\\n\');',
      "setInterval(() => {}, 1000);",
    ].join("");
    const result = await createFitRunner(500)(process.execPath, ["-e", script], {
      onDraws: async () => {
        throw new Error("sink failed");
      },
    });
    expect(result.code).toBe(1);
    expect(result.stderr).toBe("sink failed");
  });

  it("passes stdout lines to onLog, including a last line with no newline", async () => {
    const seen: string[] = [];
    const script = "process.stdout.write('one\\ntw'); process.stdout.write('o\\nthree');";
    const result = await createFitRunner()(process.execPath, ["-e", script], {
      onLog: (line, stream) => seen.push(`${stream}: ${line}`),
    });
    expect(seen).toEqual(["stdout: one", "stdout: two", "stdout: three"]);
    expect(result.stdout).toBe("one\ntwo\nthree");
  });

  it("keeps a character that arrives in two chunks whole", async () => {
    const line = '{"mcmcjs":"draws","chain":0,"seq":0,"iteration":1,"draws":{"θ":[1]}}\n';
    const split = Buffer.from(line).indexOf(Buffer.from("θ")) + 1;
    const script = `
      const line = Buffer.from(${JSON.stringify(line)});
      const send = (part) => { process.stderr.write(part); process.stdout.write(part); };
      send(line.subarray(0, ${split}));
      setTimeout(() => send(line.subarray(${split})), 200);`;
    const batches: DrawBatch[] = [];
    const result = await createFitRunner()(process.execPath, ["-e", script], {
      onDraws: (batch) => batches.push(batch),
    });
    expect(batches.map((batch) => batch.draws)).toEqual([{ θ: [1] }]);
    expect(result.stdout).toBe(line);
  });

  it("finds a record that follows text printed without a newline", async () => {
    const script = `
      const batch = '{"mcmcjs":"draws","chain":0,"seq":0,"iteration":1,"draws":{"mu":[0.1]}}';
      const progress = '{"mcmcjs":"progress","chain":1,"of":1,"fraction":1,"done":true}';
      process.stderr.write('50% {"a":1} ' + batch + '\\n...' + progress + '\\n');`;
    const batches: DrawBatch[] = [];
    const progress: FitProgress[] = [];
    const result = await createFitRunner()(process.execPath, ["-e", script], {
      onDraws: (batch) => batches.push(batch),
      onProgress: (update) => progress.push(update),
    });
    expect(batches.map((batch) => batch.draws)).toEqual([{ mu: [0.1] }]);
    expect(progress.map((update) => update.done)).toEqual([true]);
    expect(result.stderr).toBe('50% {"a":1} \n...\n');
  });

  it("routes draw-batch lines to onDraws and keeps them out of stderr", async () => {
    const script = [
      'process.stderr.write(\'{"mcmcjs":"draws","chain":0,"seq":0,"iteration":2,"draws":{"mu":[0.1,0.2]}}\\n\');',
      "process.stderr.write('plain note\\n');",
      'process.stderr.write(\'{"mcmcjs":"draws","chain":0,"seq":1,"iteration":4,"draws":{"mu":[0.3,0.4]}}\\n\');',
    ].join("");
    const batches: DrawBatch[] = [];
    const run = createFitRunner();
    const result = await run(process.execPath, ["-e", script], { onDraws: (b) => batches.push(b) });

    expect(batches.map((b) => b.draws.mu)).toEqual([
      [0.1, 0.2],
      [0.3, 0.4],
    ]);
    expect(batches.map((b) => b.seq)).toEqual([0, 1]);
    expect(result.stderr).toContain("plain note");
    expect(result.stderr).not.toContain('"mcmcjs"');
  });

  it("routes progress lines to onProgress and keeps them out of stderr", async () => {
    const script = [
      'process.stderr.write(\'{"mcmcjs":"progress","chain":1,"of":2,"fraction":0.5,"done":false}\\n\');',
      "process.stderr.write('plain note\\n');",
      'process.stderr.write(\'{"mcmcjs":"progress","chain":1,"of":2,"fraction":1,"done":true}\\n\');',
      'process.stderr.write(\'{"error":"boom","stage":"sample"}\\n\');',
      'process.stdout.write(\'{"julia_version":"1.12.6"}\\n\');',
      "process.exit(3);",
    ].join("");
    const events: FitProgress[] = [];
    const run = createFitRunner();
    const result = await run(process.execPath, ["-e", script], {
      onProgress: (p) => events.push(p),
    });

    expect(events).toEqual([
      { chain: 1, of: 2, fraction: 0.5, done: false },
      { chain: 1, of: 2, fraction: 1, done: true },
    ]);
    expect(result.code).toBe(3);
    expect(result.stdout).toContain('"julia_version"');
    expect(result.stderr).toContain("plain note");
    expect(result.stderr).toContain('"error":"boom"');
    expect(result.stderr).not.toContain('"mcmcjs"');
  });

  it("forwards non-structured lines to onLog, filtering progress and draws", async () => {
    const script = [
      'process.stderr.write(\'{"mcmcjs":"progress","chain":1,"of":1,"fraction":0.5,"done":false}\\n\');',
      "process.stderr.write('precompiling Turing\\n');",
      'process.stderr.write(\'{"mcmcjs":"draws","chain":0,"seq":0,"iteration":2,"draws":{"mu":[0.1]}}\\n\');',
      "process.stderr.write('sampler warning: low ESS\\n');",
    ].join("");
    const logs: string[] = [];
    const run = createFitRunner();
    await run(process.execPath, ["-e", script], { onLog: (line) => logs.push(line) });

    expect(logs).toEqual(["precompiling Turing", "sampler warning: low ESS"]);
  });

  it("flushes a final stderr line without a trailing newline", async () => {
    const run = createFitRunner();
    const result = await run(process.execPath, ["-e", "process.stderr.write('tail');"]);
    expect(result.stderr).toBe("tail\n");
    expect(result.code).toBe(0);
  });

  it("reports a spawn failure as code 1 with the message", async () => {
    const run = createFitRunner();
    const result = await run("/does/not/exist-mcmcjs", []);
    expect(result.code).toBe(1);
    expect(result.stderr.length).toBeGreaterThan(0);
  });

  it("kills the process on timeout and says so", async () => {
    const run = createFitRunner();
    const result = await run(process.execPath, ["-e", "setTimeout(() => {}, 60_000);"], {
      timeoutMs: 200,
    });
    expect(result.code).not.toBe(0);
    expect(result.stderr).toContain("timed out");
  });

  it("kills the process and reports cancelled when the signal aborts", async () => {
    const run = createFitRunner();
    const controller = new AbortController();
    const started = Date.now();
    setTimeout(() => controller.abort(), 100);
    const result = await run(process.execPath, ["-e", "setTimeout(() => {}, 60_000);"], {
      signal: controller.signal,
    });
    expect(result.cancelled).toBe(true);
    expect(result.code).not.toBe(0);
    // The kill is prompt, not the 60s the child would otherwise run.
    expect(Date.now() - started).toBeLessThan(5_000);
  });

  it("cancels immediately when the signal is already aborted", async () => {
    const run = createFitRunner();
    const result = await run(process.execPath, ["-e", "setTimeout(() => {}, 60_000);"], {
      signal: AbortSignal.abort(),
    });
    expect(result.cancelled).toBe(true);
  });
});
