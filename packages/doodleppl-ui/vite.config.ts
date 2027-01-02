import { fileURLToPath } from "node:url";
import vue from "@vitejs/plugin-vue";
import { defineConfig } from "vite";
import cssInjectedByJsPlugin from "vite-plugin-css-injected-by-js";

// Two builds from one source. The default (npm) build emits ES modules with the
// editor split into a lazily loaded chunk; `--mode cdn` emits one self-contained
// IIFE file for script-tag consumers. Styles (including fonts) are inlined and
// injected by the chunk that owns them, so consumers never import CSS. Type
// declarations are emitted separately by `vue-tsc -p tsconfig.dts.json`.
export default defineConfig(({ mode }) => {
  const cdn = mode === "cdn";
  return {
    plugins: [
      // Only the canvas subtree renders inside the shadow root; compiling just those
      // SFCs in custom-element mode attaches their styles to the component so
      // defineCustomElement injects them there. Everything else teleports to the page
      // body and keeps its styles head-injected by cssInjectedByJsPlugin.
      vue({ features: { customElement: /(DoodleWidget|GraphEditor|GraphCanvas)\.vue$/ } }),
      cssInjectedByJsPlugin({
        relativeCSSInjection: !cdn,
        // Stringified into each chunk, so it must stay self-contained. The widget
        // renders entirely inside shadow roots, so the bundle CSS goes to a registry
        // that widget instances replay into those roots instead of polluting the
        // host document; src/widget/utils/shadowStyles.ts also re-registers the
        // font rules at document level, where browsers require them.
        injectCodeFunction: function doodlepplInjectCss(cssCode) {
          try {
            if (typeof document !== "undefined") {
              const g = globalThis as { __DOODLEPPL_CSS__?: string[] };
              g.__DOODLEPPL_CSS__ = g.__DOODLEPPL_CSS__ || [];
              g.__DOODLEPPL_CSS__.push(cssCode);
              document.dispatchEvent(new CustomEvent("doodleppl:css"));
            }
          } catch (e) {
            console.error("doodleppl css injection", e);
          }
        },
      }),
    ],
    resolve: {
      alias: {
        "@vue/devtools-api": fileURLToPath(new URL("./src/noDevtools.ts", import.meta.url)),
      },
    },
    // The npm build keeps process.env.NODE_ENV for consumer bundlers to define
    // (the same convention as Vue's esm-bundler builds); a script tag has no
    // bundler, so the IIFE must bake it in.
    define: {
      // The git ref this build came from, so the editor's Colab links point at a
      // branch that carries notebooks/. CI sets GITHUB_HEAD_REF on a pull request.
      __DOODLEPPL_REF__: JSON.stringify(
        process.env.GITHUB_HEAD_REF || process.env.GITHUB_REF_NAME || "main",
      ),
      ...(cdn ? { "process.env.NODE_ENV": JSON.stringify("production") } : {}),
    },
    build: {
      outDir: "dist",
      emptyOutDir: !cdn,
      assetsInlineLimit: 100_000_000,
      cssCodeSplit: !cdn,
      lib: cdn
        ? {
            entry: "src/cdn.ts",
            formats: ["iife"] as const,
            name: "__doodleppl",
            fileName: () => "doodleppl.global.js",
          }
        : {
            entry: { index: "src/index.ts", element: "src/element.ts" },
            formats: ["es"] as const,
            fileName: (_format, entryName) => `${entryName}.js`,
          },
      rollupOptions: cdn
        ? {}
        : {
            external: ["@mcmcjs/doodleppl"],
            output: { chunkFileNames: "chunks/[name]-[hash].js" },
          },
    },
  };
});
