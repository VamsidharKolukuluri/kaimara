'use strict';
const { app, BrowserWindow, Menu, dialog, ipcMain, nativeTheme, protocol, shell, net } = require('electron');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { Settings } = require('./settings');
const files = require('./files');
const recipes = require('./recipes');
const { Run, OutputPump } = require('./runner');
const tracing = require('./trace');
const git = require('./git');
const { Toolchains } = require('./toolchains');
const { Terminal } = require('./terminal');

// Tests and screenshots use their own profile so they never touch the user's settings.
if (process.env.KAIMARA_USERDATA) app.setPath('userData', process.env.KAIMARA_USERDATA);
app.setName('Kaimara');

const ROOT = path.join(__dirname, '..', '..');
/** Files the app reads at run time. Packaged, tracers sit outside the archive: Python must open them. */
function resource(...parts) {
  const packed = path.join(process.resourcesPath || '', ...parts);
  return app.isPackaged && fs.existsSync(packed) ? packed : path.join(ROOT, 'resources', ...parts);
}

protocol.registerSchemesAsPrivileged([{ scheme: 'kaimara', privileges: { standard: true, secure: true, supportFetchAPI: true } }]);

let settings;
let toolchains;
let win = null;
let run = null;
let terminal = null;
let closing = false;
let workspace = null;

function themes() {
  const dir = resource('themes');
  return fs.readdirSync(dir).filter(f => f.endsWith('.json')).map(f => JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8')))
    .sort((a, b) => (a.appearance + a.name).localeCompare(b.appearance + b.name));
}

function createWindow() {
  const saved = settings.get().window || {};
  win = new BrowserWindow({
    width: saved.width || 1280, height: saved.height || 820, x: saved.x, y: saved.y,
    minWidth: 640, minHeight: 420, show: false, autoHideMenuBar: true,
    backgroundColor: nativeTheme.shouldUseDarkColors ? '#1B1F27' : '#FBFAF7',
    icon: path.join(ROOT, 'build', 'icon.png'),
    webPreferences: { preload: path.join(__dirname, 'preload.js'), contextIsolation: true, sandbox: true, nodeIntegration: false, spellcheck: false },
  });
  if (saved.maximized) win.maximize();
  win.once('ready-to-show', () => win.show());
  win.loadURL('kaimara://app/index.html');
  // Links open in the browser; the window itself never navigates away.
  win.webContents.setWindowOpenHandler(({ url }) => { if (/^https?:/.test(url)) shell.openExternal(url); return { action: 'deny' }; });
  win.webContents.on('will-navigate', (e, url) => { if (!url.startsWith('kaimara://app/')) e.preventDefault(); });
  win.on('close', e => {
    if (!closing) { e.preventDefault(); win.webContents.send('menu', 'quit'); return; }
    const b = win.getNormalBounds();
    settings.set({ window: { ...b, maximized: win.isMaximized() } });
  });
  win.on('closed', () => { win = null; });
}

function menu() {
  const send = cmd => () => win && win.webContents.send('menu', cmd);
  const template = [
    { label: '&File', submenu: [
      { label: 'New File', accelerator: 'CmdOrCtrl+N', registerAccelerator: false, click: send('new') },
      { label: 'Open File…', accelerator: 'CmdOrCtrl+O', registerAccelerator: false, click: send('openFile') },
      { label: 'Open Folder…', accelerator: 'CmdOrCtrl+Shift+O', registerAccelerator: false, click: send('openFolder') },
      { type: 'separator' },
      { label: 'Save', accelerator: 'CmdOrCtrl+S', registerAccelerator: false, click: send('save') },
      { label: 'Save As…', accelerator: 'CmdOrCtrl+Shift+S', registerAccelerator: false, click: send('saveAs') },
      { type: 'separator' },
      { label: 'Close Tab', accelerator: 'CmdOrCtrl+W', registerAccelerator: false, click: send('closeTab') },
      { label: 'Quit', accelerator: 'CmdOrCtrl+Q', registerAccelerator: false, click: send('quit') },
    ] },
    { label: '&Edit', submenu: [
      { role: 'undo' }, { role: 'redo' }, { type: 'separator' }, { role: 'cut' }, { role: 'copy' }, { role: 'paste' }, { role: 'selectAll' },
      { type: 'separator' },
      { label: 'Find', accelerator: 'CmdOrCtrl+F', registerAccelerator: false, click: send('find') },
      { label: 'Find in Files', accelerator: 'CmdOrCtrl+Shift+F', registerAccelerator: false, click: send('findInFiles') },
      { label: 'Toggle Comment', accelerator: 'CmdOrCtrl+/', registerAccelerator: false, click: send('comment') },
    ] },
    { label: '&Go', submenu: [
      { label: 'Go to File…', accelerator: 'CmdOrCtrl+P', registerAccelerator: false, click: send('goToFile') },
      { label: 'Next Tab', accelerator: 'Ctrl+Tab', registerAccelerator: false, click: send('nextTab') },
      { label: 'Previous Tab', accelerator: 'Ctrl+Shift+Tab', registerAccelerator: false, click: send('prevTab') },
    ] },
    { label: '&Run', submenu: [
      { label: 'Run', accelerator: 'CmdOrCtrl+R', registerAccelerator: false, click: send('run') },
      { label: 'Run', accelerator: 'F5', registerAccelerator: false, visible: false, click: send('run') },
      { label: 'Stop', accelerator: 'CmdOrCtrl+.', registerAccelerator: false, click: send('stop') },
      { type: 'separator' },
      { label: 'Trace', accelerator: 'CmdOrCtrl+Shift+R', registerAccelerator: false, click: send('trace') },
    ] },
    { label: '&View', submenu: [
      { label: 'Theme…', accelerator: 'CmdOrCtrl+K', registerAccelerator: false, click: send('theme') },
      { label: 'Toggle Sidebar', accelerator: 'CmdOrCtrl+B', registerAccelerator: false, click: send('sidebar') },
      { label: 'Source Control', accelerator: 'CmdOrCtrl+Shift+G', registerAccelerator: false, click: send('git') },
      { label: 'Markdown Preview', accelerator: 'CmdOrCtrl+Shift+V', registerAccelerator: false, click: send('preview') },
      { label: 'Toggle Panel', accelerator: 'CmdOrCtrl+J', registerAccelerator: false, click: send('panel') },
      { label: 'Terminal', accelerator: 'Ctrl+`', registerAccelerator: false, click: send('terminal') },
      { type: 'separator' },
      { label: 'Bigger Text', accelerator: 'CmdOrCtrl+=', registerAccelerator: false, click: send('bigger') },
      { label: 'Smaller Text', accelerator: 'CmdOrCtrl+-', registerAccelerator: false, click: send('smaller') },
      { type: 'separator' },
      { role: 'togglefullscreen' },
      ...(app.isPackaged ? [] : [{ role: 'toggleDevTools' }]),
    ] },
  ];
  Menu.setApplicationMenu(Menu.buildFromTemplate(template));
}

function handlers() {
  const h = (name, f) => ipcMain.handle(name, (_e, ...args) => f(...args));
  h('boot', () => ({
    settings: settings.get(), themes: themes(), dark: nativeTheme.shouldUseDarkColors, version: app.getVersion(),
    open: process.env.KAIMARA_OPEN || openArgument() || null, home: app.getPath('home'), sep: path.sep,
  }));
  h('settings:set', patch => settings.set(patch));
  h('dialog:openFolder', async () => {
    const r = await dialog.showOpenDialog(win, { properties: ['openDirectory', 'createDirectory'] });
    return r.canceled ? null : r.filePaths[0];
  });
  h('dialog:openFile', async () => {
    const r = await dialog.showOpenDialog(win, { properties: ['openFile', 'multiSelections'] });
    return r.canceled ? [] : r.filePaths;
  });
  h('dialog:saveAs', async defaultPath => {
    const r = await dialog.showSaveDialog(win, { defaultPath });
    return r.canceled ? null : r.filePath;
  });
  h('dialog:confirmClose', async names => {
    const r = await dialog.showMessageBox(win, {
      type: 'question', buttons: ['Save', "Don't Save", 'Cancel'], defaultId: 0, cancelId: 2, noLink: true,
      message: names.length === 1 ? `Save the changes to ${names[0]}?` : `Save the changes to ${names.length} files?`,
      detail: "Changes are lost if you don't save them.",
    });
    return ['save', 'discard', 'cancel'][r.response];
  });
  h('fs:list', dir => files.list(dir));
  h('fs:read', file => files.read(file).catch(e => ({ error: e.code === 'ENOENT' ? 'This file no longer exists.' : e.message })));
  h('fs:write', (file, text, crlf) => files.write(file, text, crlf).catch(e => ({ error: e.message })));
  h('fs:walk', root => files.walk(root));
  h('fs:search', (root, query) => files.search(root, String(query || '')));
  h('fs:create', (dir, name, isDir) => files.create(dir, name, isDir));
  h('fs:rename', (from, name) => files.rename(from, name));
  h('fs:mtime', file => files.mtime(file));
  h('fs:trash', p => shell.trashItem(p).then(() => ({ ok: true }), e => ({ error: e.message })));
  h('fs:reveal', p => { shell.showItemInFolder(p); });
  h('dialog:confirmDelete', async (name, isDir) => {
    const r = await dialog.showMessageBox(win, {
      type: 'question', buttons: [process.platform === 'win32' ? 'Move to Recycle Bin' : 'Move to Trash', 'Cancel'], defaultId: 0, cancelId: 1, noLink: true,
      message: `Delete ${name}?`, detail: isDir ? 'The folder and everything in it are moved to the trash.' : 'The file is moved to the trash.',
    });
    return r.response === 0;
  });
  h('fs:exists', p => { try { const s = fs.statSync(p); return s.isDirectory() ? 'dir' : 'file'; } catch { return null; } });

  h('run:start', async ({ file }) => {
    if (run) { run.stop(); run = null; }
    const cwd = path.dirname(file), name = path.basename(file);
    const r = recipes.recipe(name, files.firstLine(file));
    if (!r) return { unknown: true };
    if (r.open) { shell.openPath(file); return { opened: name }; }
    // The user's own programs first, then the languages Kaimara installed.
    const env = await toolchains.pathWith();
    const resolved = recipes.resolve(r, { env });
    if (resolved.missing) {
      const managed = toolchains.managed(resolved.missing.tool);
      return { missing: { ...resolved.missing, managed, managedName: managed.length ? toolchains.name(managed) : null } };
    }
    const id = Date.now();
    const pump = new OutputPump((text, stream) => win && win.webContents.send('run:data', id, text, stream));
    const mine = new Run(resolved, {
      cwd, env,
      onData: (text, stream) => pump.push(text, stream),
      onEnd: result => { pump.flush(); if (run === mine) run = null; if (win) win.webContents.send('run:end', id, result); },
    });
    run = mine;
    mine.start();
    return { id, shown: resolved.shown };
  });
  h('run:input', text => { if (run) run.write(text); });
  h('run:stop', () => { if (run) run.stop(); toolchains.stop(); });
  h('run:install', async tools => {
    const allowed = tools.filter(t => typeof t === 'string' && /^[a-z0-9-]+$/.test(t));
    return toolchains.install(allowed, text => win && win.webContents.send('install:data', text));
  });

  h('trace:info', file => {
    const language = tracing.languageOf(file);
    return language ? { language, inputName: tracing.INPUT_NAME[language] } : null;
  });
  h('trace:run', async ({ code, file, stdin }) => tracing.trace({
    code, fileName: path.basename(file), stdin, directory: path.dirname(file),
    support: path.join(app.getPath('userData'), 'trace'), tracers: resource('tracing', 'Tracers'), tools: await tracing.findTools(await toolchains.pathWith()),
  }));
  h('term:start', async ({ cwd, cols, rows }) => {
    if (terminal) terminal.kill();
    const dir = cwd && fs.existsSync(cwd) ? cwd : app.getPath('home');
    try {
      // Languages Kaimara installed are on the terminal's PATH too.
      const mine = terminal = new Terminal({
        cwd: dir, cols, rows, env: await toolchains.pathWith(),
        onData: data => { if (terminal === mine && win) win.webContents.send('term:data', data); },
        onExit: code => { if (terminal === mine) { terminal = null; if (win) win.webContents.send('term:exit', code); } },
      });
      return { shell: path.basename(mine.shell) };
    } catch (e) { terminal = null; return { error: e.message }; }
  });
  h('term:input', data => { if (terminal) terminal.write(data); });
  h('term:resize', (cols, rows) => { if (terminal) terminal.resize(cols, rows); });
  h('term:kill', () => { if (terminal) { terminal.kill(); terminal = null; } });
  h('git:status', dir => git.status(dir).catch(() => ({ repo: false })));
  h('git:stage', (dir, paths) => git.stage(dir, paths));
  h('git:unstage', (dir, paths) => git.unstage(dir, paths));
  h('git:commit', (dir, message, all) => git.commit(dir, message, all));
  h('window:setTitle', title => { if (win) win.setTitle(title); });
  h('window:setDirty', dirty => { if (win && process.platform === 'darwin') win.setDocumentEdited(dirty); });
  h('window:close', () => { closing = true; if (run) run.stop(); if (terminal) terminal.kill(); if (win) win.close(); });
  h('workspace', dir => { workspace = typeof dir === 'string' ? path.resolve(dir) : null; });
  h('openExternal', url => { if (/^https?:\/\//.test(url)) return shell.openExternal(url); });
}

/** A file or folder named on the command line (`kaimara notes.py`, or "Open with"). */
function openArgument(argv = process.argv) {
  const rest = argv.slice(app.isPackaged ? 1 : 2).filter(a => !a.startsWith('-'));
  const p = rest[rest.length - 1];
  return p && fs.existsSync(p) ? path.resolve(p) : null;
}

const PICTURES = { '.png': 'image/png', '.jpg': 'image/jpeg', '.jpeg': 'image/jpeg', '.gif': 'image/gif', '.webp': 'image/webp', '.svg': 'image/svg+xml', '.bmp': 'image/bmp', '.ico': 'image/x-icon' };
const MIME = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.json': 'application/json', '.woff2': 'font/woff2', '.png': 'image/png', '.svg': 'image/svg+xml' };

app.whenReady().then(() => {
  settings = new Settings(app.getPath('userData'));
  toolchains = new Toolchains(process.env.KAIMARA_TOOLCHAINS || path.join(app.getPath('userData'), 'toolchains'));
  // The page and the trace viewer are served from one origin, so they can talk to each other.
  protocol.handle('kaimara', request => {
    const url = new URL(request.url);
    const rel = decodeURIComponent(url.pathname).replace(/^\/+/, '');
    // Pictures for the Markdown preview: picture files only, and only from inside the open folder.
    if (rel === 'file') {
      const wanted = path.resolve(url.searchParams.get('p') || '');
      const inside = workspace && (wanted + path.sep).startsWith(workspace + path.sep);
      if (!inside || !PICTURES[path.extname(wanted).toLowerCase()]) return new Response('', { status: 403 });
      return net.fetch(pathToFileURL(wanted).toString()).then(r => new Response(r.body, {
        status: r.status, headers: { 'content-type': PICTURES[path.extname(wanted).toLowerCase()], 'cache-control': 'no-store', 'x-content-type-options': 'nosniff' },
      })).catch(() => new Response('', { status: 404 }));
    }
    const base = rel === 'viewer.html' ? resource('tracing') : path.join(ROOT, 'dist');
    const file = path.normalize(path.join(base, rel));
    if (!file.startsWith(base)) return new Response('', { status: 403 });
    return net.fetch(pathToFileURL(file).toString()).then(r => new Response(r.body, {
      status: r.status, headers: { 'content-type': MIME[path.extname(file)] || 'application/octet-stream', 'cache-control': 'no-store' },
    })).catch(() => new Response('', { status: 404 }));
  });
  handlers();
  menu();
  createWindow();
  nativeTheme.on('updated', () => win && win.webContents.send('systemTheme', nativeTheme.shouldUseDarkColors));
});

const single = app.requestSingleInstanceLock();
if (!single && !process.env.KAIMARA_USERDATA) app.quit();
app.on('second-instance', (_e, argv) => {
  if (!win) return;
  if (win.isMinimized()) win.restore();
  win.focus();
  const p = openArgument(argv);
  if (p) win.webContents.send('menu', 'open', p);
});
app.on('window-all-closed', () => app.quit());
