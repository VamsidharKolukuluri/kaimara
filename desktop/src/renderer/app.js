// Kaimara for Windows and Linux: the page. One window, one folder, tabs, Run and Trace.
import { createState, createView, languageOf, setTraceLine, commands } from './editor.js';
import WORDMARK from '../../build/wordmark.svg';
import { renderMarkdown } from './preview.js';
import { createTerminal } from './terminal.js';

const api = window.kaimara;
const $ = id => document.getElementById(id);
// Drawn, not typed: a branch character is missing from many system fonts.
const BRANCH = '<svg viewBox="0 0 16 16" width="13" height="13" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" aria-hidden="true"><circle cx="4" cy="3.3" r="1.7"/><circle cx="4" cy="12.7" r="1.7"/><circle cx="12" cy="5" r="1.7"/><path d="M4 5v6M12 6.7c0 2.7-3.2 2.4-6.3 3.6"/></svg>';
const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };

const state = {
  boot: null, settings: null, themes: [], dark: true, sep: '/',
  folder: null, expanded: new Set(), children: new Map(), changed: new Map(), gitRoot: null,
  tabs: [], active: null, untitled: 0,
  run: { id: null, tab: null }, panel: 'output',
  trace: { tab: null, steps: [], step: 0, ready: false, busy: false, pending: null },
  naming: null, git: { repo: false, changed: [] },
};
let view;
let terminal = null;

// ---------------------------------------------------------------- paths
const base = p => p.split(/[\\/]/).pop();
const dirOf = p => p.slice(0, Math.max(p.lastIndexOf('/'), p.lastIndexOf('\\')));
const join = (dir, rel) => dir.replace(/[\\/]+$/, '') + state.sep + rel;
const samePath = (a, b) => (api.platform === 'win32' ? a.toLowerCase() === b.toLowerCase() : a === b);
const tilde = p => (state.boot.home && p.startsWith(state.boot.home) ? '~' + p.slice(state.boot.home.length) : p);

// ---------------------------------------------------------------- theme
function currentTheme() {
  const s = state.settings;
  const id = s.theme === 'system' ? (state.dark ? s.darkTheme : s.lightTheme) : s.theme;
  return state.themes.find(t => t.id === id) || state.themes.find(t => t.id === 'dusk') || state.themes[0];
}

function applyTheme(theme = currentTheme()) {
  if (!theme) return;
  const r = document.documentElement.style;
  const ui = theme.ui, dark = theme.appearance === 'dark', lanes = theme.lanes || [];
  const set = { bg: ui.background, sidebar: ui.sidebar, panel: ui.panel, text: ui.text, muted: ui.secondaryText, accent: ui.accent,
    selection: ui.selection, caret: ui.caret, 'line-hl': ui.lineHighlight, sep: ui.separator, flash: ui.flash,
    added: ui.diffAdded, removed: ui.diffRemoved, good: lanes[3] || '#8CC07A', bad: lanes[4] || '#D88A94' };
  for (const k in set) r.setProperty('--' + k, set[k]);
  for (const k in theme.syntax) r.setProperty('--syn-' + k, theme.syntax[k]);
  document.documentElement.style.colorScheme = dark ? 'dark' : 'light';
  $('s-theme').textContent = state.settings.theme === 'system' ? `${theme.name} (system)` : theme.name;
  themeViewer(theme);
  if (terminal) terminal.theme();
}

/** The trace diagram takes its colours from the theme, as on the Mac. */
function themeViewer(theme = currentTheme()) {
  const w = viewerWindow();
  if (!w || !w.kaimaraTheme || !theme) return;
  const dark = theme.appearance === 'dark', ui = theme.ui, lanes = theme.lanes || [];
  const rgba = (hex, a = 1) => {
    const h = hex.replace('#', ''), n = parseInt(h.slice(0, 6), 16), ha = h.length === 8 ? parseInt(h.slice(6), 16) / 255 : 1;
    return `rgba(${n >> 16},${(n >> 8) & 255},${n & 255},${+(a * ha).toFixed(3)})`;
  };
  // The diagram's own page follows the theme for its scrollbars too.
  w.document.documentElement.style.colorScheme = dark ? 'dark' : 'light';
  if (!w.document.getElementById('kaimara-desktop')) {
    const style = w.document.createElement('style');
    style.id = 'kaimara-desktop';
    style.textContent = '::-webkit-scrollbar{width:10px;height:10px}::-webkit-scrollbar-thumb{background:color-mix(in srgb,var(--ink) 16%,transparent);border-radius:5px;border:2px solid transparent;background-clip:content-box}::-webkit-scrollbar-corner{background:transparent}';
    w.document.head.append(style);
  }
  w.kaimaraTheme({
    '--bg': 'transparent', '--panel': rgba(ui.background), '--ink': rgba(ui.text), '--muted': rgba(ui.secondaryText),
    '--line': rgba(ui.separator), '--accent': rgba(ui.accent), '--accent-soft': rgba(ui.accent, 0.16), '--arrow': rgba(ui.accent),
    '--good': rgba(lanes[3] || '#8CC07A'), '--good-soft': rgba(lanes[3] || '#8CC07A', 0.16),
    '--bad': rgba(lanes[4] || '#D88A94'), '--bad-soft': rgba(lanes[4] || '#D88A94', 0.16),
    '--frame': rgba(ui.text, dark ? 0.06 : 0.045), '--heap': rgba(ui.accent, dark ? 0.09 : 0.07),
  }, dark);
}

async function save(patch) { state.settings = await api.settings.set(patch); }

// ---------------------------------------------------------------- folder and tree
async function openFolder(dir) {
  if (!dir) return;
  if (await api.fs.exists(dir) !== 'dir') return;
  state.folder = dir; state.expanded = new Set([dir]); state.children = new Map();
  api.workspace(dir);
  $('folder-name').textContent = base(dir) || dir;
  $('folder-name').title = dir;
  $('side-empty').hidden = true;
  const recent = [dir, ...(state.settings.recent || []).filter(r => !samePath(r, dir))].slice(0, 6);
  await save({ folder: dir, recent });
  await loadDir(dir);
  renderTree();
  refreshGit();
  title();
}

async function loadDir(dir) {
  try { state.children.set(dir, await api.fs.list(dir)); } catch { state.children.set(dir, []); }
}

function renderTree() {
  const tree = $('tree');
  tree.replaceChildren();
  if (!state.folder) return;
  const active = state.active && state.active.path;
  const walk = (dir, depth) => {
    if (state.naming && !state.naming.rename && state.naming.dir === dir) {
      const row = el('div', 'row naming');
      row.style.paddingLeft = 6 + depth * 14 + 'px';
      row.append(el('span', 'chev', state.naming.isDir ? '›' : ''), nameField(''));
      tree.append(row);
    }
    for (const e of state.children.get(dir) || []) {
      const row = el('div', 'row');
      row.style.paddingLeft = 6 + depth * 14 + 'px';
      row.dataset.path = e.path;
      row.setAttribute('role', 'treeitem');
      const renaming = state.naming && state.naming.rename === e.path;
      row.append(el('span', 'chev', e.dir ? '›' : ''), renaming ? nameField(e.name) : el('span', 'name', e.name));
      if (e.dir) {
        const open = state.expanded.has(e.path);
        row.classList.toggle('open', open);
        if (hasChangeUnder(e.path)) row.append(el('span', 'dot'));
        tree.append(row);
        if (open) walk(e.path, depth + 1);
      } else {
        if (active && samePath(active, e.path)) row.classList.add('active');
        if (state.changed.has(norm(e.path))) { row.classList.add('changed'); row.append(el('span', 'dot')); }
        tree.append(row);
      }
    }
  };
  walk(state.folder, 0);
}

/** The text field a new or renamed entry is typed into, in place in the tree. */
function nameField(value) {
  const input = el('input', 'name-input');
  input.type = 'text'; input.value = value; input.spellcheck = false;
  input.setAttribute('aria-label', 'Name');
  let done = false;
  const finish = async commit => {
    if (done) return;
    done = true;
    const naming = state.naming;
    state.naming = null;
    const name = input.value.trim();
    if (commit && name && naming && name !== value) await applyName(naming, name);
    await refreshTree();
    if (state.active) view.focus();
  };
  input.addEventListener('keydown', e => {
    e.stopPropagation();
    if (e.key === 'Enter') { e.preventDefault(); finish(true); } else if (e.key === 'Escape') { e.preventDefault(); finish(false); }
  });
  input.addEventListener('blur', () => finish(true));
  input.addEventListener('click', e => e.stopPropagation());
  // As soon as the row is in the page (before anything else can act on the field): focus, name selected up to its extension.
  queueMicrotask(() => {
    input.focus();
    const dot = value.lastIndexOf('.');
    input.setSelectionRange(0, dot > 0 ? dot : value.length);
  });
  return input;
}

async function applyName(naming, name) {
  if (naming.rename) {
    const from = naming.rename;
    const r = await api.fs.rename(from, name);
    if (r.error) return notice(r.error);
    for (const tab of state.tabs) {
      if (!tab.path) continue;
      let to = null;
      if (samePath(tab.path, from)) to = r.path;
      else if (norm(tab.path).startsWith(norm(from) + state.sep)) to = r.path + tab.path.slice(from.length);
      if (to) retarget(tab, to);
    }
    if (state.expanded.delete(from)) state.expanded.add(r.path);
    renderTabs(); title(); actions(); position(); saveSession();
  } else {
    const r = await api.fs.create(naming.dir, name, naming.isDir);
    if (r.error) return notice(r.error);
    await loadDir(naming.dir);
    if (naming.isDir) { state.expanded.add(r.path); await loadDir(r.path); } else await openFile(r.path);
  }
  refreshGit();
}

/** Points a tab at a new path; a new extension can mean a new language. */
function retarget(tab, to) {
  if (tab === state.active) tab.state = view.state;
  const oldLang = languageOf(tab.name).name;
  tab.path = to; tab.name = base(to);
  if (languageOf(tab.name).name !== oldLang) {
    const dirty = isDirty(tab), text = tab.state.doc.toString(), saved = tab.saved.toString(), sel = tab.state.selection;
    tab.state = createState(text, tab.name, handlers(tab));
    tab.saved = dirty ? createState(saved, tab.name, handlers(tab)).doc : tab.state.doc;
    if (tab === state.active) { view.setState(tab.state); view.dispatch({ selection: sel }); }
  }
}

async function startNaming(naming) {
  if (!naming.rename && !state.expanded.has(naming.dir)) { state.expanded.add(naming.dir); await loadDir(naming.dir); }
  state.naming = naming;
  renderTree();
}

async function deleteEntry(entry) {
  if (!(await api.dialog.confirmDelete(entry.name, entry.dir))) return;
  const r = await api.fs.trash(entry.path);
  if (r.error) return notice(`Could not delete ${entry.name}: ${r.error}`);
  const gone = t => t.path && (samePath(t.path, entry.path) || norm(t.path).startsWith(norm(entry.path) + state.sep));
  for (const tab of state.tabs.filter(gone)) {
    if (tab === state.active) tab.state = view.state;
    // Unsaved work outlives its file: the tab stays and saving writes it again.
    if (isDirty(tab)) continue;
    const i = state.tabs.indexOf(tab);
    state.tabs.splice(i, 1);
    if (state.trace.tab === tab) clearTrace();
    if (state.active === tab) { state.active = null; activate(state.tabs[Math.min(i, state.tabs.length - 1)] || null); }
  }
  renderTabs(); saveSession();
  await refreshTree(); refreshGit();
}

// ---------------------------------------------------------------- context menu
const popup = el('div', 'popup');
popup.hidden = true;
document.body.append(popup);
function showMenu(x, y, items) {
  popup.replaceChildren();
  for (const it of items) {
    if (!it) { popup.append(el('div', 'popup-sep')); continue; }
    const b = el('button', 'popup-item', it.label);
    b.addEventListener('click', () => { hideMenu(); it.run(); });
    popup.append(b);
  }
  popup.hidden = false;
  const r = popup.getBoundingClientRect();
  popup.style.left = Math.max(4, Math.min(x, window.innerWidth - r.width - 6)) + 'px';
  popup.style.top = Math.max(4, Math.min(y, window.innerHeight - r.height - 6)) + 'px';
}
function hideMenu() { popup.hidden = true; }
window.addEventListener('mousedown', e => { if (!popup.hidden && !popup.contains(e.target)) hideMenu(); }, true);
window.addEventListener('blur', hideMenu);
window.addEventListener('keydown', e => { if (e.key === 'Escape') hideMenu(); });

$('sidebar').addEventListener('contextmenu', e => {
  e.preventDefault();
  if (!state.folder) return;
  const row = e.target.closest('.row');
  const entry = row && row.dataset.path ? [...state.children.values()].flat().find(c => c.path === row.dataset.path) : null;
  const dir = entry ? (entry.dir ? entry.path : dirOf(entry.path)) : state.folder;
  const reveal = api.platform === 'win32' ? 'Show in File Explorer' : 'Show in Files';
  showMenu(e.clientX, e.clientY, [
    { label: 'New File', run: () => startNaming({ dir, isDir: false }) },
    { label: 'New Folder', run: () => startNaming({ dir, isDir: true }) },
    ...(entry ? [null,
      { label: 'Rename', run: () => startNaming({ rename: entry.path }) },
      { label: 'Delete', run: () => deleteEntry(entry) },
      null,
      { label: 'Copy Path', run: () => navigator.clipboard.writeText(entry.path) },
      { label: reveal, run: () => api.fs.reveal(entry.path) }] : [null, { label: reveal, run: () => api.fs.reveal(state.folder) }]),
  ]);
});

const norm = p => (api.platform === 'win32' ? p.replace(/\//g, '\\').toLowerCase() : p);
function hasChangeUnder(dir) {
  const prefix = norm(dir) + state.sep;
  for (const p of state.changed.keys()) if (p.startsWith(prefix)) return true;
  return false;
}

$('tree').addEventListener('click', async e => {
  const row = e.target.closest('.row');
  if (!row || e.target.closest('.name-input')) return;
  const p = row.dataset.path;
  const entry = [...state.children.values()].flat().find(c => c.path === p);
  if (!entry) return;
  if (entry.dir) {
    if (state.expanded.has(p)) state.expanded.delete(p);
    else { state.expanded.add(p); if (!state.children.has(p)) await loadDir(p); }
    renderTree();
  } else openFile(p);
});

async function refreshTree() {
  if (!state.folder || state.naming) return;
  await Promise.all([...state.expanded].map(loadDir));
  renderTree();
}

async function refreshGit() {
  if (!state.folder) return;
  const s = await api.git.status(state.folder);
  state.changed = new Map();
  if (s.repo) for (const c of s.changed) state.changed.set(norm(join(s.root, c.path.replace(/\//g, state.sep))), c.code);
  branchLabel($('s-branch'), s.repo ? s.branch : '');
  $('s-changed').textContent = s.repo && s.changed.length ? `${s.changed.length} changed` : '';
  state.git = s.repo ? s : { repo: false, changed: [] };
  $('git-toggle').hidden = !s.repo;
  if (!s.repo) showGit(false);
  renderGit();
  renderTree();
}

// ---------------------------------------------------------------- source control
function branchLabel(host, name) {
  host.replaceChildren();
  if (!name) return;
  const icon = el('span', 'branch-icon');
  icon.innerHTML = BRANCH;
  host.append(icon, el('span', null, name));
}

function showGit(on) {
  $('git').hidden = !on; $('git-gutter').hidden = !on;
  if (on) { renderGit(); $('git-message').focus(); } else if (state.active) view.focus();
}

function renderGit() {
  if ($('git').hidden) return;
  const g = state.git, host = $('git-lists');
  branchLabel($('git-branch'), g.branch);
  host.replaceChildren();
  const staged = g.changed.filter(c => c.staged), rest = g.changed.filter(c => c.unstaged);
  const letter = c => (c.code === '??' ? 'U' : c.code[0] || '?');
  const group = (title, items, isStaged) => {
    if (!items.length) return;
    const head = el('div', 'git-group');
    head.append(el('span', null, `${title}  ${items.length}`));
    const all = el('button', 'link', isStaged ? 'Unstage All' : 'Stage All');
    all.addEventListener('click', () => gitDo(isStaged ? api.git.unstage : api.git.stage, items.map(i => i.path)));
    head.append(all);
    host.append(head);
    for (const c of items) {
      const row = el('div', 'git-row');
      const name = c.path.split('/').pop(), dir = c.path.slice(0, -name.length).replace(/\/$/, '');
      row.title = c.path;
      const b = el('button', 'icon', isStaged ? '−' : '+');
      b.title = isStaged ? 'Unstage' : 'Stage';
      b.setAttribute('aria-label', `${b.title} ${name}`);
      b.addEventListener('click', e => { e.stopPropagation(); gitDo(isStaged ? api.git.unstage : api.git.stage, [c.path]); });
      row.append(el('span', 'gname', name), el('span', 'gdir', dir), b, el('span', 'gcode', letter(c)));
      row.addEventListener('click', () => { if (!c.code.includes('D')) openFile(join(g.root, c.path.replace(/\//g, state.sep))); });
      host.append(row);
    }
  };
  group('Staged', staged, true);
  group('Changes', rest, false);
  if (!g.changed.length) { const e = el('div', null, 'Nothing has changed since the last commit.'); e.id = 'git-empty'; host.append(e); }
  commitButton();
}

function commitButton() {
  const g = state.git, staged = g.changed.some(c => c.staged);
  const b = $('git-commit');
  b.textContent = staged || !g.changed.length ? 'Commit' : 'Commit All';
  b.disabled = !g.changed.length || !$('git-message').value.trim();
}

async function gitDo(action, paths) {
  $('git-error').textContent = '';
  const r = await action(state.git.root, paths);
  if (r.error) $('git-error').textContent = r.error;
  await refreshGit();
}

async function commit() {
  const g = state.git, message = $('git-message').value;
  if (!g.repo || !g.changed.length || !message.trim()) return;
  // Unsaved edits are not on disk, so they would be left out of the commit: save them first.
  for (const t of state.tabs) if (t.path && isDirty(t)) await saveTab(t);
  $('git-error').textContent = '';
  $('git-commit').disabled = true;
  const r = await api.git.commit(g.root, message, !g.changed.some(c => c.staged));
  if (r.error) $('git-error').textContent = r.error; else $('git-message').value = '';
  await refreshGit();
}
$('git-toggle').addEventListener('click', () => showGit($('git').hidden));
$('git-close').addEventListener('click', () => showGit(false));
$('git-commit').addEventListener('click', commit);
$('git-message').addEventListener('input', commitButton);
$('git-message').addEventListener('keydown', e => { if (e.key === 'Enter' && e.ctrlKey) { e.preventDefault(); e.stopPropagation(); commit(); } });

// ---------------------------------------------------------------- tabs and files
const isDirty = tab => !tab.state.doc.eq(tab.saved);

async function openFile(p) {
  const existing = state.tabs.find(t => t.path && samePath(t.path, p));
  if (existing) return activate(existing);
  const r = await api.fs.read(p);
  if (r.error) return notice(`${base(p)}: ${r.error}`);
  const tab = { path: p, name: base(p), crlf: r.crlf, state: null, saved: null, mtime: r.mtime };
  tab.state = createState(r.text, tab.name, handlers(tab));
  tab.saved = tab.state.doc;
  state.tabs.push(tab);
  activate(tab);
}

function newFile() {
  const tab = { path: null, name: `Untitled-${++state.untitled}`, crlf: false, state: null, saved: null };
  tab.state = createState('', tab.name, handlers(tab));
  tab.saved = tab.state.doc;
  state.tabs.push(tab);
  activate(tab);
}

const handlers = tab => ({
  change: s => { tab.state = s; if (state.active === tab) { renderTabs(); title(); schedulePreview(); } if (state.trace.tab === tab) markTrace(null); },
  cursor: s => { tab.state = s; if (state.active === tab) position(); },
});

function activate(tab) {
  if (state.active && state.active !== tab) state.active.state = view.state;
  state.active = tab;
  hideNotice();
  if (tab) { view.setState(tab.state); view.focus(); }
  $('welcome').hidden = !!tab;
  $('editor').hidden = !tab;
  renderTabs(); renderTree(); position(); title(); actions(); saveSession(); showPreview();
  if (tab && state.trace.tab === tab) showTraceStep();
  if (tab && tab.stale) staleNotice(tab);
}

function renderTabs() {
  const host = $('tabs');
  host.replaceChildren();
  for (const tab of state.tabs) {
    const t = el('div', 'tab' + (tab === state.active ? ' active' : '') + (isDirty(tab) ? ' dirty' : ''));
    t.setAttribute('role', 'tab');
    t.title = tab.path ? tilde(tab.path) : tab.name;
    const x = el('button', 'x', '✕');
    x.title = 'Close (Ctrl+W)'; x.setAttribute('aria-label', `Close ${tab.name}`);
    x.addEventListener('click', e => { e.stopPropagation(); closeTab(tab); });
    t.append(el('span', 'label', tab.name), x);
    t.addEventListener('mousedown', e => { if (e.button === 1) { e.preventDefault(); closeTab(tab); } else if (e.button === 0 && e.target !== x) activate(tab); });
    host.append(t);
    if (tab === state.active) t.scrollIntoView({ block: 'nearest', inline: 'nearest' });
  }
  api.window.setDirty(state.tabs.some(isDirty));
}

async function saveTab(tab = state.active, as = false) {
  if (!tab) return false;
  if (tab === state.active) tab.state = view.state;
  let target = tab.path;
  if (!target || as) {
    target = await api.dialog.saveAs(tab.path || (state.folder ? join(state.folder, tab.name) : tab.name));
    if (!target) return false;
  }
  const doc = tab.state.doc;
  const r = await api.fs.write(target, doc.toString(), tab.crlf);
  if (r.error) { notice(`Could not save ${base(target)}: ${r.error}`); return false; }
  const renamed = target !== tab.path;
  tab.path = target; tab.name = base(target); tab.saved = doc; tab.mtime = r.mtime; tab.stale = false;
  if (renamed) {
    // A new name can mean a new language: rebuild the state around the same text.
    const sel = tab.state.selection;
    tab.state = createState(doc.toString(), tab.name, handlers(tab));
    tab.saved = tab.state.doc;
    if (tab === state.active) { view.setState(tab.state); view.dispatch({ selection: sel }); }
  }
  renderTabs(); title(); actions(); position();
  refreshTree(); refreshGit();
  return true;
}

async function closeTab(tab = state.active) {
  if (!tab) return true;
  if (tab === state.active) tab.state = view.state;
  if (isDirty(tab)) {
    activate(tab);
    const answer = await api.dialog.confirmClose([tab.name]);
    if (answer === 'cancel') return false;
    if (answer === 'save' && !(await saveTab(tab))) return false;
  }
  const i = state.tabs.indexOf(tab);
  state.tabs.splice(i, 1);
  if (state.trace.tab === tab) clearTrace();
  if (state.active === tab) { state.active = null; activate(state.tabs[Math.min(i, state.tabs.length - 1)] || null); }
  else renderTabs();
  saveSession();
  return true;
}

async function quit() {
  if (state.active) state.active.state = view.state;
  const dirty = state.tabs.filter(isDirty);
  if (dirty.length) {
    const answer = await api.dialog.confirmClose(dirty.map(t => t.name));
    if (answer === 'cancel') return;
    if (answer === 'save') for (const t of dirty) if (!(await saveTab(t))) return;
  }
  clearTimeout(sessionTimer);
  await save({ session: sessionNow() });
  api.window.close();
}

/** Which files were open, so the next start picks up where this one stopped. */
let sessionTimer = null;
const sessionNow = () => ({ folder: state.folder, tabs: state.tabs.filter(t => t.path).map(t => t.path), active: state.active && state.active.path });
function saveSession() {
  clearTimeout(sessionTimer);
  sessionTimer = setTimeout(() => save({ session: sessionNow() }), 250);
}

/** Files changed by another program: reloaded when the tab has no unsaved work, flagged when it has. */
async function checkDisk() {
  for (const tab of [...state.tabs]) {
    if (!tab.path) continue;
    const m = await api.fs.mtime(tab.path);
    if (m === null || m === tab.mtime) continue;
    if (tab === state.active) tab.state = view.state;
    if (isDirty(tab)) { tab.mtime = m; tab.stale = true; if (tab === state.active) staleNotice(tab); continue; }
    await reload(tab);
  }
}

async function reload(tab) {
  const r = await api.fs.read(tab.path);
  if (r.error) return;
  const sel = tab.state.selection.main;
  tab.state = createState(r.text, tab.name, handlers(tab));
  tab.saved = tab.state.doc; tab.crlf = r.crlf; tab.mtime = r.mtime; tab.stale = false;
  if (tab === state.active) {
    view.setState(tab.state);
    view.dispatch({ selection: { anchor: Math.min(sel.anchor, r.text.length), head: Math.min(sel.head, r.text.length) } });
    hideNotice();
  }
  if (state.trace.tab === tab) markTrace(null);
  renderTabs(); title();
}

function staleNotice(tab) {
  notice(`${tab.name} was changed by another program, and you have unsaved changes here.`);
  const n = $('notice'), grow = n.querySelector('.grow');
  const b = el('button', 'quiet', 'Load the version on disk');
  b.addEventListener('click', () => reload(tab));
  n.insertBefore(b, grow);
}

function cycle(by) {
  if (state.tabs.length < 2) return;
  const i = state.tabs.indexOf(state.active);
  activate(state.tabs[(i + by + state.tabs.length) % state.tabs.length]);
}

function title() {
  const t = state.active;
  const parts = [];
  if (t) parts.push((isDirty(t) ? '● ' : '') + t.name);
  if (state.folder) parts.push(base(state.folder));
  parts.push('Kaimara');
  api.window.setTitle(parts.join(' — '));
}

function position() {
  const t = state.active;
  if (!t) { $('s-pos').textContent = ''; $('s-lang').textContent = ''; return; }
  const s = view.state, head = s.selection.main.head, line = s.doc.lineAt(head);
  const sel = s.selection.main.empty ? '' : ` (${Math.abs(s.selection.main.to - s.selection.main.from)} selected)`;
  $('s-pos').textContent = `Ln ${line.number}, Col ${head - line.from + 1}${sel}`;
  $('s-lang').textContent = languageOf(t.name).name;
}

// ---------------------------------------------------------------- Markdown preview
const isMarkdown = tab => !!tab && /\.(md|markdown)$/i.test(tab.name);
let previewTimer = null;

function showPreview() {
  const t = state.active, on = isMarkdown(t) && !!t.preview;
  $('preview-toggle').hidden = !isMarkdown(t);
  $('preview-toggle').classList.toggle('primary', on);
  $('preview').hidden = !on;
  $('stage').classList.toggle('split', on);
  if (on) renderPreview();
  if (view) view.requestMeasure();
}

function renderPreview() {
  const t = state.active;
  if (!isMarkdown(t) || !t.preview) return;
  const dir = t.path ? dirOf(t.path) : null;
  // Pictures come through the app, which serves only picture files and only from the open folder.
  const fileUrl = rel => (dir ? 'file?p=' + encodeURIComponent(join(dir, rel.replace(/\//g, state.sep))) : null);
  const top = $('preview').scrollTop;
  renderMarkdown($('preview'), view.state.doc.toString(), fileUrl);
  $('preview').scrollTop = top;
}
function schedulePreview() { clearTimeout(previewTimer); previewTimer = setTimeout(renderPreview, 120); }
function togglePreview() { const t = state.active; if (!isMarkdown(t)) return; t.preview = !t.preview; showPreview(); }
$('preview-toggle').addEventListener('click', togglePreview);
$('preview').addEventListener('click', e => {
  const a = e.target.closest('a');
  if (a && a.dataset.external) api.openExternal(a.dataset.external);
});

// ---------------------------------------------------------------- notice
function notice(text, command) {
  const n = $('notice');
  n.replaceChildren(el('span', null, text));
  if (command) {
    const code = el('code', null, command);
    const copy = el('button', 'quiet', 'Copy');
    copy.addEventListener('click', async () => { await navigator.clipboard.writeText(command); copy.textContent = 'Copied'; setTimeout(() => { copy.textContent = 'Copy'; }, 1400); });
    n.append(code, copy);
  }
  n.append(el('span', 'grow'));
  const close = el('button', 'icon', '✕');
  close.setAttribute('aria-label', 'Dismiss');
  close.addEventListener('click', hideNotice);
  n.append(close);
  n.hidden = false;
}
function hideNotice() { $('notice').hidden = true; }

// ---------------------------------------------------------------- run
const RUNNABLE = /\.(py|pyw|js|mjs|cjs|ts|mts|cts|tsx|c|cpp|cc|cxx|c\+\+|cp|java|kt|kts|scala|sc|groovy|swift|go|rs|zig|nim|cr|hs|ml|ex|exs|erl|clj|rb|php|pl|pm|lua|r|jl|dart|cs|ps1|sh|bash|zsh|fish|awk|tcl|bat|cmd|html|htm)$/i;

async function actions() {
  const t = state.active;
  const running = state.run.id !== null;
  const runnable = !!t && (RUNNABLE.test(t.name) || (!!t.path === false ? false : !t.name.includes('.')));
  $('run').hidden = !runnable && !running;
  $('run').classList.toggle('running', running);
  $('run-glyph').textContent = running ? '■' : '▶';
  $('run-label').textContent = running ? 'Stop' : 'Run';
  $('run').title = running ? 'Stop the program (Ctrl+.)' : 'Run this file (Ctrl+R)';
  const info = t ? await api.trace.info(t.name) : null;
  if (state.active === t) $('trace').hidden = !info;
  $('input-row').classList.toggle('idle', !running);
}

function showPanel(which) {
  state.panel = which || state.panel;
  $('panel').hidden = false; $('panel-gutter').hidden = false;
  $('output-pane').hidden = state.panel !== 'output';
  $('panel').classList.toggle('tracing', state.panel === 'trace');
  $('trace-pane').hidden = state.panel !== 'trace';
  $('term-pane').hidden = state.panel !== 'terminal';
  $('tab-terminal').classList.toggle('active', state.panel === 'terminal');
  $('tab-output').classList.toggle('active', state.panel === 'output');
  $('tab-trace').classList.toggle('active', state.panel === 'trace');
  $('panel-title').textContent = state.panel === 'output' ? state.run.shown || '' : state.panel === 'terminal' ? '' : state.trace.tab ? state.trace.tab.name : '';
  if (state.panel === 'trace') showTraceStep(); else markTrace(null);
  if (state.panel === 'terminal') {
    // Made on first use; it starts in the open folder.
    if (!terminal) terminal = createTerminal($('term'), api, () => state.folder || (state.active && state.active.path ? dirOf(state.active.path) : null));
    terminal.show();
  }
}
function hidePanel() { $('panel').hidden = true; $('panel-gutter').hidden = true; markTrace(null); if (state.active) view.focus(); }

// Output is gathered and put on the page once per frame, and only the most recent part is
// kept: a program that prints without end must not freeze the window or use up its memory.
const OUTPUT_KEEP = 300000;
let outQueue = [], outFrame = 0, outSize = 0, outSkipped = false;

function out(text, cls) {
  // Colour codes are for terminals; the panel shows the words. A bare carriage return redraws
  // its line (progress bars), so what came before it on that line is dropped.
  const clean = text.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]/g, '').replace(/\r\n/g, '\n').replace(/[^\n]*\r/g, '');
  if (!clean) return;
  outQueue.push([clean, cls || '']);
  if (!outFrame) outFrame = requestAnimationFrame(flushOut);
}

function flushOut() {
  outFrame = 0;
  const o = $('output');
  const stick = o.scrollHeight - o.scrollTop - o.clientHeight < 30;
  // Neighbouring pieces of the same kind become one piece.
  const merged = [];
  for (const [text, cls] of outQueue) {
    const last = merged[merged.length - 1];
    if (last && last[1] === cls) last[0] += text; else merged.push([text, cls]);
  }
  outQueue = [];
  for (let [text, cls] of merged) {
    if (text.length > OUTPUT_KEEP) text = text.slice(-OUTPUT_KEEP);
    const last = o.lastChild;
    if (last && last.nodeName === 'SPAN' && last.className === cls && last.textContent.length + text.length < 60000) last.textContent += text;
    else o.append(el('span', cls, text));
    outSize += text.length;
  }
  if (outSize > OUTPUT_KEEP * 1.5 || outSkipped) {
    outSkipped = false;
    let note = o.querySelector('.cut');
    while (outSize > OUTPUT_KEEP && o.childNodes.length > 2) {
      const first = note ? note.nextSibling : o.firstChild;
      if (!first || first === o.lastChild) break;
      outSize -= first.textContent.length;
      first.remove();
    }
    if (!note) { note = el('span', 'end cut', '… earlier output is not shown …\n'); o.prepend(note); }
  }
  if (stick) o.scrollTop = o.scrollHeight;
}

function clearOutput() { outQueue = []; outSize = 0; outSkipped = false; $('output').replaceChildren(); }

async function runFile() {
  if (state.run.id !== null) return stopRun();
  const t = state.active;
  if (!t) return;
  if (!t.path || isDirty(t)) { if (!(await saveTab(t))) return; }
  hideNotice();
  const r = await api.run.start({ file: t.path });
  if (r.unknown) return notice(`Kaimara doesn't know how to run ${t.name} yet.`);
  if (r.opened) return notice(`Opened ${r.opened} in your browser.`);
  if (r.missing) {
    const where = api.platform === 'win32' ? 'this PC' : 'this computer';
    if (!r.missing.managed.length) {
      return r.missing.command ? notice(`${r.missing.name} isn't installed on ${where}. To install it:`, r.missing.install)
        : notice(`${r.missing.name} isn't installed on ${where}. ${r.missing.install.replace(/^see /, 'See ')}`);
    }
    // Kaimara can fetch this one itself, into its own folder.
    notice(`${r.missing.name} isn't installed on ${where}. Kaimara can download it into its own folder; nothing else on ${where} is changed.`);
    const b = el('button', 'quiet primary', `Install ${r.missing.managedName}`);
    b.id = 'install';
    b.addEventListener('click', () => installThenRun(r.missing, t));
    $('notice').insertBefore(b, $('notice').querySelector('.grow'));
    return;
  }
  state.run = { id: r.id, tab: t, shown: r.shown };
  clearOutput();
  showPanel('output');
  actions();
  $('stdin').focus();
}

function stopRun() { api.run.stop(); }

async function installThenRun(missing, tab) {
  hideNotice();
  state.run = { id: 'install', tab, shown: `Installing ${missing.managedName}` };
  clearOutput();
  showPanel('output');
  actions();
  const r = await api.run.install(missing.managed);
  state.run.id = null;
  actions();
  if (!r.ok) return out((r.error || 'The install failed.') + '\n', 'end bad');
  // Installed: run what was asked for. (If the user moved to another tab meanwhile, say so and leave it.)
  if (state.active === tab) runFile(); else out(`${missing.managedName} is installed.\n`, 'end');
}
api.run.onInstallData(text => { if (state.run.id === 'install') out(text); });

api.run.onData((id, text, stream) => {
  if (id !== state.run.id) return;
  // The program printed faster than can be shown: some of it was left out.
  if (stream === 'skipped') { outSkipped = true; return; }
  out(text, stream === 'err' ? 'err' : '');
});
api.run.onEnd((id, r) => {
  if (id !== state.run.id) return;
  if (outFrame) { cancelAnimationFrame(outFrame); flushOut(); }
  const o = $('output');
  if (o.textContent && !o.textContent.endsWith('\n')) out('\n');
  if (r.error) out(r.error + '\n', 'end bad');
  else if (r.stopped) out('Stopped.\n', 'end');
  else if (r.status === 0) out('Finished.\n', 'end');
  else out(r.status === null ? `Ended by ${r.signal || 'a signal'}.\n` : `Exited with status ${r.status}.\n`, 'end bad');
  state.run.id = null;
  actions();
  refreshTree(); refreshGit();
});

$('stdin').addEventListener('keydown', e => {
  if (state.run.id === null) return;
  if (e.key === 'Enter') { const text = e.target.value; e.target.value = ''; out(text + '\n', 'end'); api.run.input(text + '\n'); }
  else if (e.key === 'd' && e.ctrlKey) { e.preventDefault(); api.run.input(null); }
});

// ---------------------------------------------------------------- trace
const viewerWindow = () => { try { return $('viewer').contentWindow; } catch { return null; } };

function loadViewer() {
  return new Promise(resolve => {
    if (state.trace.ready) return resolve();
    state.trace.pending = resolve;
    $('viewer').src = 'viewer.html';
  });
}

// The viewer speaks to the Mac app through WebKit's message handler; here it finds the same thing.
$('viewer').addEventListener('load', () => {
  const w = viewerWindow();
  if (!w || !w.kaimaraLoad) return;
  state.trace.ready = true;
  themeViewer();
  w.document.addEventListener('keydown', e => {
    if (['SELECT', 'TEXTAREA', 'INPUT'].includes(e.target.tagName) || e.metaKey || e.ctrlKey) return;
    if (e.key === 'ArrowRight' || (e.key === ' ' && !e.shiftKey)) stepBy(1);
    else if (e.key === 'ArrowLeft' || (e.key === ' ' && e.shiftKey)) stepBy(-1);
  }, true);
  // The menu no longer acts on keys by itself, so shortcuts typed in the diagram are passed on.
  w.document.addEventListener('keydown', shortcut, true);
  if (state.trace.pending) { state.trace.pending(); state.trace.pending = null; }
});

async function traceFile() {
  const t = state.active;
  if (!t || state.trace.busy) return;
  const info = await api.trace.info(t.name);
  if (!info) return;
  if (!t.path) { if (!(await saveTab(t))) return; }
  state.trace.busy = true;
  state.trace.tab = t;
  showPanel('trace');
  $('t-input-label').textContent = `Input (${info.inputName})`;
  traceMessage('Recording the run…');
  await loadViewer();
  let r;
  try { r = await api.trace.run({ code: view.state.doc.toString(), file: t.path, stdin: $('t-input').value.replace(/\\n/g, '\n') + '\n' }); }
  catch (e) { r = { ok: false, stage: 'tracer', message: `The trace could not be made: ${e.message}` }; }
  state.trace.busy = false;
  if (!r.ok) {
    state.trace.steps = []; controls();
    return traceMessage(r.stage === 'compile' ? `It didn't compile:\n\n${r.message}` : r.message);
  }
  traceMessage(null);
  state.trace.steps = r.steps; state.trace.step = 0; state.trace.truncated = r.truncated;
  viewerWindow().kaimaraLoad(r.json, 0);
  showTraceStep();
}

function traceMessage(text) {
  $('trace-message').hidden = text == null; $('trace-message').textContent = text || '';
  $('viewer').style.visibility = text == null ? 'visible' : 'hidden';
  $('viewer').style.flex = text == null ? '1' : '0 0 0px';
}

function controls() {
  const n = state.trace.steps.length, s = state.trace.step;
  $('t-slider').max = Math.max(0, n - 1); $('t-slider').value = s; $('t-slider').disabled = !n;
  $('t-first').disabled = $('t-prev').disabled = !n || s === 0;
  $('t-next').disabled = $('t-last').disabled = !n || s === n - 1;
  $('t-count').textContent = n ? `Step ${s + 1} of ${n}${state.trace.truncated && s === n - 1 ? ' (stopped here: the run is longer)' : ''}` : '';
}

function showTraceStep() {
  controls();
  const st = state.trace.steps[state.trace.step];
  const w = viewerWindow();
  if (st && w && w.kaimaraGo) w.kaimaraGo(state.trace.step);
  if (state.panel !== 'trace' || $('panel').hidden) return markTrace(null);
  markTrace(st && state.active === state.trace.tab ? st : null, true);
}

function markTrace(step, reveal) {
  if (!view || !state.active) return;
  const effects = [setTraceLine.of(step ? { line: step.line, crash: step.crash } : null)];
  if (step && reveal && step.line <= view.state.doc.lines) {
    const pos = view.state.doc.line(step.line).from;
    const rect = view.lineBlockAt(pos), top = view.scrollDOM.scrollTop, height = view.scrollDOM.clientHeight;
    if (rect.top < top + 40 || rect.bottom > top + height - 40) effects.push(view.constructor.scrollIntoView(pos, { y: 'center' }));
  }
  view.dispatch({ effects });
}

function stepTo(n) {
  const max = state.trace.steps.length - 1;
  if (max < 0) return;
  state.trace.step = Math.max(0, Math.min(max, n));
  showTraceStep();
}
const stepBy = by => stepTo(state.trace.step + by);

function clearTrace() {
  state.trace.tab = null; state.trace.steps = []; state.trace.step = 0;
  const w = viewerWindow();
  if (w && w.kaimaraEmpty) w.kaimaraEmpty('');
  controls();
}

$('t-first').addEventListener('click', () => stepTo(0));
$('t-prev').addEventListener('click', () => stepBy(-1));
$('t-next').addEventListener('click', () => stepBy(1));
$('t-last').addEventListener('click', () => stepTo(Infinity));
$('t-slider').addEventListener('input', e => stepTo(+e.target.value));
$('t-again').addEventListener('click', traceFile);
$('t-input').addEventListener('keydown', e => { if (e.key === 'Enter') traceFile(); });
$('trace-pane').addEventListener('keydown', e => {
  if (e.target.tagName === 'INPUT' && e.target.type === 'text') return;
  if (e.key === 'ArrowRight') { e.preventDefault(); stepBy(1); } else if (e.key === 'ArrowLeft') { e.preventDefault(); stepBy(-1); }
});

// ---------------------------------------------------------------- palette (Go to File, themes)
const palette = { items: [], shown: [], index: 0, onPick: null, onMove: null, onCancel: null, onQuery: null };

function openPalette({ placeholder, items, onPick, onMove, onCancel, onQuery = null, start = 0 }) {
  Object.assign(palette, { items, onPick, onMove, onCancel, onQuery, index: start });
  $('overlay').hidden = false;
  const input = $('palette-input');
  input.value = ''; input.placeholder = placeholder;
  filterPalette(start);
  input.focus();
}

function closePalette(picked) {
  if ($('overlay').hidden) return;
  $('overlay').hidden = true;
  if (!picked && palette.onCancel) palette.onCancel();
  if (state.active) view.focus();
}

/** Letters in order, earlier and adjacent matches first. */
function score(text, q) {
  if (!q) return 0;
  const lower = text.toLowerCase();
  const at = lower.indexOf(q);
  if (at >= 0) return at + (lower.lastIndexOf('/') < at || lower.lastIndexOf('\\') < at ? 0 : 50);
  let i = 0, cost = 200;
  for (const ch of q) { const j = lower.indexOf(ch, i); if (j < 0) return -1; cost += j - i; i = j + 1; }
  return cost;
}

function filterPalette(keep) {
  // A list that is looked up as you type (Find in Files) shows what came back, in that order.
  if (palette.onQuery) { palette.shown = palette.items; palette.index = 0; return renderPalette(); }
  const q = $('palette-input').value.trim().toLowerCase();
  palette.shown = palette.items.map(it => ({ it, s: score(it.match || it.label, q) })).filter(x => x.s >= 0)
    .sort((a, b) => a.s - b.s).slice(0, 80).map(x => x.it);
  palette.index = typeof keep === 'number' && !q ? Math.min(keep, palette.shown.length - 1) : 0;
  renderPalette();
}

function renderPalette() {
  const list = $('palette-list');
  list.replaceChildren();
  if (!palette.shown.length) list.append(el('div', 'item none', palette.onQuery && $('palette-input').value.trim().length < 2 ? 'Type at least two letters.' : 'Nothing matches.'));
  palette.shown.forEach((it, i) => {
    const row = el('div', 'item' + (i === palette.index ? ' sel' : ''));
    row.setAttribute('role', 'option');
    if (it.swatch) { const s = el('span', 'swatch'); s.style.background = it.swatch; row.append(s); }
    row.append(el('span', 'main', it.label));
    if (it.sub) row.append(el('span', 'sub', it.sub));
    row.addEventListener('mousemove', () => { if (palette.index !== i) { palette.index = i; renderPalette(); if (palette.onMove) palette.onMove(it); } });
    row.addEventListener('click', () => { closePalette(true); palette.onPick(it); });
    list.append(row);
    if (i === palette.index) row.scrollIntoView({ block: 'nearest' });
  });
}

let queryTimer = null;
$('palette-input').addEventListener('input', () => {
  if (!palette.onQuery) return filterPalette();
  clearTimeout(queryTimer);
  const q = $('palette-input').value;
  queryTimer = setTimeout(async () => {
    const items = q.trim().length < 2 ? [] : await palette.onQuery(q);
    if ($('palette-input').value === q && !$('overlay').hidden) { palette.items = items; filterPalette(); }
  }, 140);
});
$('palette-input').addEventListener('keydown', e => {
  const n = palette.shown.length;
  if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
    e.preventDefault();
    if (!n) return;
    palette.index = (palette.index + (e.key === 'ArrowDown' ? 1 : -1) + n) % n;
    renderPalette();
    if (palette.onMove) palette.onMove(palette.shown[palette.index]);
  } else if (e.key === 'Enter') {
    e.preventDefault();
    const it = palette.shown[palette.index];
    if (it) { closePalette(true); palette.onPick(it); }
  } else if (e.key === 'Escape') { e.preventDefault(); closePalette(false); }
});
$('overlay').addEventListener('mousedown', e => { if (e.target === $('overlay')) closePalette(false); });

async function goToFile() {
  if (!state.folder) return openFolderDialog();
  const files = await api.fs.walk(state.folder);
  openPalette({
    placeholder: 'Go to file',
    items: files.map(f => ({ label: base(f), sub: dirOf(f), match: f, path: join(state.folder, f) })),
    onPick: it => openFile(it.path),
  });
}

function findInFiles() {
  if (!state.folder) return openFolderDialog();
  const root = state.folder;
  const selected = state.active ? view.state.sliceDoc(view.state.selection.main.from, view.state.selection.main.to) : '';
  openPalette({
    placeholder: 'Find in files', items: [],
    onQuery: async q => {
      const r = await api.fs.search(root, q);
      const items = r.matches.map(m => ({ label: `${base(m.file)}:${m.line}`, sub: m.text, path: join(root, m.file), line: m.line, col: m.col, length: q.length }));
      if (r.more) items.push({ label: 'More matches are not shown', sub: 'type more to narrow it down', none: true });
      return items;
    },
    onPick: async it => {
      if (it.none) return;
      await openFile(it.path);
      const t = state.active;
      if (!t || !samePath(t.path, it.path) || it.line > view.state.doc.lines) return;
      const from = Math.min(view.state.doc.line(it.line).from + it.col - 1, view.state.doc.length);
      view.dispatch({ selection: { anchor: from, head: Math.min(from + it.length, view.state.doc.length) }, effects: view.constructor.scrollIntoView(from, { y: 'center' }) });
      view.focus();
    },
  });
  if (selected && !selected.includes('\n') && selected.length < 80) { $('palette-input').value = selected; $('palette-input').dispatchEvent(new Event('input')); $('palette-input').select(); }
}

function pickTheme() {
  const before = { ...state.settings };
  const items = [{ label: 'Follow the system', sub: 'light by day, dark by night', id: 'system' },
    ...state.themes.map(t => ({ label: t.name, sub: t.appearance + (t.credit ? ' · ' + t.credit : ''), id: t.id, swatch: t.ui.background }))];
  const preview = it => applyTheme(it.id === 'system' ? state.themes.find(t => t.id === (state.dark ? before.darkTheme : before.lightTheme)) : state.themes.find(t => t.id === it.id));
  openPalette({
    placeholder: 'Theme', items, start: Math.max(0, items.findIndex(i => i.id === before.theme)),
    onMove: preview,
    onCancel: () => applyTheme(),
    onPick: async it => { await save({ theme: it.id }); applyTheme(); },
  });
}

// ---------------------------------------------------------------- resizing
function drag(gutter, onMove, onEnd) {
  gutter.addEventListener('mousedown', e => {
    e.preventDefault();
    const move = ev => onMove(ev);
    const up = () => { window.removeEventListener('mousemove', move); window.removeEventListener('mouseup', up); document.body.style.cursor = ''; onEnd(); };
    document.body.style.cursor = getComputedStyle(gutter).cursor;
    window.addEventListener('mousemove', move); window.addEventListener('mouseup', up);
  });
}
const setVar = (name, px) => document.documentElement.style.setProperty(name, px + 'px');
let sideW, panelH;
drag($('side-gutter'), e => { sideW = Math.max(150, Math.min(520, e.clientX)); setVar('--side-w', sideW); }, () => sideW && save({ sidebarWidth: sideW }));
drag($('panel-gutter'), e => { $('panel').style.transition = 'none'; panelH = Math.max(110, Math.min(window.innerHeight - 190, window.innerHeight - 26 - e.clientY)); setVar('--panel-h', panelH); }, () => { $('panel').style.transition = ''; if (panelH) { setVar('--trace-h', panelH); save({ panelHeight: panelH }); } });

function fontSize(by) {
  const size = Math.max(10, Math.min(28, (state.settings.fontSize || 14) + by));
  setVar('--code-size', size);
  save({ fontSize: size });
  view.requestMeasure();
}

// ---------------------------------------------------------------- commands
async function openFolderDialog() { const dir = await api.dialog.openFolder(); if (dir) openFolder(dir); }
async function openFileDialog() { for (const f of await api.dialog.openFile()) await openFile(f); }
async function openPath(p) { const kind = await api.fs.exists(p); if (kind === 'dir') openFolder(p); else if (kind === 'file') openFile(p); }

const menu = {
  new: newFile, openFile: openFileDialog, openFolder: openFolderDialog, save: () => saveTab(), saveAs: () => saveTab(state.active, true),
  closeTab: () => (state.active ? closeTab() : quit()), quit, find: () => state.active && commands.openSearchPanel(view),
  comment: () => state.active && commands.toggleComment(view), goToFile, findInFiles, nextTab: () => cycle(1), prevTab: () => cycle(-1),
  run: runFile, stop: stopRun, trace: traceFile, theme: pickTheme,
  git: () => { if (state.git.repo) showGit($('git').hidden); }, preview: togglePreview,
  terminal: () => (!$('panel').hidden && state.panel === 'terminal' ? hidePanel() : showPanel('terminal')),
  sidebar: () => $('app').classList.toggle('no-sidebar'), panel: () => ($('panel').hidden ? showPanel() : hidePanel()),
  bigger: () => fontSize(1), smaller: () => fontSize(-1), open: openPath,
};
api.onMenu((cmd, arg) => { if (menu[cmd]) menu[cmd](arg); });

// Shortcuts are handled here, in the page. The menu shows the same keys beside its items but
// does not act on them itself, so nothing runs twice and the terminal can keep its own keys.
const KEYS = {
  'n': 'new', 'o': 'openFile', 'O': 'openFolder', 's': 'save', 'S': 'saveAs', 'w': 'closeTab', 'q': 'quit', 'p': 'goToFile',
  'r': 'run', 'R': 'trace', 'G': 'git', 'V': 'preview', 'F': 'findInFiles', '.': 'stop', 'k': 'theme', 'b': 'sidebar', 'j': 'panel', '=': 'bigger', '+': 'bigger', '-': 'smaller',
};
function shortcut(e) {
  let cmd = null;
  // In the terminal the keys belong to the shell (Ctrl+R searches history, Ctrl+W deletes a
  // word, Ctrl+Shift+V pastes): only Ctrl+` is Kaimara's there.
  const inTerminal = !!(e.target && e.target.closest && e.target.closest('#term'));
  if (e.ctrlKey && !e.altKey && !e.metaKey && e.key === '`') cmd = 'terminal';
  else if (inTerminal) return;
  else if (e.key === 'F5' && !e.ctrlKey && !e.altKey) cmd = 'run';
  else if (e.ctrlKey && !e.altKey && !e.metaKey && e.key === 'Tab') cmd = e.shiftKey ? 'prevTab' : 'nextTab';
  else if (e.ctrlKey && !e.altKey && !e.metaKey) {
    const key = e.key.length === 1 ? (e.shiftKey ? e.key.toUpperCase() : e.key.toLowerCase()) : e.key;
    cmd = KEYS[key] || null;
  }
  if (!cmd) return;
  // While the palette is open only its own keys apply.
  if (!$('overlay').hidden) { e.preventDefault(); return; }
  e.preventDefault(); e.stopPropagation();
  menu[cmd]();
}
window.addEventListener('keydown', shortcut, true);
api.onSystemTheme(dark => { state.dark = dark; applyTheme(); });

$('run').addEventListener('click', runFile);
$('trace').addEventListener('click', traceFile);
$('side-open').addEventListener('click', openFolderDialog);
$('w-folder').addEventListener('click', openFolderDialog);
$('w-file').addEventListener('click', openFileDialog);
$('w-new').addEventListener('click', newFile);
$('s-theme').addEventListener('click', pickTheme);
$('panel-close').addEventListener('click', hidePanel);
$('tab-output').addEventListener('click', () => showPanel('output'));
$('tab-trace').addEventListener('click', () => showPanel('trace'));
$('tab-terminal').addEventListener('click', () => showPanel('terminal'));
window.addEventListener('focus', () => { refreshTree(); refreshGit(); checkDisk(); });
// Files dropped on the window open; nothing ever navigates the page away.
window.addEventListener('dragover', e => e.preventDefault());
window.addEventListener('drop', async e => {
  e.preventDefault();
  for (const f of e.dataTransfer ? [...e.dataTransfer.files] : []) { const p = api.pathOf(f); if (p) await openPath(p); }
});

function renderRecent() {
  const host = $('recent');
  host.replaceChildren();
  const recent = (state.settings.recent || []).filter(Boolean);
  if (!recent.length) return;
  host.append(el('h4', null, 'Recent'));
  for (const r of recent) {
    const b = el('button', 'link', tilde(r));
    b.title = r;
    b.addEventListener('click', () => openFolder(r));
    host.append(b);
  }
}

// ---------------------------------------------------------------- start
(async function start() {
  const boot = state.boot = await api.boot();
  Object.assign(state, { settings: boot.settings, themes: boot.themes, dark: boot.dark, sep: boot.sep });
  document.body.dataset.platform = api.platform;
  $('wordmark').innerHTML = WORDMARK;
  $('git-toggle').innerHTML = BRANCH;
  setVar('--side-w', state.settings.sidebarWidth); setVar('--panel-h', state.settings.panelHeight); setVar('--code-size', state.settings.fontSize);
  view = createView($('editor'));
  $('editor').hidden = true;
  applyTheme();
  renderRecent();
  controls();
  title();
  if (boot.open) {
    const kind = await api.fs.exists(boot.open);
    if (kind === 'dir') await openFolder(boot.open);
    else if (kind === 'file') { await openFolder(dirOf(boot.open)); await openFile(boot.open); }
  } else if (state.settings.folder) {
    const session = state.settings.session;
    await openFolder(state.settings.folder);
    if (session && session.folder && state.folder && samePath(session.folder, state.folder)) {
      for (const p of session.tabs || []) if (await api.fs.exists(p) === 'file') await openFile(p);
      const active = state.tabs.find(t => session.active && samePath(t.path, session.active));
      if (active) activate(active);
    }
  }
  document.body.dataset.ready = '1';
})();
