// @vitest-environment happy-dom
import { describe, expect, it } from "vitest";
import { attachInteractions } from "../src/dom/interactions";
import { tipAttr } from "../src/svg";

describe("cursor tooltip", () => {
  it("shows markup in axis and series labels as text", () => {
    const plugins: { hooks: Record<string, unknown> }[] = [];
    const series = [{ label: '<b id="s">p["a"] & q</b>', color: "red" }];
    attachInteractions(
      plugins as never,
      { tooltip: true },
      { series, xLabel: '<i id="x">x</i>', title: "t" },
    );
    const over = document.createElement("div");
    const u = {
      over,
      data: [[0], [1]],
      cursor: { idx: 0, left: 5, top: 5 },
    };
    for (const { hooks } of plugins) {
      (hooks.ready as ((u: unknown) => void) | undefined)?.(u);
      (hooks.setCursor as ((u: unknown) => void) | undefined)?.(u);
    }
    expect(over.textContent).toContain('<i id="x">x</i>: 0');
    expect(over.textContent).toContain('<b id="s">p["a"] & q</b>');
    expect(over.querySelector("b, i")).toBeNull();
  });
});

describe("tipAttr", () => {
  it("keeps quotes inside the attribute", () => {
    const host = document.createElement("div");
    const tip = 'p["a"] onmouseover="x()';
    host.innerHTML = `<p${tipAttr(tip)}></p>`;
    expect(host.querySelector("p")?.getAttributeNames()).toEqual(["data-tip"]);
    expect(host.querySelector("p")?.getAttribute("data-tip")).toBe(tip);
  });
});
