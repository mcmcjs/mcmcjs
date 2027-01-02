/**
 * Stands in for `@vue/devtools-api`, which Pinia imports. The real module reads
 * localStorage as soon as it loads, so the editor could not load where the browser
 * blocks storage.
 */
export function setupDevtoolsPlugin(): void {}
