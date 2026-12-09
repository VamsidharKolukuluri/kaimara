# Third-party software in Kaimara for Windows and Linux

Shipped inside the app:

| Component | Licence | Source |
|---|---|---|
| Electron (with Chromium and Node.js) | MIT (Chromium: BSD-3-Clause and others; Node.js: MIT) | https://github.com/electron/electron |
| CodeMirror 6 (`@codemirror/*`, `@lezer/*`) | MIT | https://codemirror.net |
| marked (Markdown to HTML) | MIT | https://github.com/markedjs/marked |
| xterm.js (`@xterm/*`, the terminal's screen) | MIT | https://github.com/xtermjs/xterm.js |
| node-pty, as prebuilt by `@lydell/node-pty` (the terminal's shell connection) | MIT | https://github.com/microsoft/node-pty |
| JetBrains Mono (the editor's font) | SIL Open Font License 1.1 | https://github.com/JetBrains/JetBrainsMono |

The full licence texts of Electron and Chromium are in the files `LICENSE.electron.txt` and
`LICENSES.chromium.html` beside the program.

Downloaded only when you ask Kaimara to install a language, and kept in Kaimara's own folder:

| Component | Licence | Source |
|---|---|---|
| mise (fetches language releases) | MIT | https://github.com/jdx/mise |
| The languages themselves (Python, Node.js, Java, Go, Zig) | each under its own licence | their official release sites, through mise |

The tracers and the trace diagram are Kaimara's own (see the repository's top-level notices for
what the Mac app shares).
