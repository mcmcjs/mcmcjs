// The Julia driver and its environment are inlined as strings at build time (esbuild `text` loader).
declare module "*.jl" {
  const content: string;
  export default content;
}
declare module "*.toml" {
  const content: string;
  export default content;
}
