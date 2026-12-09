'use strict';
// The terminal panel's shell: a real pseudo-terminal, so full-screen programs, colours and
// Ctrl+C behave as they do in any terminal.

const fs = require('node:fs');
const { which } = require('./recipes');

/** The shell to start and its arguments. */
function shellFor(platform = process.platform, env = process.env) {
  if (platform === 'win32') {
    const found = which(['pwsh', 'powershell'], env, platform);
    return { file: found || 'powershell.exe', args: ['-NoLogo'] };
  }
  const candidates = [env.SHELL, '/bin/bash', '/usr/bin/bash', '/bin/sh'].filter(Boolean);
  const file = candidates.find(f => { try { return fs.statSync(f).isFile(); } catch { return false; } }) || '/bin/sh';
  // A login shell, so the PATH and version managers set up in the user's profile apply.
  return { file, args: /\/(ba|z|fi)?sh$/.test(file) ? ['-l'] : [] };
}

class Terminal {
  /** @param {{cwd: string, cols: number, rows: number, env: object, onData: (s: string) => void, onExit: (code: number) => void}} o */
  constructor(o) {
    const pty = require('@lydell/node-pty');
    const shell = shellFor();
    this.shell = shell.file;
    this.pty = pty.spawn(shell.file, shell.args, {
      name: 'xterm-256color', cols: Math.max(2, o.cols | 0), rows: Math.max(1, o.rows | 0), cwd: o.cwd,
      env: { ...o.env, TERM: 'xterm-256color', COLORTERM: 'truecolor', TERM_PROGRAM: 'Kaimara' },
    });
    this.pty.onData(o.onData);
    this.pty.onExit(e => { this.pty = null; o.onExit(e.exitCode); });
  }
  write(data) { if (this.pty) this.pty.write(data); }
  resize(cols, rows) { if (this.pty && cols > 1 && rows > 0) { try { this.pty.resize(cols | 0, rows | 0); } catch { /* it ended meanwhile */ } } }
  kill() { if (this.pty) { try { this.pty.kill(); } catch { /* already gone */ } this.pty = null; } }
}

module.exports = { Terminal, shellFor };
