'use strict';
// Small settings kept as one JSON file in the user-data folder.

const fs = require('node:fs');
const path = require('node:path');

const DEFAULTS = { theme: 'system', lightTheme: 'paper', darkTheme: 'dusk', folder: null, sidebarWidth: 240, panelHeight: 260, fontSize: 14, recent: [], window: null, session: null };

class Settings {
  constructor(dir) { this.file = path.join(dir, 'settings.json'); this.data = { ...DEFAULTS }; this.load(); }
  load() {
    try { this.data = { ...DEFAULTS, ...JSON.parse(fs.readFileSync(this.file, 'utf8')) }; } catch { /* first run or unreadable: defaults */ }
  }
  get() { return { ...this.data }; }
  set(patch) {
    Object.assign(this.data, patch);
    try {
      fs.mkdirSync(path.dirname(this.file), { recursive: true });
      fs.writeFileSync(this.file + '.tmp', JSON.stringify(this.data, null, 1));
      fs.renameSync(this.file + '.tmp', this.file);
    } catch { /* a read-only profile still runs; it just forgets */ }
    return this.get();
  }
}

module.exports = { Settings, DEFAULTS };
