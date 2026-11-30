/**
 * Single source of truth for the web-viewer esbuild options.
 *
 * Shared by `esbuild.config.mjs` (the real build) and the staleness gate in
 * `scripts/modules/web_assets.py`, which rebuilds with these exact options to a
 * temp outfile and byte-compares against the committed `assets/web/bundle.js`.
 * If the two kept separate option copies the gate could pass while the real
 * build produced different output.
 */

/** @type {import('esbuild').BuildOptions} */
export const options = {
  entryPoints: ['assets/web/index.js'],
  outfile: 'assets/web/bundle.js',
  bundle: true,
  format: 'iife',
  target: 'es2020',
  // No minify or sourcemap — matches the current plain-JS setup.
  // Developers read bundle.js directly during debugging.
  minify: false,
  sourcemap: false,
  logLevel: 'info',
};
