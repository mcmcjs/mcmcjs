import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

const SOURCE = `data:application/json,${encodeURIComponent('{"name":"rats","elements":[]}')}`;
const NAMED = `db-local-${SOURCE.replace(/[^a-zA-Z0-9-_]/g, "")}`;

/** A localStorage stand-in that holds `limit` characters and lists its keys as properties. */
function fakeStorage(limit = Number.POSITIVE_INFINITY) {
  const methods = {
    getItem: (key: string) => store[key] ?? null,
    removeItem: (key: string) => {
      delete store[key];
    },
    setItem: (key: string, value: string) => {
      const used = Object.entries({ ...store, [key]: value })
        .flat()
        .join("").length;
      if (used > limit) throw new Error("QuotaExceededError");
      store[key] = value;
    },
  };
  const store: Record<string, string> = Object.create(methods);
  return store as unknown as Storage;
}

describe("storage", () => {
  beforeEach(() => {
    vi.resetModules();
    vi.spyOn(console, "warn").mockImplementation(() => undefined);
  });
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  const load = () => import("../src/widget/utils/storage");

  it("keeps the values a full localStorage refuses", async () => {
    const backing = fakeStorage(10);
    vi.stubGlobal("localStorage", backing);
    const { storage } = await load();
    storage.setItem("a", "old");
    storage.setItem("a", "a longer value");
    expect(storage.getItem("a")).toBe("a longer value");
    expect(backing.getItem("a")).toBe("old");
    storage.setItem("a", "new");
    expect(backing.getItem("a")).toBe("new");
    expect(storage.getItem("a")).toBe("new");
  });

  it("works when localStorage is blocked", async () => {
    vi.stubGlobal(
      "localStorage",
      new Proxy({} as Storage, {
        get: () => {
          throw new Error("SecurityError");
        },
      }),
    );
    const { sourcePrefix, storage } = await load();
    sourcePrefix("local", SOURCE);
    storage.setItem("a", "1");
    expect(storage.getItem("a")).toBe("1");
    storage.removeItem("a");
    expect(storage.getItem("a")).toBeNull();
  });

  it("keeps the prefix of a named or linked graph", async () => {
    vi.stubGlobal("localStorage", fakeStorage());
    const { sourcePrefix } = await load();
    expect(sourcePrefix("model", "rats")).toBe("db-model-rats");
    expect(sourcePrefix("local", "/models/rats.json")).toBe("db-local-modelsratsjson");
  });

  it("moves entries stored under the document to its short prefix in a full storage", async () => {
    const limit = `${NAMED}-projects[]${NAMED}-graph-g1{}`.length;
    const backing = fakeStorage(limit);
    backing.setItem(`${NAMED}-projects`, "[]");
    backing.setItem(`${NAMED}-graph-g1`, "{}");
    vi.stubGlobal("localStorage", backing);
    const { sourcePrefix } = await load();
    const prefix = sourcePrefix("local", SOURCE);
    expect(prefix.length).toBeLessThan(30);
    expect(sourcePrefix("local", `${SOURCE}%20`)).not.toBe(prefix);
    expect(Object.keys(backing).sort()).toEqual([`${prefix}-graph-g1`, `${prefix}-projects`]);
  });
});
