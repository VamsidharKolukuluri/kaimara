// Builds dist/ (the page) and resources/ (themes and tracers, shared with the Mac app's sources).
import { build } from 'esbuild';
import { cp, mkdir, rm, copyFile, readdir } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const repo = path.join(root, '..');
const at = (...p) => path.join(root, ...p);

await rm(at('dist'), { recursive: true, force: true });
await mkdir(at('dist', 'fonts'), { recursive: true });
await mkdir(at('build'), { recursive: true });

// One source of truth: themes, tracers and brand come from the Mac app's folders when they are
// present (a checkout of the whole repository), and from the copies kept here otherwise.
const shared = [
  [path.join(repo, 'Sources', 'Themes', 'Themes'), at('resources', 'themes')],
  [path.join(repo, 'Sources', 'Tracing', 'Resources'), at('resources', 'tracing')],
];
for (const [from, to] of shared) {
  if (!existsSync(from)) { if (!existsSync(to)) throw new Error(`missing ${from}`); continue; }
  await rm(to, { recursive: true, force: true });
  await cp(from, to, { recursive: true, filter: f => !/__pycache__|[/\\]build([/\\]|$)|\.class$/.test(f) });
}
const brand = path.join(repo, 'docs', 'brand');
if (existsSync(brand)) {
  await copyFile(path.join(brand, 'kaimara-icon.png'), at('build', 'icon.png'));
  await copyFile(path.join(brand, 'kaimara-wordmark.svg'), at('build', 'wordmark.svg'));
}

await build({
  entryPoints: [at('src', 'renderer', 'app.js')], outfile: at('dist', 'app.js'), bundle: true, format: 'iife', target: 'chrome130',
  minify: !process.argv.includes('--dev'), sourcemap: process.argv.includes('--dev') ? 'inline' : false, loader: { '.svg': 'text' }, logLevel: 'warning',
});
await copyFile(at('src', 'renderer', 'index.html'), at('dist', 'index.html'));
await copyFile(at('src', 'renderer', 'styles.css'), at('dist', 'app.css'));
await copyFile(at('node_modules', '@xterm', 'xterm', 'css', 'xterm.css'), at('dist', 'xterm.css'));

const fonts = at('node_modules', '@fontsource', 'jetbrains-mono', 'files');
const want = { 'jetbrains-mono-latin-400-normal.woff2': 'jetbrains-mono-400.woff2', 'jetbrains-mono-latin-700-normal.woff2': 'jetbrains-mono-700.woff2', 'jetbrains-mono-latin-400-italic.woff2': 'jetbrains-mono-400-italic.woff2' };
const have = new Set(await readdir(fonts));
for (const [from, to] of Object.entries(want)) {
  if (!have.has(from)) throw new Error(`font ${from} not found`);
  await copyFile(path.join(fonts, from), at('dist', 'fonts', to));
}
console.log('built dist/ and resources/');
