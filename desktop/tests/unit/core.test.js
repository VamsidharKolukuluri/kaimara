'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { Run, capture, cmdQuote } = require('../../src/main/runner');
const files = require('../../src/main/files');
const { parseStatus } = require('../../src/main/git');
const gitOps = require('../../src/main/git');
const tracing = require('../../src/main/trace');
const { Settings } = require('../../src/main/settings');

const tmp = () => fs.mkdtempSync(path.join(os.tmpdir(), 'kaimara-test-'));
const node = process.execPath;

function runToEnd(steps, { cwd = tmp(), mkdir, feed } = {}) {
  return new Promise(resolve => {
    let out = '', err = '';
    const r = new Run({ steps, mkdir }, { cwd, onData: (t, s) => { if (s === 'out') out += t; else err += t; }, onEnd: result => resolve({ ...result, out, err }) });
    r.start();
    if (feed) feed(r);
  });
}

test('a run streams output, passes typed input on, and reports the exit status', async () => {
  const echo = "process.stdin.once('data', d => { console.log('got ' + String(d).trim()); process.exit(3); })";
  const r = await runToEnd([{ program: node, args: ['-e', echo] }], { feed: run => setTimeout(() => run.write('hello\n'), 150) });
  assert.equal(r.out.trim(), 'got hello');
  assert.equal(r.status, 3);
  assert.equal(r.stopped, false);
});

test('steps run in order and stop at the first that fails', async () => {
  const dir = tmp();
  const ok = await runToEnd([{ program: node, args: ['-e', "require('fs').writeFileSync('built.txt','1')"] }, { program: node, args: ['-e', "console.log(require('fs').readFileSync('built.txt','utf8'))"] }], { cwd: dir, mkdir: path.join(dir, 'out') });
  assert.equal(ok.out.trim(), '1');
  assert.ok(fs.existsSync(path.join(dir, 'out')), 'the build folder is made first');
  const bad = await runToEnd([{ program: node, args: ['-e', 'process.exit(2)'] }, { program: node, args: ['-e', "console.log('never')"] }]);
  assert.equal(bad.status, 2);
  assert.equal(bad.out, '');
});

test('Stop ends a program that would never finish, and a missing program is an error, not a crash', async () => {
  const t0 = Date.now();
  const r = await runToEnd([{ program: node, args: ['-e', 'setInterval(() => {}, 1000)'] }], { feed: run => setTimeout(() => run.stop(), 200) });
  assert.equal(r.stopped, true);
  assert.ok(Date.now() - t0 < 5000);
  const missing = await runToEnd([{ program: path.join(tmp(), 'no-such-program'), args: [] }]);
  assert.equal(missing.status, 127);
  assert.ok(missing.error);
});

test('capture enforces its time limit', async () => {
  const r = await capture(node, ['-e', 'setInterval(() => {}, 1000)'], { timeout: 300 });
  assert.equal(r.timedOut, true);
  const ok = await capture(node, ['-e', "process.stdin.on('data', d => process.stdout.write(String(d).toUpperCase()))"], { input: 'abc' });
  assert.equal(ok.out, 'ABC');
});

test('arguments for batch files are quoted the way cmd.exe reads them', () => {
  assert.equal(cmdQuote('plain'), 'plain');
  assert.equal(cmdQuote('two words'), '"two words"');
  assert.equal(cmdQuote('say "hi"'), '"say \\"hi\\""');
  assert.equal(cmdQuote(''), '""');
});

test('folders list folders first and hide what is not the user\'s writing', async () => {
  const dir = tmp();
  for (const d of ['src', '.git', 'node_modules', 'Docs']) fs.mkdirSync(path.join(dir, d));
  for (const f of ['b.txt', 'A.txt', 'a10.txt', 'a2.txt']) fs.writeFileSync(path.join(dir, f), '');
  assert.deepEqual((await files.list(dir)).map(e => e.name), ['Docs', 'src', 'A.txt', 'a2.txt', 'a10.txt', 'b.txt']);
  fs.writeFileSync(path.join(dir, 'src', 'x.py'), '');
  assert.deepEqual(await files.walk(dir), ['A.txt', 'a10.txt', 'a2.txt', 'b.txt', path.join('src', 'x.py')]);
});

test('a file keeps its own line endings when saved, and what is not text is refused', async () => {
  const dir = tmp();
  const f = path.join(dir, 'w.txt');
  fs.writeFileSync(f, 'one\r\ntwo\r\n');
  const r = await files.read(f);
  assert.equal(r.text, 'one\ntwo\n');
  assert.equal(r.crlf, true);
  await files.write(f, 'one\ntwo\nthree\n', r.crlf);
  assert.equal(fs.readFileSync(f, 'utf8'), 'one\r\ntwo\r\nthree\r\n');
  assert.deepEqual(fs.readdirSync(dir), ['w.txt'], 'no temporary file is left behind');
  fs.writeFileSync(path.join(dir, 'bin'), Buffer.from([1, 0, 2]));
  assert.match((await files.read(path.join(dir, 'bin'))).error, /not text/);
  assert.equal(files.firstLine(f), 'one');
});

test('new files and renames never replace what is already there, and odd names are refused', async () => {
  const dir = tmp();
  fs.writeFileSync(path.join(dir, 'kept.txt'), 'keep');
  assert.match((await files.create(dir, 'kept.txt', false)).error, /already exists/);
  assert.equal(fs.readFileSync(path.join(dir, 'kept.txt'), 'utf8'), 'keep');
  const made = await files.create(dir, ' new.py ', false);
  assert.equal(made.path, path.join(dir, 'new.py'));
  assert.ok((await files.create(dir, 'sub', true)).path);
  assert.match((await files.rename(made.path, 'kept.txt')).error, /already exists/);
  assert.equal((await files.rename(made.path, 'renamed.py')).path, path.join(dir, 'renamed.py'));
  for (const bad of ['', '  ', '.', '..', 'a/b', 'a\\b']) assert.equal(files.validName(bad), false, JSON.stringify(bad));
  assert.ok(await files.mtime(path.join(dir, 'kept.txt')) > 0);
  assert.equal(await files.mtime(path.join(dir, 'gone')), null);
});

test('git status is read into a branch and changed files, renames included', () => {
  const s = parseStatus('## main...origin/main [ahead 1]\0 M src/a.py\0?? new file.txt\0R  now.txt\0before.txt\0');
  assert.equal(s.branch, 'main');
  assert.deepEqual(s.changed, [
    { path: 'src/a.py', code: 'M', staged: false, unstaged: true },
    { path: 'new file.txt', code: '??', staged: false, unstaged: true },
    { path: 'now.txt', code: 'R', staged: true, unstaged: false }]);
  // Staged, then edited again: it is in both lists.
  assert.deepEqual(parseStatus('## main\0MM both.py\0').changed, [{ path: 'both.py', code: 'MM', staged: true, unstaged: true }]);
  assert.equal(parseStatus('## No commits yet on trunk\0').branch, 'trunk');
});

test('a tracer\'s output becomes steps; its failures become sentences that name the user\'s file', () => {
  const work = path.join(os.tmpdir(), 'kaimara-trace-x');
  const good = tracing.parse(JSON.stringify({ ok: true, steps: [{ line: 1 }, { line: 2, crash: true }], truncated: true }), '', 0, 'main.py', 'hello.py', work);
  assert.deepEqual(good.steps, [{ line: 1, crash: false }, { line: 2, crash: true }]);
  assert.equal(good.truncated, true);
  const compile = tracing.parse(JSON.stringify({ ok: false, stage: 'compile', error: `${work}${path.sep}main.cpp:3: error` }), '', 1, 'main.cpp', 'sum.cpp', work);
  assert.deepEqual(compile, { ok: false, stage: 'compile', message: 'sum.cpp:3: error' });
  assert.match(tracing.parse('', 'Traceback\n  boom', 1, 'main.py', 'a.py', work).message, /boom/);
  assert.match(tracing.parse('', '', 9, 'main.py', 'a.py', work).message, /exit 9/);
  assert.equal(tracing.languageOf('A.CPP'), 'cpp');
  assert.equal(tracing.languageOf('a.rs'), null);
});

test('settings survive a restart and an unreadable file falls back to defaults', () => {
  const dir = tmp();
  new Settings(dir).set({ theme: 'nord', fontSize: 16 });
  assert.equal(new Settings(dir).get().theme, 'nord');
  fs.writeFileSync(path.join(dir, 'settings.json'), '{ not json');
  assert.equal(new Settings(dir).get().theme, 'system');
});

test('stopping when nothing is being installed does not cancel the next install', async () => {
  const { Toolchains } = require('../../src/main/toolchains');
  const tc = new Toolchains(tmp());
  tc.stop();
  assert.ok(!tc.stopped);
  assert.deepEqual(tc.managed('javac'), ['java']);
  assert.deepEqual(tc.managed('ruby'), []);
  assert.equal(tc.name(['java', 'kotlin']), 'Java and kotlin');
  assert.deepEqual(await tc.binPaths(), [], 'nothing installed yet: nothing to search');
  const env = tc.env({ PATH: 'x' });
  assert.ok(env.MISE_DATA_DIR.startsWith(tc.dir) && env.MISE_CARGO_HOME.startsWith(tc.dir), 'everything stays inside Kaimara\'s folder');
});

test('the installer is asked for by version, for this system and processor', () => {
  const { Toolchains } = require('../../src/main/toolchains');
  assert.equal(new Toolchains('/t', 'win32', 'x64').url('2026.12.6'), 'https://mise.jdx.dev/v2026.12.6/mise-v2026.12.6-windows-x64.zip');
  assert.equal(new Toolchains('/t', 'linux', 'arm64').url('2026.12.6'), 'https://mise.jdx.dev/v2026.12.6/mise-v2026.12.6-linux-arm64.tar.gz');
  assert.equal(new Toolchains('/t', 'linux', 'x64').url(null), 'https://mise.jdx.dev/mise-latest-linux-x64.tar.gz');
  assert.ok(new Toolchains('/t', 'win32', 'x64').mise.endsWith('mise.exe'));
});


test('staging, unstaging and committing work from the first commit on', async t => {
  const { which } = require('../../src/main/recipes');
  if (!which(['git'])) return t.skip('git is not installed');
  const { execFileSync } = require('node:child_process');
  const dir = tmp();
  const run = (...args) => execFileSync('git', ['-C', dir, ...args], { encoding: 'utf8' });
  run('init', '-q'); run('config', 'user.name', 'Test'); run('config', 'user.email', 'test@example.com'); run('config', 'commit.gpgsign', 'false');
  fs.writeFileSync(path.join(dir, 'a.txt'), 'a'); fs.writeFileSync(path.join(dir, 'b.txt'), 'b');
  assert.deepEqual(await gitOps.stage(dir, ['a.txt', 'b.txt']), { ok: true });
  assert.deepEqual(await gitOps.unstage(dir, ['b.txt']), { ok: true }, 'unstaging works before there is any commit');
  let s = await gitOps.status(dir);
  assert.deepEqual(s.changed.map(c => [c.path, c.staged]), [['a.txt', true], ['b.txt', false]]);
  assert.match((await gitOps.commit(dir, '  ', false)).error, /message/);
  assert.deepEqual(await gitOps.commit(dir, 'first', false), { ok: true });
  assert.deepEqual((await gitOps.status(dir)).changed.map(c => c.path), ['b.txt'], 'only what was staged went in');
  assert.deepEqual(await gitOps.commit(dir, 'second', true), { ok: true });
  assert.equal((await gitOps.status(dir)).changed.length, 0);
  assert.deepEqual(run('log', '--format=%s').trim().split('\n'), ['second', 'first']);
  fs.writeFileSync(path.join(dir, 'a.txt'), 'a2');
  await gitOps.stage(dir, ['a.txt']);
  assert.deepEqual(await gitOps.unstage(dir, ['a.txt']), { ok: true });
  assert.equal(fs.readFileSync(path.join(dir, 'a.txt'), 'utf8'), 'a2', 'unstaging leaves the file as it is');
});

test('output is passed on in batches, and a flood keeps only its newest lines', async () => {
  const { OutputPump } = require('../../src/main/runner');
  const sent = [];
  const pump = new OutputPump((text, stream) => sent.push([text, stream]), { interval: 20, limit: 100 });
  pump.push('a', 'out'); pump.push('b', 'out'); pump.push('E', 'err'); pump.push('c', 'out');
  assert.deepEqual(sent, [], 'nothing is sent until the batch is due');
  await new Promise(r => setTimeout(r, 60));
  assert.deepEqual(sent, [['ab', 'out'], ['E', 'err'], ['c', 'out']], 'order and kind are kept');
  sent.length = 0;
  for (let i = 0; i < 100; i++) pump.push(`line ${i}\n`, 'out');
  pump.flush();
  assert.deepEqual(sent[0], ['', 'skipped'], 'the window is told that text was left out');
  const text = sent.slice(1).map(s => s[0]).join('');
  assert.ok(text.length <= 100 && text.endsWith('line 99\n') && text.startsWith('line '), JSON.stringify(text));
});

test('Find in Files reports the line and place of each match, and passes over what is not text', async () => {
  const dir = tmp();
  fs.mkdirSync(path.join(dir, 'src')); fs.mkdirSync(path.join(dir, 'node_modules'));
  fs.writeFileSync(path.join(dir, 'a.py'), 'x = 1\nprint("Total", x)\n');
  fs.writeFileSync(path.join(dir, 'src', 'b.txt'), 'the total is here\r\nand TOTAL again\r\n');
  fs.writeFileSync(path.join(dir, 'node_modules', 'c.js'), 'total');
  fs.writeFileSync(path.join(dir, 'bin.dat'), Buffer.from([116, 111, 116, 97, 108, 0, 1]));
  const any = await files.search(dir, 'total');
  assert.deepEqual(any.matches.map(m => [m.file, m.line, m.col]), [['a.py', 2, 8], [path.join('src', 'b.txt'), 1, 5], [path.join('src', 'b.txt'), 2, 5]]);
  assert.equal(any.matches[0].text, 'print("Total", x)');
  assert.deepEqual((await files.search(dir, 'TOTAL')).matches.map(m => m.line), [2], 'a capital letter asks for the exact case');
  assert.equal((await files.search(dir, 'total', 2)).more, true);
  assert.deepEqual((await files.search(dir, '')).matches, []);
});
