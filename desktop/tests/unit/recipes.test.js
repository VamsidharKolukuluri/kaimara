'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const path = require('node:path');
const { recipe, resolve, shown, candidates, toolInfo } = require('../../src/main/recipes');

const find = table => names => { for (const n of names) if (table[n]) return table[n]; return null; };

test('every platform gets the Mac app\'s languages, as programs and arguments, not shell text', () => {
  assert.deepEqual(recipe('a b.py', '', 'linux').steps, [{ tool: 'python', args: ['-u', 'a b.py'] }]);
  assert.deepEqual(recipe('x.ts', '', 'win32').steps, [{ tool: 'npx', args: ['--yes', 'tsx', 'x.ts'] }]);
  assert.equal(recipe('notes.txt', '', 'linux'), null);
  assert.equal(recipe('run.bat', '', 'linux'), null, 'batch files only run on Windows');
  assert.equal(recipe('page.HTML', '', 'linux').open, 'page.HTML');
});

test('compiled languages build into a temporary folder and then run the result', () => {
  const r = recipe('main.cpp', '', 'linux', '/tmp');
  assert.equal(r.mkdir, path.join('/tmp', 'kaimara-run'));
  assert.deepEqual(r.steps[0], { tool: 'c++', args: ['-std=c++20', '-Wall', '-g', 'main.cpp', '-o', path.join('/tmp', 'kaimara-run', 'main')] });
  assert.deepEqual(r.steps[1], { program: path.join('/tmp', 'kaimara-run', 'main'), args: [] });
  assert.ok(recipe('main.c', '', 'win32', 'C:\\T').steps[1].program.endsWith('main.exe'), 'Windows programs end in .exe');
  const j = recipe('Main.java', '', 'linux', '/tmp');
  assert.deepEqual(j.steps.map(s => s.tool), ['javac', 'java']);
  assert.deepEqual(j.steps[1].args.slice(-1), ['Main']);
});

test('a #! line decides for a file with no known extension, except on Windows', () => {
  assert.deepEqual(recipe('tool', '#!/usr/bin/env python3', 'linux').steps, [{ program: '/usr/bin/env', args: ['python3', 'tool'] }]);
  assert.equal(recipe('tool', '#!/usr/bin/env python3', 'win32'), null);
  assert.equal(recipe('tool', 'plain text', 'linux'), null);
});

test('tools are looked for under the names each platform uses', () => {
  assert.deepEqual(candidates('python', 'win32'), ['python', 'py', 'python3']);
  assert.deepEqual(candidates('python', 'linux'), ['python3', 'python']);
  const lin = resolve(recipe('a.py', '', 'linux'), { platform: 'linux', find: find({ python3: '/usr/bin/python3' }) });
  assert.deepEqual(lin.steps, [{ program: '/usr/bin/python3', args: ['-u', 'a.py'], tool: 'python' }]);
  assert.equal(lin.shown, 'python3 -u a.py');
  const launcher = resolve(recipe('a.py', '', 'win32'), { platform: 'win32', find: find({ py: 'C:\\Windows\\py.exe' }) });
  assert.deepEqual(launcher.steps[0].args, ['-3', '-u', 'a.py'], 'the py launcher is told which Python');
});

test('a missing tool comes back with its everyday name and how to install it here', () => {
  const none = () => null;
  const w = resolve(recipe('a.py', '', 'win32'), { platform: 'win32', find: none });
  assert.deepEqual(w.missing, { tool: 'python', name: 'Python', install: 'winget install Python.Python.3.13', command: true });
  const l = resolve(recipe('a.go', '', 'linux'), { platform: 'linux', find: none });
  assert.equal(l.missing.name, 'Go');
  assert.match(l.missing.install, /apt install golang/);
  assert.deepEqual(toolInfo('fish', 'linux'), { name: 'fish', install: 'Your package manager has it.', command: false });
  assert.deepEqual(toolInfo('nim', 'win32'), { name: 'Nim', install: 'winget search Nim', command: true });
  assert.equal(toolInfo('swift', 'linux').command, false, 'a pointer to a web page is not a command to copy');
  // The build step is found but the runtime is not: say so before anything is compiled.
  const half = resolve(recipe('Main.java', '', 'linux'), { platform: 'linux', find: find({ javac: '/usr/bin/javac' }) });
  assert.equal(half.missing.tool, 'java');
});

test('the line shown above the output is readable: plain names, quotes only where needed, $TMP for the build folder', () => {
  const out = path.join('/tmp', 'kaimara-run');
  const steps = [{ program: '/usr/bin/c++', tool: 'c++', args: ['my file.cpp', '-o', path.join(out, 'my file')] }, { program: path.join(out, 'my file'), args: [] }];
  assert.equal(shown(steps, out), 'c++ "my file.cpp" -o "$TMP/my file" && "$TMP/my file"');
  assert.equal(shown([{ program: 'C:\\Py\\python.exe', tool: 'python', args: ['-u', 'a.py'] }]), 'python -u a.py');
});
