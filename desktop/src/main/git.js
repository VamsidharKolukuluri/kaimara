'use strict';
// The little of git the status bar and sidebar show: the branch and which files changed.

const path = require('node:path');
const { capture } = require('./runner');
const { which } = require('./recipes');

/** Parses `git status --porcelain=v1 -b -z`. */
function parseStatus(out) {
  const parts = out.split('\0').filter(Boolean);
  let branch = null;
  const changed = [];
  for (let i = 0; i < parts.length; i++) {
    const p = parts[i];
    if (p.startsWith('## ')) {
      const head = p.slice(3);
      branch = head.startsWith('No commits yet on ') ? head.slice(18) : head.startsWith('HEAD (no branch)') ? 'detached' : head.split('...')[0];
      continue;
    }
    const code = p.slice(0, 2), file = p.slice(3);
    // A rename or copy is followed by the name it had before.
    if (code[0] === 'R' || code[0] === 'C') i++;
    changed.push({ path: file, code: code.trim() || '?' });
  }
  return { branch, changed };
}

/** { repo: true, branch, root, changed: [{ path, code }] } or { repo: false }. */
async function status(dir) {
  const git = which(['git']);
  if (!git) return { repo: false, missing: true };
  const top = await capture(git, ['-C', dir, 'rev-parse', '--show-toplevel'], { timeout: 8000 });
  if (top.status !== 0) return { repo: false };
  const r = await capture(git, ['-C', dir, 'status', '--porcelain=v1', '-b', '-z', '--untracked-files=all'], { timeout: 15000 });
  if (r.status !== 0) return { repo: false };
  return { repo: true, root: path.normalize(top.out.trim()), ...parseStatus(r.out) };
}

module.exports = { status, parseStatus };
