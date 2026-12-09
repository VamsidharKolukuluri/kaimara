'use strict';
// Whole-run traces: the Code Trace tracers that ship with the Mac app (Sources/Tracing),
// started the same way. Each records every line a program runs, with the stack and heap after it.

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { capture } = require('./runner');
const { which, candidates, leaf } = require('./recipes');

const LANGUAGES = { py: 'python', pyw: 'python', c: 'c', cpp: 'cpp', cc: 'cpp', cxx: 'cpp', 'c++': 'cpp', cp: 'cpp', java: 'java' };

/** The language a file is traced as, or null. */
function languageOf(fileName) { return LANGUAGES[path.extname(fileName).slice(1).toLowerCase()] || null; }

/** What the program reads its input with, for the input box's label. */
const INPUT_NAME = { python: 'input()', c: 'scanf', cpp: 'std::cin', java: 'Scanner' };

/** The programs a trace needs on this machine. */
async function findTools(env = process.env, platform = process.platform) {
  const python = which(candidates('python', platform), env, platform);
  const tools = { python, lldbPython: null, lldbModules: null, jdkBin: null, compiler: null };
  const javac = which(['javac'], env, platform);
  if (javac) tools.jdkBin = path.dirname(fs.realpathSync(javac));
  // C and C++ traces drive LLDB from Python, so they need LLDB's Python module and a clang.
  const lldb = which(['lldb', 'lldb-20', 'lldb-19', 'lldb-18', 'lldb-17', 'lldb-16', 'lldb-15', 'lldb-14'], env, platform);
  const clang = which(['clang++', 'clang++-20', 'clang++-19', 'clang++-18', 'clang++-17', 'clang++-16', 'clang++-15', 'clang++-14'], env, platform);
  if (lldb && clang && python && platform !== 'win32') {
    const r = await capture(lldb, ['-P'], { timeout: 10000 });
    const modules = r.out.trim();
    if (r.status === 0 && modules && fs.existsSync(modules)) {
      // Having the files is not enough: some distributions ship a module that fails to load
      // (Ubuntu 24.04's LLDB 18 with Python 3.12 is one), so it is tried before it is offered.
      if (await lldbImports(python, modules)) { tools.lldbPython = python; tools.lldbModules = modules; tools.compiler = clang; }
      else tools.lldbBroken = true;
    }
  }
  return tools;
}

/** Whether Python can really load LLDB from `modules`. */
async function lldbImports(python, modules) {
  const r = await capture(python, ['-c', 'import lldb; lldb.SBDebugger'], { env: { ...process.env, PYTHONPATH: modules }, timeout: 20000 });
  return r.status === 0;
}

function setupMessage(language, platform, tools = {}) {
  const linux = platform !== 'win32';
  if (language === 'python') return 'Python isn\'t installed. Run the file once and Kaimara says how to install it.';
  if (language === 'java') return 'Tracing Java needs a JDK (javac) and Python 3. ' + (linux ? 'On Debian or Ubuntu:  sudo apt install default-jdk python3' : 'Install one with:  winget install EclipseAdoptium.Temurin.21.JDK');
  if (linux && tools.lldbBroken) return "Tracing C and C++ drives LLDB from Python, and this system's LLDB does not load in its Python (a known fault in some distributions' packages, Ubuntu 24.04 among them). Run still works; Python and Java traces do too.";
  return linux
    ? 'Tracing C and C++ uses LLDB and clang. On Debian or Ubuntu:  sudo apt install lldb clang python3-lldb'
    : 'Tracing C and C++ is not available on Windows yet. Python and Java traces are.';
}

/**
 * Runs `code` to its end (or `maxSteps`) under the language's tracer.
 * Resolves to { ok: true, json, steps: [{ line, crash }], truncated } or { ok: false, stage, message }.
 */
async function trace({ code, fileName, stdin = '', directory, support, tracers, tools, maxSteps = 1000, timeout = 60000, platform = process.platform }) {
  const language = languageOf(fileName);
  if (!language) return { ok: false, stage: 'setup', message: 'Trace works for Python, C, C++ and Java files.' };
  const work = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'kaimara-trace-')));
  try {
    fs.mkdirSync(support, { recursive: true });
    const input = path.join(work, 'stdin.txt');
    fs.writeFileSync(input, stdin, 'utf8');
    const env = { ...process.env, PYTHONIOENCODING: 'utf-8', PYTHONUTF8: '1' };
    let internalName, executable, args, cwd = work;
    if (language === 'python') {
      if (!tools.python) return { ok: false, stage: 'setup', message: setupMessage(language, platform) };
      internalName = 'main.py'; executable = tools.python;
      // -I ignores PYTHON* variables, so UTF-8 is asked for on the command line.
      args = [...launcherArgs(tools.python), '-X', 'utf8', '-I', path.join(tracers, 'pytrace.py')]; cwd = directory;
    } else if (language === 'java') {
      const python = tools.lldbPython || tools.python;
      if (!tools.jdkBin || !python) return { ok: false, stage: 'setup', message: setupMessage(language, platform) };
      internalName = 'Main.java'; executable = python;
      args = [...launcherArgs(python), '-X', 'utf8', path.join(tracers, 'jtrace.py')];
      env.CODETRACE_JDK = tools.jdkBin; env.KAIMARA_TRACE_BUILD = path.join(support, 'java-tracer');
    } else {
      if (!tools.lldbPython || !tools.lldbModules) return { ok: false, stage: 'setup', message: setupMessage(language, platform, tools) };
      internalName = language === 'c' ? 'main.c' : 'main.cpp'; executable = tools.lldbPython;
      args = [path.join(tracers, 'trace.py')];
      env.PYTHONPATH = tools.lldbModules;
      const cxx = tools.compiler || 'clang++';
      env.KAIMARA_TRACE_CC = language === 'c' ? `${cxx.replace(/clang\+\+/, 'clang')} -std=c17` : `${cxx} -std=c++17`;
      env.KAIMARA_TRACE_CWD = directory;
    }
    const source = path.join(work, internalName);
    fs.writeFileSync(source, code, 'utf8');
    args.push(source, input, String(maxSteps));
    if (language === 'python') args.push(directory);
    // A Java trace starts a second JVM through the debugger interface, and on Windows that
    // start now and then never completes. It normally takes a few seconds, so half the time
    // limit is given to a first try and the rest to a second.
    const tries = language === 'java' ? 2 : 1;
    let run;
    for (let i = 0; i < tries; i++) {
      run = await capture(executable, args, { cwd, env, timeout: timeout / tries });
      if (!run.timedOut) break;
    }
    if (run.timedOut) {
      const said = run.err.trim().slice(-600);
      return { ok: false, stage: 'timeout', message: `Tracing took longer than ${Math.round(timeout / 1000)} seconds. Is the program waiting for input it wasn't given, or looping forever? Try a smaller input.${said ? `\n\nThe tracer's last words:\n${said}` : ''}` };
    }
    return parse(run.out, run.err, run.status, internalName, fileName, work);
  } catch (e) {
    return { ok: false, stage: 'tracer', message: e.message };
  } finally {
    // Windows keeps a folder busy for a moment after the programs in it end: clearing it up is
    // retried in the background and never decides whether the trace succeeded.
    fs.rm(work, { recursive: true, force: true, maxRetries: 10, retryDelay: 300 }, () => {});
  }
}

/** `py` is the Windows launcher; it needs to be told which Python. */
function launcherArgs(python) { return /^py(\.exe)?$/i.test(leaf(python)) ? ['-3'] : []; }

function parse(output, stderr, status, internalName, fileName, work) {
  const named = s => s.split(work + path.sep).join('').split(work + '/').join('').split(internalName).join(fileName);
  let object = null;
  try { object = output.trim() ? JSON.parse(output) : null; } catch { object = null; }
  if (!object || typeof object !== 'object') {
    const tail = stderr.slice(-3000).trim();
    return { ok: false, stage: 'tracer', message: tail ? named(tail) : `The tracer stopped without a result (exit ${status}).` };
  }
  if (object.ok !== true || !Array.isArray(object.steps) || !object.steps.length) {
    return { ok: false, stage: object.stage || 'tracer', message: named(object.error || 'The program produced no steps.') };
  }
  return { ok: true, json: output, truncated: !!object.truncated, steps: object.steps.map(s => ({ line: s.line || 0, crash: !!s.crash })) };
}

module.exports = { trace, parse, languageOf, findTools, INPUT_NAME, setupMessage };
