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
    // The first letter is what is staged for the next commit, the second what is not yet.
    const untracked = code === '??';
    changed.push({ path: file, code: code.trim() || '?', staged: !untracked && code[0] !== ' ', unstaged: untracked || code[1] !== ' ' });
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

async function git(dir, args, timeout = 30000) {
  const program = which(['git']);
  if (!program) return { status: 127, out: '', err: 'git is not installed.' };
  return capture(program, ['-C', dir, ...args], { timeout });
}
const failure = r => ({ error: (r.err || r.out).trim().split(/\r?\n/).slice(0, 6).join('\n') || 'git did not say why.' });

/** Marks files to go into the next commit. */
async function stage(dir, paths) {
  const r = await git(dir, ['add', '--', ...paths]);
  return r.status === 0 ? { ok: true } : failure(r);
}

/** Takes files back out of the next commit, leaving their contents alone. */
async function unstage(dir, paths) {
  let r = await git(dir, ['restore', '--staged', '--', ...paths]);
  // Before the first commit there is nothing to restore from.
  if (r.status !== 0) r = await git(dir, ['rm', '--cached', '-q', '-r', '--', ...paths]);
  return r.status === 0 ? { ok: true } : failure(r);
}

/** Commits what is staged; with `all`, everything that changed. */
async function commit(dir, message, all) {
  if (!message.trim()) return { error: 'Write a message first.' };
  if (all) { const a = await git(dir, ['add', '-A']); if (a.status !== 0) return failure(a); }
  const r = await git(dir, ['commit', '-m', message.trim()], 60000);
  if (r.status === 0) return { ok: true };
  const text = r.err + r.out;
  if (/user\.email|user\.name|Please tell me who you are/i.test(text)) {
    return { error: 'git does not know who you are yet. Tell it once, in a terminal:\n  git config --global user.name "Your Name"\n  git config --global user.email "you@example.com"' };
  }
  return failure(r);
}

module.exports = { status, parseStatus, stage, unstage, commit };
