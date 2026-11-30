import * as esbuild from 'esbuild';
// Options live in esbuild.options.mjs so the publish-time staleness gate
// (scripts/modules/web_assets.py) builds with exactly the same settings.
import { options } from './esbuild.options.mjs';

const watch = process.argv.includes('--watch');

if (watch) {
  const ctx = await esbuild.context(options);
  await ctx.watch();
  console.log('Watching for changes…');
} else {
  await esbuild.build(options);
}
