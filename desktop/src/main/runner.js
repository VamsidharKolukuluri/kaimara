'use strict';
// Runs a resolved recipe: its steps one after another, output streamed as it arrives,
// keyboard input passed on, and the whole process tree ended on Stop.

const { spawn, spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

/** cmd.exe quoting for one argument (used only for .cmd and .bat programs). */
function cmdQuote(arg) {
  if (arg !== '' && !/[\s"&|<>^()%!,;=]/.test(arg)) return arg;
  return '"' + arg.replace(/(\\*)"/g, '$1$1\\"').replace(/(\\+)$/, '$1$1') + '"';
}

/** Starts one program. Batch files cannot be started directly on Windows; they go through cmd. */
function start(program, args, options) {
  if (process.platform === 'win32' && /\.(cmd|bat)$/i.test(program)) {
    const line = [program, ...args].map(cmdQuote).join(' ');
    return spawn(process.env.ComSpec || 'cmd.exe', ['/d', '/s', '/c', `"${line}"`], { ...options, windowsVerbatimArguments: true });
  }
  return spawn(program, args, options);
}

/** Ends a process and everything it started. */
function killTree(child) {
  if (!child || child.exitCode !== null || !child.pid) return;
  if (process.platform === 'win32') {
    spawnSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { windowsHide: true });
  } else {
    try { process.kill(-child.pid, 'SIGKILL'); } catch { try { child.kill('SIGKILL'); } catch { /* gone */ } }
  }
}

class Run {
  /**
   * @param {{steps: {program: string, args: string[]}[], mkdir?: string}} resolved
   * @param {{cwd: string, env?: object, onData: (text: string, stream: 'out'|'err') => void, onEnd: (r: {status: number|null, signal: string|null, stopped: boolean, error?: string}) => void}} o
   */
  constructor(resolved, o) {
    this.resolved = resolved; this.o = o; this.child = null; this.stopped = false; this.ended = false;
  }

  start() {
    try { if (this.resolved.mkdir) fs.mkdirSync(this.resolved.mkdir, { recursive: true }); } catch (e) { return this.end({ status: 1, error: e.message }); }
    this.step(0);
  }

  step(i) {
    const s = this.resolved.steps[i];
    if (!s) return this.end({ status: 0 });
    const env = { ...process.env, ...(this.o.env || {}), PYTHONUNBUFFERED: '1', PYTHONIOENCODING: 'utf-8' };
    let child;
    try {
      child = start(s.program, s.args, { cwd: this.o.cwd, env, windowsHide: true, detached: process.platform !== 'win32' });
    } catch (e) { return this.end({ status: 127, error: e.message }); }
    this.child = child;
    child.stdout.on('data', d => this.o.onData(d.toString('utf8'), 'out'));
    child.stderr.on('data', d => this.o.onData(d.toString('utf8'), 'err'));
    child.stdin.on('error', () => { /* the program closed its input */ });
    child.on('error', e => this.end({ status: 127, error: `${path.basename(s.program)}: ${e.message}` }));
    child.on('close', (status, signal) => {
      if (this.stopped) return this.end({ status, signal, stopped: true });
      if (status === 0 && i + 1 < this.resolved.steps.length) return this.step(i + 1);
      this.end({ status, signal });
    });
  }

  /** Text typed in the Input box; a null ends the program's input. */
  write(text) {
    const stdin = this.child && this.child.stdin;
    if (!stdin || stdin.destroyed) return;
    if (text === null) stdin.end(); else stdin.write(text);
  }

  stop() { this.stopped = true; killTree(this.child); }

  end(r) {
    if (this.ended) return;
    this.ended = true;
    this.o.onEnd({ status: r.status ?? null, signal: r.signal ?? null, stopped: !!r.stopped, error: r.error });
  }
}

/** Runs a program to its end with a time limit; never rejects. */
function capture(program, args, { cwd, env, timeout = 60000, input } = {}) {
  return new Promise(resolve => {
    let out = '', err = '', timedOut = false, done = false;
    let child;
    const finish = r => { if (!done) { done = true; clearTimeout(timer); resolve(r); } };
    try { child = start(program, args, { cwd, env, windowsHide: true, detached: process.platform !== 'win32' }); }
    catch (e) { return resolve({ status: 127, out: '', err: e.message, timedOut: false }); }
    // After the time limit the tree is ended; if something still holds its pipes open, the wait ends anyway.
    const timer = setTimeout(() => { timedOut = true; killTree(child); setTimeout(() => finish({ status: null, out, err, timedOut }), 3000); }, timeout);
    child.stdout.on('data', d => { out += d.toString('utf8'); });
    child.stderr.on('data', d => { err += d.toString('utf8'); });
    child.on('error', e => finish({ status: 127, out, err: err + e.message, timedOut }));
    child.on('close', status => finish({ status, out, err, timedOut }));
    child.stdin.on('error', () => {});
    if (input != null) child.stdin.write(input);
    child.stdin.end();
  });
}

/**
 * Passes a program's output on in batches, a few times a second, and never more than the
 * window can draw: when a program prints faster than that, the oldest text of the batch is
 * dropped and the newest kept. Without it a program that prints without end floods the window
 * with messages and it stops answering.
 */
class OutputPump {
  constructor(send, { interval = 40, limit = 96 * 1024 } = {}) {
    this.send = send; this.interval = interval; this.limit = limit;
    this.parts = []; this.size = 0; this.timer = null; this.dropped = false;
  }
  push(text, stream) {
    const last = this.parts[this.parts.length - 1];
    if (last && last.stream === stream) last.text += text; else this.parts.push({ text, stream });
    this.size += text.length;
    while (this.size > this.limit && this.parts.length) {
      const first = this.parts[0], over = this.size - this.limit;
      this.dropped = true;
      if (first.text.length <= over && this.parts.length > 1) { this.size -= first.text.length; this.parts.shift(); }
      else {
        // Cut at a line start so no half line is shown.
        let cut = Math.min(over, first.text.length);
        const nl = first.text.indexOf('\n', cut);
        cut = nl >= 0 && nl - cut < 2000 ? nl + 1 : cut;
        first.text = first.text.slice(cut); this.size -= cut;
        if (!first.text && this.parts.length > 1) this.parts.shift();
        break;
      }
    }
    if (!this.timer) this.timer = setTimeout(() => this.flush(), this.interval);
  }
  flush() {
    clearTimeout(this.timer); this.timer = null;
    const parts = this.parts, dropped = this.dropped;
    this.parts = []; this.size = 0; this.dropped = false;
    if (dropped) this.send('', 'skipped');
    for (const p of parts) if (p.text) this.send(p.text, p.stream);
  }
}

module.exports = { Run, OutputPump, capture, killTree, cmdQuote };
