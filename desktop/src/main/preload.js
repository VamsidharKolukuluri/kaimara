'use strict';
// The only bridge between the page and the system: named calls, nothing general.
const { contextBridge, ipcRenderer, webUtils } = require('electron');

const call = name => (...args) => ipcRenderer.invoke(name, ...args);
const on = name => handler => {
  const f = (_e, ...args) => handler(...args);
  ipcRenderer.on(name, f);
  return () => ipcRenderer.removeListener(name, f);
};

contextBridge.exposeInMainWorld('kaimara', {
  platform: process.platform,
  boot: call('boot'),
  settings: { set: call('settings:set') },
  dialog: { openFolder: call('dialog:openFolder'), openFile: call('dialog:openFile'), saveAs: call('dialog:saveAs'), confirmClose: call('dialog:confirmClose'), confirmDelete: call('dialog:confirmDelete') },
  fs: { list: call('fs:list'), read: call('fs:read'), write: call('fs:write'), walk: call('fs:walk'), search: call('fs:search'), exists: call('fs:exists'), create: call('fs:create'), rename: call('fs:rename'), mtime: call('fs:mtime'), trash: call('fs:trash'), reveal: call('fs:reveal') },
  run: { start: call('run:start'), input: call('run:input'), stop: call('run:stop'), install: call('run:install'), onData: on('run:data'), onEnd: on('run:end'), onInstallData: on('install:data') },
  trace: { info: call('trace:info'), run: call('trace:run') },
  term: { start: call('term:start'), input: call('term:input'), resize: call('term:resize'), kill: call('term:kill'), onData: on('term:data'), onExit: on('term:exit') },
  git: { status: call('git:status'), stage: call('git:stage'), unstage: call('git:unstage'), commit: call('git:commit') },
  window: { setTitle: call('window:setTitle'), setDirty: call('window:setDirty'), close: call('window:close') },
  openExternal: call('openExternal'),
  /** The path of a file dropped on the window. */
  pathOf: file => { try { return webUtils.getPathForFile(file); } catch { return null; } },
  workspace: call('workspace'),
  onMenu: on('menu'),
  onSystemTheme: on('systemTheme'),
});
