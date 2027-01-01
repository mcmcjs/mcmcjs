# @mcmcjs/plots

## 0.8.11

### Patch Changes

- Updated dependencies [8c8818e]
- Updated dependencies [855c0ef]
- Updated dependencies [dc8cccb]
- Updated dependencies [a73cb74]
  - @mcmcjs/core@0.14.4
  - @mcmcjs/charts@0.7.1

## 0.8.10

### Patch Changes

- Updated dependencies [7020536]
  - @mcmcjs/diagnostics@0.9.1

## 0.8.9

### Patch Changes

- Updated dependencies [1b06cff]
  - @mcmcjs/core@0.14.3

## 0.8.8

### Patch Changes

- Updated dependencies [af6e349]
  - @mcmcjs/core@0.14.2

## 0.8.7

### Patch Changes

- Updated dependencies [ffda437]
  - @mcmcjs/core@0.14.1

## 0.8.6

### Patch Changes

- Updated dependencies [8486d73]
  - @mcmcjs/core@0.14.0

## 0.8.5

### Patch Changes

- Updated dependencies [7aad78a]
  - @mcmcjs/core@0.13.1

## 0.8.4

### Patch Changes

- Updated dependencies [3a92e43]
  - @mcmcjs/core@0.13.0

## 0.8.3

### Patch Changes

- d802b67: A forest row from a single-chain run is no longer flagged as converged. Only a variable that never moves is excused from having an R-hat; one chain leaves R-hat undefined for an unrelated reason, and marking it converged painted an untested run green.
- Updated dependencies [d802b67]
  - @mcmcjs/diagnostics@0.9.0

## 0.8.2

### Patch Changes

- 2ac2ead: Stop flagging a variable with no variation in the forest plot's R-hat column: a recovered discrete latent has no R-hat to fail, so it now reads `n/a` rather than wearing a warning
- Updated dependencies [c7139a3]
- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
  - @mcmcjs/diagnostics@0.8.0
  - @mcmcjs/core@0.12.0

## 0.8.1

### Patch Changes

- Updated dependencies [60ee073]
- Updated dependencies [eaae25c]
- Updated dependencies [60ee073]
  - @mcmcjs/core@0.11.0
  - @mcmcjs/diagnostics@0.7.0

## 0.8.0

### Minor Changes

- ce4801f: Add the loo-pit plot kind: the PIT ECDF against the uniform diagonal with a simultaneous confidence band, for calibration checking.

### Patch Changes

- Updated dependencies [ce4801f]
- Updated dependencies [ce4801f]
  - @mcmcjs/core@0.10.0
  - @mcmcjs/diagnostics@0.6.0

## 0.7.0

### Minor Changes

- c29759c: Add predictive-check plot kinds: ppc-density (replicate densities behind the observed density) and ppc-stat (a test statistic across replicates with the observed value and one-sided p-value), rendered to terminal, SVG, and HTML.

### Patch Changes

- Updated dependencies [c29759c]
- Updated dependencies [c29759c]
  - @mcmcjs/core@0.9.0
  - @mcmcjs/diagnostics@0.5.0

## 0.6.3

### Patch Changes

- 6c68892: Corner-plot contours compute their 2-D KDE by linear binning plus a separable truncated-Gaussian convolution, the same construction as the reference KDE library, cutting an 8-variable corner from tens of seconds to under half a second.

## 0.6.2

### Patch Changes

- Updated dependencies [3376401]
  - @mcmcjs/core@0.8.0

## 0.6.1

### Patch Changes

- Updated dependencies [5291463]
  - @mcmcjs/charts@0.7.0

## 0.6.0

### Minor Changes

- 7d83dc5: The violin, chain-intervals, pair, splom, and parallel-coordinates builders accept `chainIds`, keying chain labels and colors to chain identity rather than array position, so a plot over a chain subset keeps each chain's original number and color.

## 0.5.0

### Minor Changes

- b361256: Corner (pair) plots modeled on PairPlots.jl: cornerData builds an N x N grid with layered bodies (filtered scatter, hexbin, 2-D histogram, sigma-mass KDE contours, filled contours, trend lines, correlations, truth lines, bands) and diagonals (histogram, step histogram, KDE, quantile lines, median-with-errors titles), with ESS-driven bandwidths and bins, tiered defaults by series count, and SVG, terminal, and HTML renderers.
- 8b3551f: The SVG plot kinds (pair, forest, violin, chain intervals, splom, parallel coordinates, diagnostics heatmap, corner, and the SVG fallbacks) are now hover-explorable via data-tip marks and theme-responsive via --mcmc CSS variables; HTML exports ship both palettes, follow the system scheme with a data-theme override, theme the uPlot axes, and inline the tooltip runtime.

### Patch Changes

- Updated dependencies [b361256]
- Updated dependencies [8b3551f]
  - @mcmcjs/charts@0.6.0

## 0.4.2

### Patch Changes

- Updated dependencies [824bf3c]
- Updated dependencies [cd96f4d]
- Updated dependencies [84cfd6b]
  - @mcmcjs/core@0.7.0

## 0.4.1

### Patch Changes

- Updated dependencies [95f5e5a]
  - @mcmcjs/charts@0.5.0

## 0.4.0

### Minor Changes

- d136f5e: Carry chain identity into specs and move reference guides into a tagged channel. The per-chain `*Data` builders (`traceData`, `densityData`, `rankData`, `autocorrData`, `ecdfData`, `cumulativeMeanData`) accept an optional `chainIds`, so a caller that subsets chains keeps stable per-chain color and label; the uPlot spec builders now key color and label to chain identity rather than array position. `UplotSpec` gains a `refLines` channel and `UplotSeriesSpec` a `role: "chain"` tag: rank, autocorrelation, and running-R-hat specs now emit their guide lines (uniform, zero, 1.00/1.05) as `refLines` drawn by a plugin instead of trailing data series, so every data series is a real chain. The self-contained HTML export draws `refLines` via a draw plugin.

### Patch Changes

- Updated dependencies [8981a57]
- Updated dependencies [27d8e76]
  - @mcmcjs/charts@0.4.0

## 0.3.0

### Minor Changes

- 14156c3: Add violin, chain-intervals, and chain-intervals-all plots (terminal, SVG, and HTML). `violinData` reuses the density bandwidth for a peak-normalized KDE band per chain; `chainIntervalsData` and `chainIntervalsAllData` build per-chain and pooled q5/q25/q50/q75/q95 interval rows.
- e14778c: Add the parallel-coordinates plot: `parallelCoordsData` builds per-variable axis bounds and one capped, subsampled polyline per draw; `renderParallelCoordsSVG` draws the axes and chain-colored polylines and `renderParallelCoordsTerminal` prints a per-variable min/mean/max summary.
- c017f6b: Add the ecdf, cumulative-mean, and running-rhat plots (terminal, SVG, and interactive HTML). `ecdfData`, `cumulativeMeanData`, and `runningRhatData` build the data; running-rhat reuses the basic split-R-hat from `@mcmcjs/diagnostics` over an increasing prefix of draws.
- 5e84c07: Pair plots support an optional color-by-variable: `pairData(samples, x, y, { colorVar })` attaches a per-point color channel and `renderPairSVG` shades points through the viridis colormap with a gradient legend (color-by-chain remains the default).
- d62059c: Add the 3D scatter data builder: `scatter3dData(samples, varX, varY, varZ, opts?)` computes the global bounding box over all chains and subsamples each chain (even-stride, endpoints kept) to a per-chain cap, storing both raw draws (for tooltips) and NDC [-1, 1] draws (for WebGL projection and hit-testing) as plain serializable arrays.
- 521ee6c: Add the SPLOM (scatter-plot matrix): `splomData` builds an N x N grid with per-variable 1-D KDE diagonals, upper-triangle Pearson/Spearman correlations, and lower-triangle joint draws; `renderSplomSVG` draws the grid (KDE, correlation-tinted cells, chain-colored scatter) and `renderSplomTerminal` prints a compact correlation matrix.
- 0af8047: Add summary-table and diagnostics-heatmap views (terminal, SVG, and HTML). `summaryTableData` builds a full per-variable diagnostic row (mean, std, MCSE, quantiles, summed IMSE ESS, bulk/tail ESS, R-hat, classic split-R-hat, Geweke z, HDI); `diagnosticsHeatmapData` scores each variable across seven metrics and pre-colors the cells on a green/amber/red ramp.

### Patch Changes

- Updated dependencies [5e84c07]
- Updated dependencies [e2a349c]
- Updated dependencies [e2a349c]
- Updated dependencies [e2a349c]
- Updated dependencies [d76de33]
- Updated dependencies [25f73ff]
- Updated dependencies [af59faf]
- Updated dependencies [41b85d6]
- Updated dependencies [0af8047]
  - @mcmcjs/charts@0.3.0
  - @mcmcjs/core@0.6.0
  - @mcmcjs/diagnostics@0.4.0

## 0.2.0

### Minor Changes

- 43fd233: Add an interactive HTML backend. `buildHtmlDocument(data)` emits a single self-contained, offline-capable HTML file with the MIT-licensed uPlot bundle and CSS inlined, the plot specs embedded as JSON, and a bootstrap that rehydrates them into pan/zoom charts with per-plot PNG/SVG export. `htmlItemFor` builds function-free uPlot specs for the line/bar/step kinds and embeds existing SVG for forest and pair.

### Patch Changes

- Updated dependencies [4b38323]
  - @mcmcjs/charts@0.2.0

## 0.1.0

### Minor Changes

- cee37af: Add density and histogram plots. `densityData` computes a per-chain Gaussian KDE (Silverman bandwidth) over a shared grid; `histogramData` bins pooled draws with Freedman-Diaconis bin selection. `renderDensityTerminal` draws overlaid per-chain curves and `renderHistogramTerminal` draws filled columns, both through the `@mcmcjs/charts` engine.
- 0921877: Add the energy diagnostic plot (HMC/NUTS). `energyData` builds the centered marginal-energy and energy-transition distributions on shared bins plus per-chain E-BFMI from the `hamiltonian_energy` sampler stat; `renderEnergyTerminal` and `renderEnergySVG` overlay the two curves and report the E-BFMI.
- 22f607a: New package: a dependency-free plotting layer over `@mcmcjs/core` and `@mcmcjs/diagnostics`. It turns a `Samples` set into renderer-agnostic plot data (`traceData`, `forestData`) and renders it; the first renderer is a terminal one (Unicode braille trace lines with an ASCII fallback, and forest interval rows with HDI/IQR and convergence highlighting). Color is injected by the caller so the package itself stays dependency-free.
- e9cd91b: Add the pair (joint) plot: `pairData` pools two variables' draws with chain and divergence labels; `renderPairTerminal` draws a chain-colored scatter and `renderPairSVG` draws scatter points with divergent transitions highlighted in red (thinning dense runs while keeping every divergence).
- b382de5: Add rank and autocorrelation plots. `rankData` bins pooled average-ranks per chain (uniform bars indicate good mixing); `autocorrData` returns each chain's ACF via `@mcmcjs/diagnostics`. `renderRankTerminal` draws a per-chain sparkline and `renderAutocorrTerminal` draws decaying per-chain lines.
- af55da5: Add `renderRankSVG` (a stepped per-chain rank outline with a uniform-expectation reference line), completing the SVG renderer set so it matches the terminal set.
- 3b8c131: Add SVG renderers for trace, density, histogram, autocorrelation, and forest plots (`renderTraceSVG`, etc.), producing standalone publication-quality vector figures from the same plot data the terminal renderers use. Re-exports `stackSvg` for composing multiple figures.

### Patch Changes

- f61cb7b: Render the terminal plots through the new `@mcmcjs/charts` engine (shared canvas, scales, and frame) rather than bespoke per-plot code. No change to plot output.
- Updated dependencies [f61cb7b]
- Updated dependencies [3b8c131]
- Updated dependencies [b382de5]
  - @mcmcjs/charts@0.1.0
  - @mcmcjs/diagnostics@0.3.0
