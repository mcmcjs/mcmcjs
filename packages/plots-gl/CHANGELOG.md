# @mcmcjs/plots-gl

## 0.2.20

### Patch Changes

- Updated dependencies [8c8818e]
- Updated dependencies [dc8cccb]
- Updated dependencies [a73cb74]
  - @mcmcjs/core@0.14.4
  - @mcmcjs/plots@0.8.11

## 0.2.19

### Patch Changes

- Updated dependencies [7020536]
  - @mcmcjs/diagnostics@0.9.1
  - @mcmcjs/plots@0.8.10

## 0.2.18

### Patch Changes

- Updated dependencies [1b06cff]
  - @mcmcjs/core@0.14.3
  - @mcmcjs/plots@0.8.9

## 0.2.17

### Patch Changes

- Updated dependencies [af6e349]
  - @mcmcjs/core@0.14.2
  - @mcmcjs/plots@0.8.8

## 0.2.16

### Patch Changes

- Updated dependencies [ffda437]
  - @mcmcjs/core@0.14.1
  - @mcmcjs/plots@0.8.7

## 0.2.15

### Patch Changes

- Updated dependencies [8486d73]
  - @mcmcjs/core@0.14.0
  - @mcmcjs/plots@0.8.6

## 0.2.14

### Patch Changes

- Updated dependencies [7aad78a]
  - @mcmcjs/core@0.13.1
  - @mcmcjs/plots@0.8.5

## 0.2.13

### Patch Changes

- Updated dependencies [3a92e43]
  - @mcmcjs/core@0.13.0
  - @mcmcjs/plots@0.8.4

## 0.2.12

### Patch Changes

- Updated dependencies [d802b67]
- Updated dependencies [d802b67]
  - @mcmcjs/diagnostics@0.9.0
  - @mcmcjs/plots@0.8.3

## 0.2.11

### Patch Changes

- Updated dependencies [c7139a3]
- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
- Updated dependencies [2ac2ead]
  - @mcmcjs/diagnostics@0.8.0
  - @mcmcjs/plots@0.8.2
  - @mcmcjs/core@0.12.0

## 0.2.10

### Patch Changes

- Updated dependencies [60ee073]
- Updated dependencies [eaae25c]
- Updated dependencies [60ee073]
  - @mcmcjs/core@0.11.0
  - @mcmcjs/diagnostics@0.7.0
  - @mcmcjs/plots@0.8.1

## 0.2.9

### Patch Changes

- Updated dependencies [ce4801f]
- Updated dependencies [ce4801f]
- Updated dependencies [ce4801f]
  - @mcmcjs/core@0.10.0
  - @mcmcjs/diagnostics@0.6.0
  - @mcmcjs/plots@0.8.0

## 0.2.8

### Patch Changes

- Updated dependencies [c29759c]
- Updated dependencies [c29759c]
- Updated dependencies [c29759c]
  - @mcmcjs/core@0.9.0
  - @mcmcjs/diagnostics@0.5.0
  - @mcmcjs/plots@0.7.0

## 0.2.7

### Patch Changes

- Updated dependencies [6c68892]
  - @mcmcjs/plots@0.6.3

## 0.2.6

### Patch Changes

- Updated dependencies [3376401]
  - @mcmcjs/core@0.8.0
  - @mcmcjs/plots@0.6.2

## 0.2.5

### Patch Changes

- @mcmcjs/plots@0.6.1

## 0.2.4

### Patch Changes

- Updated dependencies [7d83dc5]
  - @mcmcjs/plots@0.6.0

## 0.2.3

### Patch Changes

- Updated dependencies [b361256]
- Updated dependencies [8b3551f]
  - @mcmcjs/plots@0.5.0

## 0.2.2

### Patch Changes

- Updated dependencies [824bf3c]
- Updated dependencies [cd96f4d]
- Updated dependencies [84cfd6b]
  - @mcmcjs/core@0.7.0
  - @mcmcjs/plots@0.4.2

## 0.2.1

### Patch Changes

- @mcmcjs/plots@0.4.1

## 0.2.0

### Minor Changes

- eba4666: Add per-chain visibility to the WebGL renderers. `GlPlotHandle` gains `setChainVisible(chain, show)` and `GlMountOptions` gains `hiddenChains`, so a host can drive click-to-toggle chain legends over the 3D scatter, SPLOM, and parallel-coordinates plots and set the initial hidden set. Toggling a chain hides every series that belongs to it across all SPLOM cells.

### Patch Changes

- Updated dependencies [d136f5e]
  - @mcmcjs/plots@0.4.0

## 0.1.0

### Minor Changes

- b758943: New package: interactive WebGL renderers backed by regl (an optional peer). `mountScatter3d` (orbit-camera 3D point cloud with hover hit-testing), `mountSplom` (Canvas2D KDE diagonal + correlation cells with a WebGL lower-triangle scatter), and `mountParallelCoords` (GPU polylines with pan/zoom over axis indices) each mount into a DOM element and return a `GlPlotHandle`. The pure mat4 camera helpers (`mat4Perspective`, `mat4LookAt`, `mat4Multiply`, `projectPt`) are exported and unit-tested; regl is loaded via dynamic import or an injected `{ regl }` factory and never bundled.

### Patch Changes

- Updated dependencies [e2a349c]
- Updated dependencies [e2a349c]
- Updated dependencies [e2a349c]
- Updated dependencies [d76de33]
- Updated dependencies [25f73ff]
- Updated dependencies [af59faf]
- Updated dependencies [41b85d6]
- Updated dependencies [0af8047]
- Updated dependencies [14156c3]
- Updated dependencies [e14778c]
- Updated dependencies [c017f6b]
- Updated dependencies [5e84c07]
- Updated dependencies [d62059c]
- Updated dependencies [521ee6c]
- Updated dependencies [0af8047]
  - @mcmcjs/core@0.6.0
  - @mcmcjs/diagnostics@0.4.0
  - @mcmcjs/plots@0.3.0
