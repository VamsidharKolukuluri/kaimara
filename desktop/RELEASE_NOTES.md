A preview of Kaimara for Windows and Linux. It does less than the Mac app; what it does is
tested on both systems on every build, against the packaged programs you download here.

**Which file**

| You have | Download |
|---|---|
| Windows (most PCs) | `Kaimara-…-win-x64.exe` (installer) or `…-win-x64.zip` (no install) |
| Windows on Arm | `Kaimara-…-win-arm64.exe` |
| Ubuntu or Debian | `Kaimara-…-linux-amd64.deb`, then `sudo apt install ./Kaimara-…-linux-amd64.deb` |
| Other Linux | `Kaimara-…-linux-x86_64.AppImage` (`chmod +x`, then run; needs FUSE 2: `libfuse2`) |
| Linux on Arm | the `arm64` `.deb` or `.AppImage` |
| Mac (Apple silicon, macOS 14 or later) | `Kaimara-…-mac-arm64.zip`: the full Mac app |

**What it does**

- Edit: folder sidebar (right-click to make, rename, delete), tabs that reopen, colouring for
  about 40 languages, find and replace, Find in Files, Go to File, 11 themes.
- Run (`Ctrl+R`): one button for the same languages as the Mac app, output in a panel, an Input
  box as the program's keyboard.
- Languages install themselves: Python, Node.js, Java, Go and Zig, into Kaimara's own folder.
- Trace (`Ctrl+Shift+R`): step forwards and backwards through a whole run of a Python or Java
  file, with the stack and heap drawn.
- Source Control (`Ctrl+Shift+G`): what changed, stage, commit.
- Markdown preview (`Ctrl+Shift+V`) beside the text.
- Terminal (`` Ctrl+` ``): a real shell in the open folder.

**Know before you install**

- The Mac app is not notarised by Apple. The first time, macOS refuses to open it: go to
  System Settings › Privacy & Security and choose "Open Anyway".
- The programs are not signed. Windows shows a SmartScreen warning: choose "More info", then
  "Run anyway".
- Not here yet: the AI agent, the live debugger, the LaTeX and PDF views.
- C and C++ traces are not available on Windows, and on Linux only where LLDB's Python module
  loads (it does not on Ubuntu 24.04).

`SHA256SUMS.txt` lists the checksum of every file.
