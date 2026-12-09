'use strict';
// Reading folders and files for the sidebar and the editor.

const fs = require('node:fs');
const fsp = require('node:fs/promises');
const path = require('node:path');

/** Folders never listed: they are large and not the user's own writing. */
const HIDDEN = new Set(['.git', 'node_modules', '.DS_Store', '__pycache__', '.build', '.venv', 'venv', '.mypy_cache', '.pytest_cache', '.idea', 'target', '.gradle']);
const MAX_FILE = 5 * 1024 * 1024;

/** One level of a folder: folders first, then files, each by name without regard to case. */
async function list(dir) {
  const entries = await fsp.readdir(dir, { withFileTypes: true });
  const out = [];
  for (const e of entries) {
    if (HIDDEN.has(e.name)) continue;
    let isDir = e.isDirectory();
    if (e.isSymbolicLink()) { try { isDir = (await fsp.stat(path.join(dir, e.name))).isDirectory(); } catch { continue; } }
    out.push({ name: e.name, path: path.join(dir, e.name), dir: isDir });
  }
  const cmp = new Intl.Collator(undefined, { numeric: true, sensitivity: 'base' }).compare;
  return out.sort((a, b) => (a.dir === b.dir ? cmp(a.name, b.name) : a.dir ? -1 : 1));
}

/** A text file's contents, or why it cannot be edited. */
async function read(file) {
  const st = await fsp.stat(file);
  if (st.isDirectory()) return { error: 'This is a folder.' };
  if (st.size > MAX_FILE) return { error: `This file is ${(st.size / 1048576).toFixed(1)} MB. Kaimara opens files up to 5 MB.` };
  const buf = await fsp.readFile(file);
  if (buf.subarray(0, 8000).includes(0)) return { error: 'This file is not text.' };
  const text = buf.toString('utf8');
  // Keep the file's own line endings when it is saved again.
  const crlf = /\r\n/.test(text);
  return { text: crlf ? text.replace(/\r\n/g, '\n') : text, crlf, mtime: st.mtimeMs };
}

/** Saves through a temporary file beside the target, so a crash never leaves half a file. */
async function write(file, text, crlf) {
  const data = crlf ? text.replace(/\r?\n/g, '\r\n') : text;
  const tmp = path.join(path.dirname(file), `.${path.basename(file)}.kaimara-${process.pid}.tmp`);
  let mode;
  try { mode = (await fsp.stat(file)).mode; } catch { mode = undefined; }
  try {
    await fsp.writeFile(tmp, data, { encoding: 'utf8', mode });
    await fsp.rename(tmp, file);
  } catch (e) {
    await fsp.rm(tmp, { force: true });
    // Some folders (network shares, odd permissions) refuse the rename: write in place.
    if (e.code === 'EPERM' || e.code === 'EXDEV' || e.code === 'EACCES') await fsp.writeFile(file, data, 'utf8'); else throw e;
  }
  return { mtime: (await fsp.stat(file)).mtimeMs };
}

/** Every file under `root` (for Go to File), at most `limit`, as paths relative to it. */
async function walk(root, limit = 5000) {
  const out = [];
  const queue = [root];
  while (queue.length && out.length < limit) {
    const dir = queue.shift();
    let entries;
    try { entries = await fsp.readdir(dir, { withFileTypes: true }); } catch { continue; }
    for (const e of entries) {
      if (HIDDEN.has(e.name) || e.name.startsWith('.git')) continue;
      const full = path.join(dir, e.name);
      if (e.isDirectory()) queue.push(full);
      else if (e.isFile()) { out.push(path.relative(root, full)); if (out.length >= limit) break; }
    }
  }
  return out.sort();
}

/**
 * Lines containing `query` (letter case ignored unless it has a capital) in the text files
 * under `root`. At most `limit` matches; big and binary files are passed over.
 */
async function search(root, query, limit = 300) {
  const out = [];
  if (!query) return { matches: out, more: false };
  const exact = /[A-Z]/.test(query);
  const needle = exact ? query : query.toLowerCase();
  for (const rel of await walk(root, 20000)) {
    const full = path.join(root, rel);
    let buf;
    try {
      if ((await fsp.stat(full)).size > 1024 * 1024) continue;
      buf = await fsp.readFile(full);
    } catch { continue; }
    if (buf.subarray(0, 4000).includes(0)) continue;
    const text = buf.toString('utf8');
    if (!(exact ? text : text.toLowerCase()).includes(needle)) continue;
    const lines = text.split(/\r?\n/);
    for (let i = 0; i < lines.length; i++) {
      const col = (exact ? lines[i] : lines[i].toLowerCase()).indexOf(needle);
      if (col < 0) continue;
      const start = Math.max(0, col - 40);
      out.push({ file: rel, line: i + 1, col: col + 1, text: (start ? '…' : '') + lines[i].slice(start, col + needle.length + 120).trim() });
      if (out.length >= limit) return { matches: out, more: true };
    }
  }
  return { matches: out, more: false };
}

function firstLine(file) {
  try {
    const fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(256);
    const n = fs.readSync(fd, buf, 0, 256, 0);
    fs.closeSync(fd);
    return buf.subarray(0, n).toString('utf8').split(/\r?\n/)[0];
  } catch { return ''; }
}

/** A name that is one path component and nothing else. */
function validName(name) {
  return typeof name === 'string' && name.trim() !== '' && name !== '.' && name !== '..' && !/[\\/\0]/.test(name) && !(process.platform === 'win32' && /[<>:"|?*]/.test(name));
}

/** Makes an empty file or a folder; refuses to replace anything. */
async function create(dir, name, isDir) {
  if (!validName(name)) return { error: 'That name can\'t be used.' };
  const target = path.join(dir, name.trim());
  try {
    if (isDir) await fsp.mkdir(target); else await fsp.writeFile(target, '', { flag: 'wx' });
    return { path: target };
  } catch (e) { return { error: e.code === 'EEXIST' ? `${name.trim()} already exists.` : e.message }; }
}

/** Renames within the same folder; refuses to replace anything. */
async function rename(from, name) {
  if (!validName(name)) return { error: 'That name can\'t be used.' };
  const target = path.join(path.dirname(from), name.trim());
  if (target === from) return { path: from };
  // On a case-insensitive disk, changing only the letter case is a rename, not a clash.
  const caseOnly = target.toLowerCase() === from.toLowerCase();
  if (!caseOnly && fs.existsSync(target)) return { error: `${name.trim()} already exists.` };
  try { await fsp.rename(from, target); return { path: target }; } catch (e) { return { error: e.message }; }
}

async function mtime(file) { try { return (await fsp.stat(file)).mtimeMs; } catch { return null; } }

module.exports = { list, read, write, walk, search, firstLine, create, rename, mtime, validName, HIDDEN };
