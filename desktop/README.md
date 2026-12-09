# Kaimara for Windows and Linux (preview)

The same idea as the Mac app, a quiet editor where you can run a file and watch it work, built
for Windows and Linux. This is a first preview: it does less than the Mac app, and what it does
is tested on both systems.

## What it does today

- **Edit.** A folder in the sidebar (right-click to make, rename or delete), files in tabs that
  reopen next time, syntax colouring for about 40 languages,
  find and replace, Find in Files (`Ctrl+Shift+F`), Go to File (`Ctrl+P`), multiple cursors, comment toggling, auto-closing
  brackets. Files keep their own line endings, and a file changed by another program is
  reloaded.
- **Run** (`Ctrl+R` or `F5`). One button runs the current file, for the same languages
  as the Mac app. Compiled languages build into a temporary folder, so nothing is left beside
  your source. The program's output streams into a panel, and an Input box is its keyboard.
  A program that prints without end stays stoppable: the panel keeps its latest output.
- **Languages install themselves.** If Run finds Python, Node.js, Java, Go or Zig missing, one
  click downloads it into Kaimara's own folder and runs the file; nothing else on the computer
  is changed, and a copy you installed yourself always wins. For other languages Kaimara says
  which one is missing and gives the command that installs it.
- **Trace** (`Ctrl+Shift+R`). Records the whole run of a Python or Java file and lets you step
  through it forwards and backwards, with the stack and heap drawn and each step explained.
  These are the Mac app's tracers and diagram, unchanged. C and C++ traces work on Linux where
  LLDB's Python module loads (see Known limits).
- **Markdown preview** (`Ctrl+Shift+V`). The page beside its text, following as you type, with
  pictures from the folder. HTML inside a document is shown as text and never run.
- **Terminal** (`` Ctrl+` ``). A real shell in the open folder, with the languages Kaimara
  installed on its PATH. The shell keeps its own keys there (`Ctrl+R`, `Ctrl+W`); copy and paste
  are `Ctrl+Shift+C` and `Ctrl+Shift+V`.
- **Themes.** The Mac app's 11 themes, previewed as you move through the list (`Ctrl+K`), or
  following the system's light and dark setting.
- **Source Control** (`Ctrl+Shift+G`). What changed, stage and unstage, write a message, commit.
  The branch and the number of changed files are in the status bar, and changed files carry a
  dot in the sidebar.

## Not here yet (the Mac app has these)

The AI agent, the live debugger with breakpoints, the Languages settings
(versions, updates, removal), git history, branches and diffs, the LaTeX preview and the PDF
viewer.

## Known limits

- **Unsigned.** Windows shows a SmartScreen warning the first time ("More info", then "Run
  anyway"). Signing needs a code-signing certificate.
- **C and C++ traces on Ubuntu 24.04.** The distribution's LLDB 18 does not load in its own
  Python 3.12, so Kaimara says so and leaves Run, and Python and Java traces, working.
- **C and C++ traces on Windows** are not available yet.
- **Java traces on Windows** now and then fail to start (the second JVM the debugger interface
  launches never answers). Kaimara tries a second time by itself; if both fail it says so.
- The install hints for Windows name `winget` packages; they were written from the package
  names and not each tried on a fresh PC.

## Install

Download from the repository's Releases page:

- **Windows:** `Kaimara-<version>-win-x64.exe` (installer; `-win-arm64.exe` for Arm PCs, and `-win.exe` works on both), or the `.zip` to run without installing.
- **Linux, Debian or Ubuntu:** the `.deb` is the better choice:
  `sudo apt install ./Kaimara-<version>-linux-amd64.deb`, then `kaimara` or the app menu.
- **Linux, anything else:** `Kaimara-<version>-linux-x86_64.AppImage` (`chmod +x`, then run it).
  AppImages need FUSE 2: on Ubuntu 22.04 and later, `sudo apt install libfuse2` (`libfuse2t64`
  on 24.04). Where the system does not let ordinary programs create user namespaces (Ubuntu
  23.10 and later), the AppImage runs without Chromium's sandbox; the `.deb` keeps it (from
  0.2.0 on; the 0.1.0 `.deb` did not on those systems).
- `arm64` builds of both are there too.

## Build it yourself

```bash
cd desktop
npm ci
npm test            # unit tests, no window
npm run e2e         # drives the real app (on Linux without a display: xvfb-run -a npm run e2e)
npm start           # build and open the app
npm run dist        # installers into desktop/release/
```

## How it is put together

```
src/main/      the system side (Node): recipes.js (how each kind of file runs), runner.js (processes),
               toolchains.js (languages Kaimara installs), trace.js (the tracers), terminal.js, files.js, git.js,
               settings.js, main.js (window, menu), preload.js
src/renderer/  the page: app.js (tree, tabs, Run, Trace, Source Control, palette), editor.js (CodeMirror 6),
               preview.js (Markdown), terminal.js (xterm.js), styles.css
tests/unit/    recipes, running and stopping programs, files, git status, tracer output, settings
tests/e2e/     the app driven as a person would: open, edit, save, run, type input, stop, trace, themes
```

Themes and tracers are not copied into this folder: the build reads them from the Mac app's
sources (`Sources/Themes`, `Sources/Tracing`), so both apps always ship the same ones.

It is an Electron app. That was chosen to have one tested build for two systems quickly; the page
is plain web code and could move to a lighter shell later without being rewritten.
