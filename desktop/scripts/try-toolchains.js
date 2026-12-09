'use strict';
// Installs each named language into a scratch folder and runs it once. A check for people and
// for the build machines; the app does not use this file.   node scripts/try-toolchains.js python zig
const os = require('node:os');
const fs = require('node:fs');
const path = require('node:path');
const { Toolchains } = require('../src/main/toolchains');
const { which, candidates } = require('../src/main/recipes');
const { capture } = require('../src/main/runner');

const PROBE = { python: ['python', ['--version']], node: ['node', ['--version']], java: ['javac', ['-version']], go: ['go', ['version']], zig: ['zig', ['version']] };

(async () => {
  const dir = process.env.KAIMARA_TOOLCHAINS || fs.mkdtempSync(path.join(os.tmpdir(), 'kaimara-toolchains-'));
  const tc = new Toolchains(dir);
  let failed = 0;
  for (const tool of process.argv.slice(2)) {
    const t0 = Date.now();
    const r = await tc.install([tool], text => process.stdout.write(text.replace(/^/gm, '    ').replace(/    $/, '')));
    let line = r.ok ? '' : r.error;
    if (r.ok) {
      // Only Kaimara's folders are searched, so a copy the machine already has cannot answer.
      const env = { PATH: (await tc.binPaths()).join(path.delimiter), PATHEXT: process.env.PATHEXT };
      const [name, args] = PROBE[tool] || [tool, ['--version']];
      const found = which(candidates(name, process.platform), env, process.platform);
      const v = found ? await capture(found, args, { env: { ...process.env, ...tc.env() }, timeout: 60000 }) : null;
      line = v && v.status === 0 ? `${(v.out || v.err).trim().split(/\r?\n/)[0]}  (${found})` : `installed, but ${name} ${found ? 'did not run: ' + (v.err || v.out).trim() : 'was not found in ' + env.PATH}`;
      if (!v || v.status !== 0) r.ok = false;
    }
    if (!r.ok) failed++;
    console.log(`${r.ok ? 'OK  ' : 'FAIL'} ${tool.padEnd(7)} ${Math.round((Date.now() - t0) / 1000)}s  ${line}`);
  }
  process.exit(failed ? 1 : 0);
})();
