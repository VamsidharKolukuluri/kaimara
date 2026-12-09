'use strict';
// Languages Kaimara installs itself, into its own folder, when Run finds one missing.
// As on the Mac, the work is done by mise (https://mise.jdx.dev), downloaded on first use and
// pointed only at Kaimara's folder: a mise the user already has, and the rest of the computer,
// are left alone.

const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { capture, killTree } = require('./runner');

/** Tool (as the recipes name it) -> what to install, in mise's registry names. Only installs tried on both systems. */
const MANAGED = {
  python: ['python'], node: ['node'], npx: ['node'], javac: ['java'], java: ['java'], go: ['go'], zig: ['zig'],
};
const NAMES = { python: 'Python', node: 'Node.js', java: 'Java', go: 'Go', zig: 'Zig' };

class Toolchains {
  constructor(dir, platform = process.platform, arch = process.arch) {
    this.dir = dir; this.platform = platform; this.arch = arch; this.paths = null; this.child = null;
  }

  get mise() { return path.join(this.dir, 'mise', 'bin', this.platform === 'win32' ? 'mise.exe' : 'mise'); }
  get hasMise() { return fs.existsSync(this.mise); }

  /**
   * Where mise is downloaded from for this machine: the current release, by its version.
   * (The site's `mise-latest-…` names are not kept current and an old mise cannot install
   * newer Python builds, so they are only the fallback when the version cannot be read.)
   */
  async url() {
    const os = this.platform === 'win32' ? 'windows' : 'linux';
    const arch = this.arch === 'arm64' ? 'arm64' : 'x64';
    const ext = this.platform === 'win32' ? 'zip' : 'tar.gz';
    try {
      const res = await fetch('https://mise.jdx.dev/VERSION');
      const v = res.ok ? (await res.text()).trim() : '';
      if (/^\d{4}\.\d{1,2}\.\d{1,3}$/.test(v)) return `https://mise.jdx.dev/v${v}/mise-v${v}-${os}-${arch}.${ext}`;
    } catch { /* offline or the site changed: try the fallback, which reports the failure if there is one */ }
    return `https://mise.jdx.dev/mise-latest-${os}-${arch}.${ext}`;
  }

  /** mise run against Kaimara's folder only. Rust's rustup and cargo homes stay inside too. */
  env(base = process.env) {
    const d = sub => path.join(this.dir, sub);
    return { ...base, MISE_DATA_DIR: d('data'), MISE_CACHE_DIR: d('cache'), MISE_CONFIG_DIR: d('config'), MISE_STATE_DIR: d('state'),
      MISE_RUSTUP_HOME: d(path.join('data', 'rustup')), MISE_CARGO_HOME: d(path.join('data', 'cargo')), MISE_YES: '1',
      MISE_GLOBAL_CONFIG_FILE: path.join(d('config'), 'config.toml'), MISE_TRUSTED_CONFIG_PATHS: d('config') };
  }

  /** What a missing tool needs installed, or [] when Kaimara cannot install it. */
  managed(tool) { return MANAGED[tool] || []; }
  name(tools) { return tools.map(t => NAMES[t] || t).join(' and '); }
  installed(tool) { try { return fs.readdirSync(path.join(this.dir, 'data', 'installs', tool)).length > 0; } catch { return false; } }

  /** The folders of the programs Kaimara has installed, to be searched after the user's own PATH. */
  async binPaths() {
    if (this.paths) return this.paths;
    if (!this.hasMise) return (this.paths = []);
    const r = await capture(this.mise, ['bin-paths'], { env: this.env(), cwd: this.dir, timeout: 20000 });
    this.paths = r.status === 0 ? r.out.split(/\r?\n/).map(s => s.trim()).filter(Boolean) : [];
    return this.paths;
  }

  /** PATH with Kaimara's languages appended: what the user installed themselves wins. */
  async pathWith(base = process.env) {
    const extra = await this.binPaths();
    const key = Object.keys(base).find(k => k.toUpperCase() === 'PATH') || 'PATH';
    return { ...base, [key]: [base[key] || '', ...extra].filter(Boolean).join(path.delimiter) };
  }

  async download(onData) {
    if (this.hasMise) return;
    onData('Getting the installer (mise)…\n');
    fs.mkdirSync(this.dir, { recursive: true });
    const archive = path.join(this.dir, this.platform === 'win32' ? 'mise.zip' : 'mise.tar.gz');
    const res = await fetch(await this.url(), { redirect: 'follow' });
    if (!res.ok) throw new Error(`The installer could not be downloaded (${res.status}). Is this computer online?`);
    fs.writeFileSync(archive, Buffer.from(await res.arrayBuffer()));
    // tar reads both kinds of archive, and ships with Windows 10 and later.
    const r = await capture('tar', ['-xf', archive, '-C', this.dir], { timeout: 120000 });
    fs.rmSync(archive, { force: true });
    if (r.status !== 0 || !this.hasMise) throw new Error(`The installer could not be unpacked. ${r.err.trim()}`);
    if (this.platform !== 'win32') fs.chmodSync(this.mise, 0o755);
  }

  /**
   * Downloads `tools` (registry names) at their newest release. Output is streamed; resolves to
   * { ok } or { ok: false, error }. `stop()` ends it.
   */
  async install(tools, onData) {
    this.installing = true; this.stopped = false;
    try {
      await this.download(onData);
      if (this.stopped) return { ok: false, error: 'Stopped.' };
      onData(`Installing ${this.name(tools)} into Kaimara's own folder…\n`);
      const status = await new Promise((resolve, reject) => {
        const child = this.child = spawn(this.mise, ['use', '-g', ...tools.map(t => `${t}@latest`)],
          { env: { ...this.env(), MISE_COLOR: '0', NO_COLOR: '1' }, cwd: this.dir, windowsHide: true, detached: this.platform !== 'win32' });
        child.stdout.on('data', d => onData(d.toString('utf8')));
        child.stderr.on('data', d => onData(d.toString('utf8')));
        child.on('error', reject);
        child.on('close', resolve);
      });
      this.child = null; this.paths = null;
      if (this.stopped) return { ok: false, error: 'Stopped.' };
      return status === 0 ? { ok: true } : { ok: false, error: `The install did not finish (exit ${status}).` };
    } catch (e) {
      this.child = null;
      return { ok: false, error: e.message };
    } finally { this.stopped = false; this.installing = false; }
  }

  /** Ends an install in progress; does nothing otherwise. */
  stop() { if (!this.installing) return; this.stopped = true; killTree(this.child); }
}

module.exports = { Toolchains, MANAGED };
