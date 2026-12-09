'use strict';
// Drives the real app (Electron) through what a person does: open a folder, edit, save, run, trace.
const { test, expect, _electron: electron } = require('@playwright/test');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const SHOTS = path.join(ROOT, 'test-results', 'shots');
const have = name => {
  const exts = process.platform === 'win32' ? ['.exe', '.cmd', '.bat', ''] : [''];
  return (process.env.PATH || '').split(path.delimiter).some(d => exts.some(e => { try { return fs.statSync(path.join(d, name + e)).size > 0; } catch { return false; } }));
};
const PYTHON = have('python3') || have('python') || have('py');

let app, page, folder, profile, toolchains;

async function launch(env = {}) {
  // KAIMARA_APP points the same checks at the packaged program (what people download).
  const packaged = process.env.KAIMARA_APP;
  app = await electron.launch({
    ...(packaged ? { executablePath: packaged } : {}),
    args: [...(packaged ? [] : [ROOT]), ...(process.platform === 'linux' ? ['--no-sandbox'] : [])],
    env: { ...process.env, KAIMARA_OPEN: folder, KAIMARA_USERDATA: profile, KAIMARA_TOOLCHAINS: toolchains, ...env },
  });
  page = await app.firstWindow();
  await page.waitForSelector('body[data-ready="1"]');
}

const shot = name => page.screenshot({ path: path.join(SHOTS, `${process.platform}${process.env.KAIMARA_APP ? '-packaged' : ''}-${name}.png`) });
const row = name => page.locator('#tree .row', { hasText: name }).first();
const editorText = () => page.evaluate(() => document.querySelector('.cm-content').innerText);
/** Waits for a trace to finish; a failed trace fails the test with what the app said. */
async function traced(timeout = 100000) {
  const outcome = await page.waitForFunction(() => {
    const msg = document.getElementById('trace-message'), count = document.getElementById('t-count').textContent;
    if (!msg.hidden) return msg.textContent.startsWith('Recording') ? null : { error: msg.textContent };
    return /^Step 1 of \d+$/.test(count) ? { count } : null;
  }, null, { timeout });
  const value = await outcome.jsonValue();
  expect(value.error, value.error).toBeUndefined();
  return +value.count.match(/of (\d+)/)[1];
}

test.beforeAll(async () => {
  fs.mkdirSync(SHOTS, { recursive: true });
  folder = fs.mkdtempSync(path.join(os.tmpdir(), 'kaimara-demo-'));
  profile = fs.mkdtempSync(path.join(os.tmpdir(), 'kaimara-profile-'));
  toolchains = fs.mkdtempSync(path.join(os.tmpdir(), 'kaimara-toolchains-'));
  fs.cpSync(path.join(ROOT, 'tests', 'fixtures', 'demo'), folder, { recursive: true });
  await launch();
});
test.afterAll(async () => { if (app) await app.close().catch(() => {}); });

test('the folder opens with folders first and nothing selected', async () => {
  await expect(page.locator('#folder-name')).toHaveText(path.basename(folder));
  await expect(page.locator('#tree .row .name')).toHaveText(['art', 'src', 'ask.py', 'guide.md', 'hello.py', 'README.md']);
  await expect(page.locator('#welcome')).toBeVisible();
  await shot('01-welcome');
});

test('a file opens in a tab, coloured, with its position and language in the status bar', async () => {
  await row('hello.py').click();
  await expect(page.locator('.tab.active .label')).toHaveText('hello.py');
  expect(await editorText()).toContain('def greet(name):');
  await expect(page.locator('#s-lang')).toHaveText('Python');
  await expect(page.locator('#s-pos')).toHaveText('Ln 1, Col 1');
  // "def" is a keyword and is painted in the theme's keyword colour.
  const colours = await page.evaluate(() => {
    const span = [...document.querySelectorAll('.cm-line span')].find(s => s.textContent === 'def');
    const probe = document.createElement('i'); probe.style.color = 'var(--syn-keyword)'; document.body.append(probe);
    const want = getComputedStyle(probe).color; probe.remove();
    return { got: span && getComputedStyle(span).color, want };
  });
  expect(colours.got).toBe(colours.want);
  await shot('02-editor');
});

test('typing marks the tab unsaved and Ctrl+S writes the file', async () => {
  await page.locator('.cm-content').click();
  await page.keyboard.press('Control+End');
  await page.keyboard.type('print("edited")');
  await expect(page.locator('.tab.active')).toHaveClass(/dirty/);
  await page.keyboard.press('Control+s');
  await expect(page.locator('.tab.active')).not.toHaveClass(/dirty/);
  expect(fs.readFileSync(path.join(folder, 'hello.py'), 'utf8')).toMatch(/print\("edited"\)$/);
});

test('Run shows the command, the output and how it ended', async () => {
  test.skip(!PYTHON, 'needs Python');
  await page.locator('#run').click();
  await expect(page.locator('#output')).toContainText('Hello, Kaimara!');
  await expect(page.locator('#output')).toContainText('total 6');
  await expect(page.locator('#output')).toContainText('naïve café ✓');
  await expect(page.locator('#output')).toContainText('edited');
  await expect(page.locator('#output .end')).toHaveText(/Finished\./);
  await expect(page.locator('#panel-title')).toHaveText(/^py(thon3?)? (-3 )?-u hello\.py$/);
  await expect(page.locator('#run-label')).toHaveText('Run');
  await shot('03-run');
});

test('a program that asks a question gets the answer typed in the Input box', async () => {
  test.skip(!PYTHON, 'needs Python');
  await row('ask.py').click();
  await page.locator('#run').click();
  await expect(page.locator('#run-label')).toHaveText('Stop');
  await page.locator('#stdin').fill('Vamsi');
  await page.locator('#stdin').press('Enter');
  await expect(page.locator('#output')).toContainText('Hi Vamsi');
  await expect(page.locator('#output .end').last()).toHaveText(/Finished\./);
});

test('Stop ends a program that never finishes', async () => {
  test.skip(!PYTHON, 'needs Python');
  fs.writeFileSync(path.join(folder, 'forever.py'), 'import time\nprint("started", flush=True)\nwhile True:\n    time.sleep(0.1)\n');
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await row('forever.py').click();
  await page.locator('#run').click();
  await expect(page.locator('#output')).toContainText('started');
  await page.locator('#run').click();
  await expect(page.locator('#output .end').last()).toHaveText(/Stopped\./);
  await expect(page.locator('#run-label')).toHaveText('Run');
});

test('a program that prints without end keeps the window responsive and only its latest output', async () => {
  test.skip(!PYTHON, 'needs Python');
  fs.writeFileSync(path.join(folder, 'flood.py'), 'i = 0\nwhile True:\n    print("line", i, "x" * 200)\n    i += 1\n');
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await row('flood.py').click();
  await page.locator('#run').click();
  await expect(page.locator('#output .cut')).toBeVisible({ timeout: 60000 });
  // Still answering while the flood goes on, and holding a bounded amount of text.
  await page.locator('#run').click();
  await expect(page.locator('#output .end').last()).toHaveText(/Stopped\./, { timeout: 30000 });
  const size = await page.evaluate(() => document.getElementById('output').textContent.length);
  expect(size).toBeLessThan(1500000);
  const tail = await page.evaluate(() => document.getElementById('output').textContent.slice(-400));
  // (The program is ended mid-line, so the last line may be cut short.)
  expect(tail).toMatch(/x{50}\n[^\n]*\nStopped\.\n$/);
  fs.rmSync(path.join(folder, 'flood.py'));
  await page.keyboard.press('Control+w');
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
});

test('a language that is not installed is named, with the command that installs it', async () => {
  test.skip(have('nim'), 'nim is installed here');
  await row('src').click();
  await row('other.nim').click();
  await page.locator('#run').click();
  await expect(page.locator('#notice')).toContainText("Nim isn't installed");
  await expect(page.locator('#notice')).toContainText(process.platform === 'win32' ? 'winget search Nim' : 'Your package manager has it.');
  await shot('04-missing');
  await page.locator('#notice button.icon').click();
  await expect(page.locator('#notice')).toBeHidden();
});

test('a language Kaimara can install is offered, downloaded into its own folder, and the file then runs', async () => {
  test.skip(have('zig'), 'zig is installed here');
  if (!(await row('thing.zig').isVisible())) await row('src').click();
  await row('thing.zig').click();
  await page.locator('#run').click();
  await expect(page.locator('#notice')).toContainText('Kaimara can download it into its own folder');
  await expect(page.locator('#install')).toHaveText('Install Zig');
  await shot('04-install-offer');
  test.skip(!process.env.KAIMARA_NETWORK_TESTS, 'the download itself is only tried when KAIMARA_NETWORK_TESTS is set');
  test.setTimeout(600000);
  await page.locator('#install').click();
  await expect(page.locator('#run-label')).toHaveText('Stop');
  // Either the program's output arrives, or the install says why it could not finish.
  const result = await page.waitForFunction(() => {
    const o = document.getElementById('output'), bad = o.querySelector('.end.bad');
    return bad ? { error: o.textContent.slice(-1500) } : o.textContent.includes('zig ok') ? { ok: true } : null;
  }, null, { timeout: 540000 });
  const outcome = await result.jsonValue();
  expect(outcome.error, outcome.error).toBeUndefined();
  await expect(page.locator('#output .end').last()).toHaveText(/Finished\./);
  await shot('04-installed-and-ran');
  expect(fs.existsSync(path.join(toolchains, 'data', 'installs', 'zig'))).toBe(true);
  // Next time there is nothing to ask: the file just runs.
  await page.locator('#run').click();
  await expect(page.locator('#notice')).toBeHidden();
  await expect(page.locator('#output .end').last()).toHaveText(/Finished\./, { timeout: 60000 });
});

test('a C++ file compiles into a temporary folder and runs', async () => {
  test.skip(!(have('c++') || have('g++') || have('clang++')), 'needs a C++ compiler');
  if (!(await row('sum.cpp').isVisible())) await row('src').click();
  await row('sum.cpp').click();
  await page.locator('#run').click();
  await expect(page.locator('#output')).toContainText('sum 6', { timeout: 60000 });
  await expect(page.locator('#output .end').last()).toHaveText(/Finished\./);
  expect(fs.readdirSync(path.join(folder, 'src')).sort()).toEqual(['Main.java', 'other.nim', 'sum.cpp', 'thing.zig']);
});

test('Trace records the run of a Python file and steps through it, the line marked in the editor', async () => {
  test.skip(!PYTHON, 'needs Python');
  await row('hello.py').click();
  await page.locator('#trace').click();
  const total = await traced();
  expect(total).toBeGreaterThan(8);
  const viewer = page.frameLocator('#viewer');
  await expect(viewer.locator('#stack')).toBeVisible();
  const marked = () => page.evaluate(() => { const l = document.querySelector('.cm-trace-line'); return l ? l.innerText : null; });
  const first = await marked();
  expect(first).not.toBeNull();
  for (let i = 0; i < 6; i++) await page.locator('#t-next').click();
  await expect(page.locator('#t-count')).toHaveText(`Step 7 of ${total}`);
  await page.locator('#t-last').click();
  await expect(page.locator('#t-count')).toHaveText(`Step ${total} of ${total}`);
  await expect(viewer.locator('#out')).toContainText('Hello, Kaimara!');
  await expect(viewer.locator('#out')).toContainText('naïve café ✓');
  await page.locator('#t-slider').fill('4');
  await expect(page.locator('#t-count')).toHaveText(`Step 5 of ${total}`);
  expect(await marked()).not.toBeNull();
  await shot('05-trace');
  await page.keyboard.press('Control+k'); await page.locator('#palette-input').fill('dusk'); await page.keyboard.press('Enter');
  await page.waitForTimeout(700);
  await shot('05-trace-dark');
  await page.keyboard.press('Control+k'); await page.locator('#palette-input').fill('follow'); await page.keyboard.press('Enter');
  await page.locator('#panel-close').click();
  expect(await marked()).toBeNull();
});

test('Trace records a Java program too', async () => {
  test.skip(!PYTHON || !have('javac'), 'needs a JDK and Python');
  if (!(await row('Main.java').isVisible())) await row('src').click();
  await row('Main.java').click();
  test.setTimeout(150000);
  await page.locator('#trace').click();
  expect(await traced(120000)).toBeGreaterThan(3);
  await page.locator('#t-last').click();
  await expect(page.frameLocator('#viewer').locator('#out')).toContainText('java 6');
  await expect(page.locator('#t-input-label')).toHaveText('Input (Scanner)');
  await shot('05-trace-java');
  await page.locator('#panel-close').click();
});

test('Go to File finds a file by a few letters', async () => {
  await page.keyboard.press('Control+p');
  await expect(page.locator('#palette')).toBeVisible();
  await page.locator('#palette-input').fill('mjava');
  await expect(page.locator('#palette-list .item.sel .main')).toHaveText('Main.java');
  await shot('06-go-to-file');
  await page.keyboard.press('Enter');
  await expect(page.locator('.tab.active .label')).toHaveText('Main.java');
  await expect(page.locator('#s-lang')).toHaveText('Java');
});

test('Find in Files lists matching lines across the folder and opens the one chosen, at the match', async () => {
  await page.keyboard.press('Control+Shift+F');
  await expect(page.locator('#palette-list .item.none')).toHaveText('Type at least two letters.');
  await page.locator('#palette-input').fill('total +=');
  await expect(page.locator('#palette-list .item .main')).toHaveText(['hello.py:8', 'Main.java:4', 'sum.cpp:7']);
  await shot('06-find-in-files');
  await page.keyboard.press('ArrowDown'); await page.keyboard.press('ArrowDown');
  await page.keyboard.press('Enter');
  await expect(page.locator('.tab.active .label')).toHaveText('sum.cpp');
  await expect(page.locator('#s-pos')).toHaveText('Ln 7, Col 29 (8 selected)');
});

test('a theme is previewed while choosing and kept once picked', async () => {
  const bg = () => page.evaluate(() => getComputedStyle(document.documentElement).getPropertyValue('--bg').trim());
  const before = await bg();
  await page.keyboard.press('Control+k');
  await page.locator('#palette-input').fill('paper');
  await page.keyboard.press('Enter');
  await expect(page.locator('#s-theme')).toHaveText('Paper');
  expect(await bg()).toBe('#FBF8F3');
  await shot('07-light');
  await page.keyboard.press('Control+k');
  await page.locator('#palette-input').fill('nord');
  await page.keyboard.press('ArrowDown');
  await page.keyboard.press('Escape');
  expect(await bg()).toBe('#FBF8F3');
  await page.keyboard.press('Control+k');
  await page.locator('#palette-input').fill('dusk');
  await page.keyboard.press('Enter');
  expect(await bg()).toBe('#1B1F27');
  expect(JSON.parse(fs.readFileSync(path.join(profile, 'settings.json'), 'utf8')).theme).toBe('dusk');
  void before;
});

test('a new file is saved under a name and takes that name\'s language', async () => {
  await page.keyboard.press('Control+n');
  await expect(page.locator('.tab.active .label')).toHaveText('Untitled-1');
  await expect(page.locator('.cm-content')).toBeFocused();
  await page.keyboard.type('console.log(1)');
  const target = path.join(folder, 'fresh.js');
  await app.evaluate(({ dialog }, t) => { dialog.showSaveDialog = async () => ({ canceled: false, filePath: t }); }, target);
  await page.keyboard.press('Control+s');
  await expect(page.locator('.tab.active .label')).toHaveText('fresh.js');
  await expect(page.locator('#s-lang')).toHaveText('JavaScript');
  expect(fs.readFileSync(target, 'utf8')).toBe('console.log(1)');
  await expect(row('fresh.js')).toBeVisible();
});

test('the sidebar menu makes, renames and deletes files, and open tabs follow', async () => {
  await row('README.md').click({ button: 'right' });
  await expect(page.locator('.popup')).toBeVisible();
  await shot('08-sidebar-menu');
  await page.locator('.popup-item', { hasText: 'New File' }).click();
  await page.locator('.name-input').fill('notes.py');
  await page.locator('.name-input').press('Enter');
  await expect(page.locator('.tab.active .label')).toHaveText('notes.py');
  expect(fs.existsSync(path.join(folder, 'notes.py'))).toBe(true);
  // The new file has the keyboard: what is typed next goes into it.
  await expect(page.locator('.cm-content')).toBeFocused();
  await page.keyboard.type('x = 1');
  await page.keyboard.press('Control+s');

  await row('notes.py').click({ button: 'right' });
  await page.locator('.popup-item', { hasText: 'Rename' }).click();
  await page.locator('.name-input').fill('notes.md');
  await page.locator('.name-input').press('Enter');
  await expect(page.locator('.tab.active .label')).toHaveText('notes.md');
  await expect(page.locator('#s-lang')).toHaveText('Markdown');
  expect(fs.readFileSync(path.join(folder, 'notes.md'), 'utf8')).toBe('x = 1');
  expect(fs.existsSync(path.join(folder, 'notes.py'))).toBe(false);

  // A name that is taken is refused and nothing is overwritten.
  await row('notes.md').click({ button: 'right' });
  await page.locator('.popup-item', { hasText: 'Rename' }).click();
  await page.locator('.name-input').fill('ask.py');
  await page.locator('.name-input').press('Enter');
  await expect(page.locator('#notice')).toContainText('already exists');
  expect(fs.readFileSync(path.join(folder, 'ask.py'), 'utf8')).toContain('input()');
  await page.locator('#notice button.icon').click();

  await app.evaluate(({ dialog, shell }) => {
    dialog.showMessageBox = async () => ({ response: 0 });
    // Machines without a desktop session have no trash; the check is that the app asks for the right file.
    shell.trashItem = async p => { process.getBuiltinModule('node:fs').rmSync(p, { recursive: true }); };
  });
  await row('notes.md').click({ button: 'right' });
  await page.locator('.popup-item', { hasText: 'Delete' }).click();
  await expect(row('notes.md')).toHaveCount(0);
  await expect(page.locator('.tab .label', { hasText: 'notes.md' })).toHaveCount(0);
  expect(fs.existsSync(path.join(folder, 'notes.md'))).toBe(false);
});

test('a file changed by another program is reloaded, unless there is unsaved work here', async () => {
  await row('ask.py').click();
  const file = path.join(folder, 'ask.py');
  const later = () => { const t = new Date(Date.now() + 5000); fs.utimesSync(file, t, t); };
  fs.writeFileSync(file, 'print("from outside")\n'); later();
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await expect(page.locator('.cm-content')).toContainText('from outside');
  await expect(page.locator('.tab.active')).not.toHaveClass(/dirty/);

  await page.locator('.cm-content').click();
  await page.keyboard.type('# mine ');
  fs.writeFileSync(file, 'print("second")\n'); const t = new Date(Date.now() + 10000); fs.utimesSync(file, t, t);
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await expect(page.locator('#notice')).toContainText('changed by another program');
  expect(await editorText()).toContain('# mine');
  await page.locator('#notice button', { hasText: 'Load the version on disk' }).click();
  await expect(page.locator('.cm-content')).toContainText('second');
  await expect(page.locator('#notice')).toBeHidden();
});

test('a Markdown file can be read beside its text: links, tables, pictures from the folder, and nothing that runs', async () => {
  await row('guide.md').click();
  await expect(page.locator('#preview-toggle')).toBeVisible();
  await page.locator('#preview-toggle').click();
  const preview = page.locator('#preview');
  await expect(preview.locator('h1')).toHaveText('Guide');
  await expect(preview.locator('table td')).toHaveText(['1', '2']);
  await expect(preview.locator('input[type=checkbox]')).toHaveCount(2);
  await expect(preview.locator('pre code')).toHaveText(/print\("code"\)/);
  // The picture beside the file loads; the one on the web is not fetched and shows its description.
  await expect(preview.locator('img')).toHaveCount(1);
  await expect.poll(() => preview.locator('img').evaluate(i => i.complete && i.naturalWidth)).toBe(2);
  await expect(preview.locator('.img-missing')).toHaveText('far away');
  // HTML inside the document is shown as text, not run.
  await expect(preview.locator('.raw').first()).toContainText('<script>');
  expect(await page.evaluate(() => window.hacked)).toBeUndefined();
  // A link opens in the browser, not in the app.
  await app.evaluate(({ shell }) => { globalThis.opened = []; shell.openExternal = async u => { globalThis.opened.push(u); }; });
  await preview.locator('a', { hasText: 'link' }).click();
  await expect.poll(() => app.evaluate(() => globalThis.opened)).toEqual(['https://example.com/docs']);
  // The page follows the text as it is typed.
  await page.locator('.cm-content').click();
  await page.keyboard.press('Control+Home');
  await page.keyboard.type('## Typed just now\n\n');
  await expect(preview.locator('h2')).toHaveText('Typed just now');
  await shot('11-markdown');
  await page.keyboard.press('Control+z'); await page.keyboard.press('Control+z'); await page.keyboard.press('Control+z');
  await page.locator('#preview-toggle').click();
  await expect(preview).toBeHidden();
  // Another kind of file has no Preview button.
  await row('hello.py').click();
  await expect(page.locator('#preview-toggle')).toBeHidden();
});

test('the Terminal is a real shell in the open folder, and keeps its own keys', async () => {
  await page.keyboard.press('Control+`');
  await expect(page.locator('#term .xterm')).toBeVisible();
  const screen = page.locator('#term .xterm-rows');
  const win = process.platform === 'win32';
  // The shell answers, from the folder that is open.
  await page.waitForTimeout(win ? 4000 : 1200);
  await page.keyboard.type(win ? 'echo (6*7)' : 'echo $((6*7))');
  await page.keyboard.press('Enter');
  await expect(screen.locator('div', { hasText: /^42\s*$/ })).toHaveCount(1, { timeout: 30000 });
  await page.keyboard.type(win ? '(Get-Item .).Name' : 'basename "$PWD"');
  await page.keyboard.press('Enter');
  await expect(screen).toContainText(path.basename(folder), { timeout: 30000 });
  // Ctrl+W belongs to the shell here: no tab is closed.
  const tabs = await page.locator('.tab').count();
  await page.keyboard.type('zzz');
  await page.keyboard.press('Control+w');
  expect(await page.locator('.tab').count()).toBe(tabs);
  await page.keyboard.press('Control+c');
  await shot('12-terminal');
  await page.keyboard.press('Control+`');
  await expect(page.locator('#panel')).toBeHidden();
});

test('Source Control lists what changed, stages a file and commits', async () => {
  test.skip(!have('git'), 'needs git');
  const { execFileSync } = require('node:child_process');
  const git = (...args) => execFileSync('git', ['-C', folder, ...args], { encoding: 'utf8' });
  git('init', '-q'); git('config', 'user.name', 'Test'); git('config', 'user.email', 'test@example.com'); git('config', 'commit.gpgsign', 'false');
  git('add', '-A'); git('commit', '-q', '-m', 'start');
  fs.appendFileSync(path.join(folder, 'README.md'), '\nMore.\n');
  fs.writeFileSync(path.join(folder, 'brand-new.txt'), 'new\n');
  await page.evaluate(() => window.dispatchEvent(new Event('focus')));
  await expect(page.locator('#s-changed')).toHaveText('2 changed');
  await page.locator('#git-toggle').click();
  await expect(page.locator('#git .git-row .gname')).toHaveText(['README.md', 'brand-new.txt']);
  await expect(page.locator('#git-commit')).toBeDisabled();
  await page.locator('#git .git-row', { hasText: 'README.md' }).hover();
  await page.locator('#git .git-row', { hasText: 'README.md' }).locator('button.icon').click();
  await expect(page.locator('#git .git-group').first()).toContainText('Staged');
  await page.locator('#git-message').fill('Say more in the README');
  await expect(page.locator('#git-commit')).toHaveText('Commit');
  await shot('10-source-control');
  await page.locator('#git-commit').click();
  await expect(page.locator('#s-changed')).toHaveText('1 changed');
  await expect(page.locator('#git-message')).toHaveValue('');
  expect(git('log', '-1', '--format=%s').trim()).toBe('Say more in the README');
  expect(git('show', '--stat', '--format=', 'HEAD').trim()).toMatch(/^README\.md/);
  // With nothing staged, the button commits everything.
  await page.locator('#git-message').fill('Add the new file');
  await expect(page.locator('#git-commit')).toHaveText('Commit All');
  await page.locator('#git-commit').click();
  await expect(page.locator('#git-empty')).toBeVisible();
  await expect(page.locator('#s-changed')).toHaveText('');
  await page.locator('#git-close').click();
  await expect(page.locator('#git')).toBeHidden();
});

test('closing a tab with unsaved changes asks first, and the folder and theme come back next time', async () => {
  await page.locator('.tab', { hasText: 'fresh.js' }).click();
  await page.locator('.cm-content').click();
  await page.keyboard.type('// more');
  await app.evaluate(({ dialog }) => { dialog.showMessageBox = async () => ({ response: 2 }); });
  await page.keyboard.press('Control+w');
  await expect(page.locator('.tab.active .label')).toHaveText('fresh.js');
  await app.evaluate(({ dialog }) => { dialog.showMessageBox = async () => ({ response: 1 }); });
  await page.keyboard.press('Control+w');
  await expect(page.locator('.tab .label', { hasText: 'fresh.js' })).toHaveCount(0);
  expect(fs.readFileSync(path.join(folder, 'fresh.js'), 'utf8')).toBe('console.log(1)');
  await page.locator('.tab', { hasText: 'ask.py' }).click();
  await app.close();
  await launch({ KAIMARA_OPEN: '' });
  await expect(page.locator('#folder-name')).toHaveText(path.basename(folder));
  await expect(page.locator('#s-theme')).toHaveText('Dusk');
  // The tabs that were open are open again, the same one in front.
  await expect(page.locator('.tab .label', { hasText: 'hello.py' })).toHaveCount(1);
  await expect(page.locator('.tab.active .label')).toHaveText('ask.py');
  await shot('09-restored');
});
