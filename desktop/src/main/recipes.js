'use strict';
// How to run a source file on Windows and Linux.
//
// The Mac app builds one shell line per language (Sources/EditorCore/RunRecipe.swift). Here a
// recipe is a list of steps, each a program and its arguments, started without a shell: quoting
// rules differ between sh and cmd.exe, and a file called `my file (1).py` must run on both.
// The languages and their order are the Mac app's.

const path = require('node:path');
const fs = require('node:fs');
const os = require('node:os');

/** Programs that can stand in for a tool, in the order tried. */
function candidates(tool, platform) {
  const win = platform === 'win32';
  switch (tool) {
    case 'python': return win ? ['python', 'py', 'python3'] : ['python3', 'python'];
    case 'cc': return win ? ['gcc', 'clang', 'cc'] : ['cc', 'gcc', 'clang'];
    case 'c++': return win ? ['g++', 'clang++', 'c++'] : ['c++', 'g++', 'clang++'];
    case 'pwsh': return win ? ['pwsh', 'powershell'] : ['pwsh'];
    default: return [tool];
  }
}

/** Everyday name and how to get it, per platform. */
const TOOLS = {
  python: ['Python', 'winget install Python.Python.3.13', 'sudo apt install python3   (Fedora: sudo dnf install python3)'],
  node: ['Node.js', 'winget install OpenJS.NodeJS.LTS', 'sudo apt install nodejs npm   (Fedora: sudo dnf install nodejs)'],
  npx: ['Node.js', 'winget install OpenJS.NodeJS.LTS', 'sudo apt install nodejs npm   (Fedora: sudo dnf install nodejs)'],
  cc: ['A C compiler', 'winget install BrechtSanders.WinLibs.POSIX.UCRT', 'sudo apt install build-essential   (Fedora: sudo dnf install gcc)'],
  'c++': ['A C++ compiler', 'winget install BrechtSanders.WinLibs.POSIX.UCRT', 'sudo apt install build-essential   (Fedora: sudo dnf install gcc-c++)'],
  javac: ['The Java compiler (a JDK)', 'winget install EclipseAdoptium.Temurin.21.JDK', 'sudo apt install default-jdk   (Fedora: sudo dnf install java-latest-openjdk-devel)'],
  kotlinc: ['Kotlin', 'winget install JetBrains.Kotlin.Compiler', 'sudo snap install kotlin --classic'],
  go: ['Go', 'winget install GoLang.Go', 'sudo apt install golang   (Fedora: sudo dnf install golang)'],
  rustc: ['Rust', 'winget install Rustlang.Rustup', "curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh"],
  zig: ['Zig', 'winget install zig.zig', 'sudo snap install zig --classic --beta'],
  ruby: ['Ruby', 'winget install RubyInstallerTeam.Ruby.3.3', 'sudo apt install ruby   (Fedora: sudo dnf install ruby)'],
  php: ['PHP', 'winget install PHP.PHP.8.4', 'sudo apt install php-cli   (Fedora: sudo dnf install php-cli)'],
  perl: ['Perl', 'winget install StrawberryPerl.StrawberryPerl', 'sudo apt install perl'],
  lua: ['Lua', 'winget install DEVCOM.Lua', 'sudo apt install lua5.4   (Fedora: sudo dnf install lua)'],
  Rscript: ['R', 'winget install RProject.R', 'sudo apt install r-base   (Fedora: sudo dnf install R)'],
  julia: ['Julia', 'winget install Julialang.Julia', 'curl -fsSL https://install.julialang.org | sh'],
  dart: ['Dart', 'winget install Google.DartSDK', 'see https://dart.dev/get-dart'],
  dotnet: ['C# scripting (.NET)', 'winget install Microsoft.DotNet.SDK.9', 'sudo apt install dotnet-sdk-9.0'],
  swift: ['Swift', 'winget install Swift.Toolchain', 'see https://www.swift.org/install/linux'],
  pwsh: ['PowerShell', 'winget install Microsoft.PowerShell', 'sudo snap install powershell --classic'],
  bash: ['Bash', 'winget install Git.Git   (Git for Windows brings bash)', 'sudo apt install bash'],
};

/** Everyday names of tools with no install line of their own. */
const OTHER = { nim: 'Nim', crystal: 'Crystal', scala: 'Scala', groovy: 'Groovy', runghc: 'Haskell', ocaml: 'OCaml', elixir: 'Elixir',
  escript: 'Erlang', clojure: 'Clojure', fish: 'fish', tclsh: 'Tcl', zsh: 'zsh', awk: 'awk', sh: 'A shell', cmd: 'cmd' };

/** `install` is a command to copy when `command` is true, and a plain sentence otherwise. */
function toolInfo(tool, platform) {
  const t = TOOLS[tool];
  const win = platform === 'win32';
  if (!t) {
    const name = OTHER[tool] || tool;
    return win ? { name, install: `winget search ${name}`, command: true } : { name, install: 'Your package manager has it.', command: false };
  }
  const install = win ? t[1] : t[2];
  return { name: t[0], install, command: !install.startsWith('see ') };
}

/** The last part of a path, whichever way its slashes lean. */
function leaf(p) { return p.split(/[\\/]/).pop(); }

/** Where compiled programs are built, so nothing is left beside the source. */
function outDir(tmp = os.tmpdir()) { return path.join(tmp, 'kaimara-run'); }

/**
 * The recipe for `fileName` (a name in the working directory), or null when the kind of file
 * is not known. A `#!` first line decides for files without a known extension (not on Windows).
 * Returns { tool, steps: [{ tool, args }], mkdir?, open? }, with tools still unresolved.
 */
function recipe(fileName, firstLine, platform = process.platform, tmp = os.tmpdir()) {
  const ext = path.extname(fileName).slice(1).toLowerCase();
  const stem = path.basename(fileName, path.extname(fileName));
  const out = outDir(tmp);
  const exe = path.join(out, stem + (platform === 'win32' ? '.exe' : ''));
  const run = (tool, ...args) => ({ tool, steps: [{ tool, args }] });
  const build = (tool, args, then) => ({ tool, mkdir: out, steps: [{ tool, args }, then || { program: exe, args: [] }] });
  const f = fileName;
  switch (ext) {
    case 'py': case 'pyw': return run('python', '-u', f);
    case 'js': case 'mjs': case 'cjs': return run('node', f);
    case 'ts': case 'mts': case 'cts': case 'tsx': return run('npx', '--yes', 'tsx', f);
    case 'c': return build('cc', ['-Wall', '-g', f, '-o', exe]);
    case 'cpp': case 'cc': case 'cxx': case 'c++': case 'cp': return build('c++', ['-std=c++20', '-Wall', '-g', f, '-o', exe]);
    // Compiled, not `java File.java`: that needs Java 11, and this works on any.
    case 'java': {
      const classes = path.join(out, stem + '.classes');
      return build('javac', ['-d', classes, f], { tool: 'java', args: ['-cp', classes, stem] });
    }
    case 'kt': {
      const jar = path.join(out, stem + '.jar');
      return build('kotlinc', [f, '-include-runtime', '-d', jar], { tool: 'java', args: ['-jar', jar] });
    }
    case 'kts': return run('kotlinc', '-script', f);
    case 'scala': case 'sc': return run('scala', f);
    case 'groovy': return run('groovy', f);
    case 'swift': return run('swift', f);
    case 'go': return run('go', 'run', f);
    case 'rs': return build('rustc', ['-g', f, '-o', exe]);
    case 'zig': return run('zig', 'run', f);
    case 'nim': return run('nim', 'r', '--hints:off', f);
    case 'cr': return run('crystal', 'run', f);
    case 'hs': return run('runghc', f);
    case 'ml': return run('ocaml', f);
    case 'ex': case 'exs': return run('elixir', f);
    case 'erl': return run('escript', f);
    case 'clj': return run('clojure', '-M', f);
    case 'rb': return run('ruby', f);
    case 'php': return run('php', f);
    case 'pl': case 'pm': return run('perl', f);
    case 'lua': return run('lua', f);
    case 'r': return run('Rscript', f);
    case 'jl': return run('julia', f);
    case 'dart': return run('dart', 'run', f);
    case 'cs': return run('dotnet', 'script', f);
    case 'ps1': return run('pwsh', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', f);
    case 'sh': return run(platform === 'win32' ? 'bash' : 'sh', f);
    case 'bash': return run('bash', f);
    case 'zsh': return run('zsh', f);
    case 'fish': return run('fish', f);
    case 'awk': return run('awk', '-f', f);
    case 'tcl': return run('tclsh', f);
    case 'bat': case 'cmd': return platform === 'win32' ? run('cmd', '/d', '/c', f) : null;
    case 'html': case 'htm': return { tool: null, open: f, steps: [] };
  }
  if (platform !== 'win32' && firstLine && firstLine.startsWith('#!')) {
    const parts = firstLine.slice(2).trim().split(/\s+/).filter(Boolean);
    if (parts.length) return { tool: null, steps: [{ program: parts[0], args: [...parts.slice(1), f] }] };
  }
  return null;
}

/** The first of `names` on the PATH, as a full path, or null. */
function which(names, env = process.env, platform = process.platform) {
  const sep = platform === 'win32' ? ';' : ':';
  const dirs = (env.PATH || env.Path || '').split(sep).filter(Boolean);
  const exts = platform === 'win32' ? (env.PATHEXT || '.COM;.EXE;.BAT;.CMD').split(';').filter(Boolean) : [''];
  for (const name of names) {
    for (const dir of dirs) {
      for (const ext of exts) {
        const full = path.join(dir, name + ext);
        try {
          const st = fs.statSync(full);
          // Windows keeps zero-length "app execution aliases" for python that only open the Store.
          if (st.isFile() && !(platform === 'win32' && st.size === 0 && /WindowsApps/i.test(dir))) return full;
        } catch { /* not here */ }
      }
    }
  }
  return null;
}

/**
 * Fills in the programs of a recipe. Returns { steps: [{ program, args }], shown, mkdir, open }
 * or { missing: { tool, name, install } } when a tool is not installed.
 */
function resolve(r, { env = process.env, platform = process.platform, find = which } = {}) {
  const steps = [];
  for (const s of r.steps) {
    if (s.program) { steps.push({ program: s.program, args: s.args }); continue; }
    const found = find(candidates(s.tool, platform), env, platform);
    if (!found) return { missing: { tool: s.tool, ...toolInfo(s.tool, platform) } };
    // `py` is the Windows launcher: it takes the same arguments once told which Python.
    const args = /^py(\.exe)?$/i.test(leaf(found)) ? ['-3', ...s.args] : s.args;
    steps.push({ program: found, args, tool: s.tool });
  }
  return { steps, mkdir: r.mkdir, open: r.open, shown: shown(steps, r.mkdir) };
}

/** The steps as one readable line: plain program names, the build folder written $TMP. */
function shown(steps, mkdir) {
  const word = w => (/^[A-Za-z0-9_.+:\\/=@%$-]+$/.test(w) ? w : `"${w}"`);
  return steps.map(s => {
    const prog = s.tool ? leaf(s.program).replace(/\.(exe|cmd|bat)$/i, '') : s.program;
    const tidy = w => (mkdir && w.startsWith(mkdir) ? '$TMP' + w.slice(mkdir.length).replace(/\\/g, '/') : w);
    return [tidy(prog), ...s.args.map(tidy)].map(word).join(' ');
  }).join(' && ');
}

module.exports = { recipe, resolve, which, candidates, toolInfo, outDir, shown, leaf };
