// The terminal panel: xterm.js in the page, a real shell behind it.
import { Terminal } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';

const css = name => getComputedStyle(document.documentElement).getPropertyValue(name).trim();

/** xterm colours from the current theme (read from the page's variables). */
export function termTheme() {
  const text = css('--text'), muted = css('--muted');
  const c = { red: css('--bad'), green: css('--good'), yellow: css('--syn-number'), blue: css('--syn-function'), magenta: css('--syn-keyword'), cyan: css('--syn-type') };
  return {
    background: css('--panel'), foreground: text, cursor: css('--caret'), cursorAccent: css('--panel'), selectionBackground: css('--selection'),
    black: css('--sidebar'), white: text, brightBlack: muted, brightWhite: text,
    ...c, brightRed: c.red, brightGreen: c.green, brightYellow: c.yellow, brightBlue: c.blue, brightMagenta: c.magenta, brightCyan: c.cyan,
  };
}

export function createTerminal(host, api, cwd) {
  const term = new Terminal({
    fontFamily: css('--mono'), fontSize: 13, lineHeight: 1.25, cursorBlink: true, cursorStyle: 'bar', cursorWidth: 2,
    scrollback: 5000, theme: termTheme(), allowProposedApi: false, convertEol: false,
  });
  const fit = new FitAddon();
  term.loadAddon(fit);
  term.open(host);
  // Copy and paste as in other terminals: Ctrl+Shift+C and Ctrl+Shift+V (plain Ctrl+C interrupts).
  term.attachCustomKeyEventHandler(e => {
    if (e.type !== 'keydown' || !e.ctrlKey || !e.shiftKey) return true;
    if (e.code === 'KeyC') { const s = term.getSelection(); if (s) navigator.clipboard.writeText(s); return false; }
    if (e.code === 'KeyV') { navigator.clipboard.readText().then(t => { if (t) term.paste(t); }).catch(() => {}); return false; }
    return true;
  });
  let alive = false, started = false;
  const size = () => { try { fit.fit(); } catch { /* not laid out yet */ } return { cols: term.cols, rows: term.rows }; };

  async function start() {
    started = true;
    const { cols, rows } = size();
    const r = await api.term.start({ cwd: cwd(), cols, rows });
    if (r.error) { term.writeln(`The terminal could not start: ${r.error}`); return; }
    alive = true;
  }
  term.onData(data => { if (alive) api.term.input(data); else if (data === '\r') { term.reset(); start(); } });
  api.term.onData(data => term.write(data));
  api.term.onExit(() => { alive = false; term.write('\r\n\x1b[2mThe shell ended. Press Enter to start another.\x1b[0m\r\n'); });
  new ResizeObserver(() => {
    if (host.offsetParent === null) return;
    const { cols, rows } = size();
    if (alive) api.term.resize(cols, rows);
  }).observe(host);

  return {
    term,
    show() { if (!started) start(); else size(); term.focus(); },
    theme() { term.options.theme = termTheme(); },
    get alive() { return alive; },
  };
}
