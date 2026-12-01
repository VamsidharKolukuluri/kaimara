# Kaimara

*Kaimara* (ಕೈಮರ) is the Kannada word for the signpost at a crossroads that
points the way; by extension, someone or something that guides. Until
December 2026 this project was called Cairn.

A small, quiet, native macOS code editor with Git built in and a
bring-your-own-provider AI agent whose every turn leaves a **git checkpoint**
you can rewind to.

<p align="center">
  <img src="docs/screenshots/editor-git-light.png" width="49%" alt="Editor with the Source Control panel, Paper theme">
  <img src="docs/screenshots/agent-dark.png" width="49%" alt="Agent panel with a review card, Dusk theme">
</p>

> Status: an early v0.1 built as a portfolio project. Everything listed under
> *Features* is implemented and covered by tests or was checked by hand as
> described; gaps are listed plainly under *Known limitations* and *Next*.

## Why

Most AI editors let an agent rewrite your files and leave you to sort out the
result. Kaimara treats the working tree as something to protect:

- **Every agent turn starts with a checkpoint.** Before a turn runs, Kaimara
  snapshots the whole working tree (tracked, modified and untracked files) as a
  commit on a hidden ref, `refs/kaimara/checkpoints/<n>`, written through a
  *temporary* index. Your index, HEAD, branches and stash are never touched.
- **Edits are reviewed per hunk.** After a turn, its changes are diffed against
  the checkpoint; you keep or revert each hunk.
- **Rewind** restores the working tree to any checkpoint. A rewind first takes
  its own checkpoint, so it can be undone too.
- **Any provider.** Anthropic, any OpenAI-compatible endpoint (OpenAI,
  DeepSeek, OpenRouter, Ollama, LM Studio), Google Gemini, the Claude Code CLI,
  or an offline demo provider. Keys live in the macOS Keychain.

And it tries to be calm: minimal chrome, warm themes, and the feel carried by
small things like the caret.

## Features

**Editor** — TextKit 2 `NSTextView`; tree-sitter highlighting (Swift, Python,
JavaScript, TypeScript/TSX, JSON, C, C++, Java, Ruby, Lua, shell, Go, Rust) that reparses incrementally and
colours only the visible lines plus a margin; line numbers; current-line wash;
find bar; go to line; undo; save; auto-indent; tabs; file tree that loads
folders on expand; files changed on disk (by the agent or git) reload in place
with a brief warm highlight on the changed lines, unless you have unsaved edits.

**The caret** — drawn by Kaimara on Core Animation, not by AppKit. The
`NSTextView` insertion point and its timer are suppressed; a `CALayer` overlay
is positioned from TextKit 2's text segments. The timing rules live in a
unit-tested model (`EditorCore/CaretTiming.swift`):
- *Smooth* (default): opacity eases in and out over a 1.15 s period; it stays
  solid while you type or move and resumes blinking after 0.5 s idle.
- It glides to its new position in 60–80 ms (cubic ease-out), starting from
  where it is drawn at that moment, so fast typing never leaves it behind.
  Long jumps (clicks far away, go to line) snap instead.
- *Classic* (hard blink, no glide) and *Solid* are in Settings / the palette.
  Reduce Motion turns off fades and glides.
- It only shows and blinks in the key window of the active app.

**Source control** — status (porcelain v2), unified diffs, stage / unstage /
discard per file and per hunk (`git apply --cached`), commit, branch switch and
create. Status refreshes from FSEvents, debounced, off the main thread; there
is no polling timer.

**History graph** — commit graph with coloured lanes, merge/fork curves, HEAD
marker and ref pills; pages of 400 commits loaded as you scroll; commit details
with changed files that open as diffs; search by message, author or hash;
all branches vs current; Kaimara's checkpoint refs hidden unless you ask; context
menu with Copy Hash, Create Branch Here, Check Out (asks first if the tree is
dirty).

**Agent panel** — provider and model picker, streaming text (coalesced to
≤ 30 UI updates/s), tool-call cards, per-hunk review cards, an approval card
before `run_command`, the checkpoint stack (one small stone per checkpoint;
click one to rewind), and a token / cost meter (configurable price table).
Tools: `list_files`, `read_file`, `search_text`, `propose_edit` (exact
old/new string replacement), `run_command` (needs approval).

**Inline edits (⌘I)** — select lines (or put the caret on a line) and
describe a change in a small bar above them. The reply streams straight into
the file as a line diff: removed lines dimmed on a soft red wash, new lines on
a green one. ⌘⏎ accepts (one undo step), Esc rejects and restores the exact
text, and typing again asks for a revision of the same selection. It uses the
provider and model picked in the agent panel; Claude Code runs in plan mode so
it cannot touch files. While a diff is shown the editor is read-only and save
waits. The offline demo provider answers too, so it works without a key.

**Agent changes in the editor** — after an agent turn, every open file it
touched shows its pending changes in place: added lines on a green wash,
removed lines as struck-through "ghost" lines in a gap where they used to be
(they are not in the buffer), and small Keep / Revert buttons at the right
edge of each change. A strip above the file counts the changes, steps to the
next or previous one, and keeps or reverts them all. The **Agent Changes**
tab (⇧⌘R, or *Open* on the panel's review card) lists every
pending change across files with per-change, per-file and global Keep /
Revert. Marks follow the file on disk, so they hide while the buffer has
unsaved edits and come back after a save; they never touch the text, undo
history or dirty state.

**Agent modes, mentions and commands** — like the editor extensions (Claude
Code, Cursor, Codex): a switch under the prompt picks **Agent** (edits files,
runs commands with approval), **Plan** (reads, then proposes a numbered plan;
*Implement this plan* carries it out) or **Ask** (reads and answers). In Plan
and Ask only the reading tools are offered, any other call is refused, and no
checkpoint is made; the Claude Code CLI runs in its own plan mode. Type **@**
for a file picker (fuzzy), or `@path:12-20` for lines; mentioned files are
attached to the message. **⌘L** puts the selection in the prompt as such a
mention. **/** lists commands: `/new`, `/agent`, `/plan`, `/ask`,
`/model <name>`, `/review`, `/terminal`. Replies render Markdown (headings,
lists, inline code) and code blocks have **Copy** and **Insert** (at the
cursor, one undo step). Go to Line moved to ⌃G. Conversations are saved per
project after every turn (Application Support/Kaimara/conversations, newest
100); the clock in the panel header lists them to resume or delete, and
`/history` reopens the latest. Switching provider mid-conversation keeps the
history.

**Editor context for the agent** — each message carries a short
`<context>` block: the active file and caret line, the selected lines (or
about 40 lines around the caret), numbered like `read_file` output, the open
tabs and the uncommitted changes, so "fix this" needs no copy-pasting. A chip
above the input shows what will be attached (e.g. `Stats.swift:10–14 · 2
changed files`); click it to leave the context out. The transcript and the
checkpoint label keep only your words.

**Autocomplete** — pause for a moment at the end of a line and the agent
panel's provider suggests what comes next, as dim ghost text at the caret
(further lines open their own space under the caret's line, so nothing is
covered). **Tab** inserts it as one undoable step, **Esc** dismisses it, and
typing the characters it shows keeps the rest. It uses a fast model where
the provider has one (Claude Haiku for Anthropic, Gemini Flash), cleans the
reply (no fences, no echo of the typed line, no duplicate closing brace),
caps it at 8 lines and drops a reply that arrives after you've moved on.
Turn it off with Edit ▸ Autocomplete or the palette. It is off with the
Claude Code CLI (too slow per keystroke) and with the offline demo, whose
placeholder suggestions can be shown with *Show Demo Suggestions*.

**Terminal** — ⌃` opens a terminal panel under the editor (SwiftTerm, themed
from the editor's palette: the 16 ANSI colours are picked from the theme's
own hues), ⌃` again hides it and gives focus back to the editor; ⌃⇧` opens
another shell. Drag the top edge to resize. When the agent wants to run a
command you approve it in the panel (or *Always* for that exact command,
until Kaimara quits), and it runs in an **Agent** tab in plain view: in a real
pseudo-terminal, so colours and prompts work, and you can type into it or
stop it. The model gets the exit status and the output as plain text
(escape codes removed, progress bars collapsed to their last state). Pagers
are off for these commands, and the panel opens without taking focus. While
a shell is showing, its last 40 lines go into the agent's context, so "fix
this error" works after a failed build.

**Editing** — the everyday moves, each one undo step: ⌘/ comments or
uncomments the selected lines at their common indentation (in the language's
own marker); Tab and ⇧Tab (or ⌘] and ⌘[) indent and outdent a selection by
the file's own step, tabs or 2 or 4 spaces; ⌥↑ and ⌥↓ move lines, ⇧⌥↓
duplicates them. Brackets and quotes close themselves, are typed over when
already there, wrap a selection, and go together on Backspace; an apostrophe
in a word stays an apostrophe. Return keeps the indentation, goes a step
deeper after `{`, `(`, `[` or Python's `:`, and between `{` and `}` puts the
closer on its own line. The bracket beside the caret and its partner are
washed softly.

**Run** — a source file has ▶ Run in the tab bar, where Export sits for documents (⌘R, or *Run File* in the
palette). It saves the file and runs it from its own folder in a **Run** tab
of the terminal, through your login shell, so the Python or Node your
terminal uses is the one that runs. The tab shows the command, the output as
it comes, then the exit status and the time; click it to type into the
program; ▶ becomes ■ (⌘.) while it runs. C, C++, Objective-C, Java, Kotlin,
Rust, D and Fortran are compiled into a temporary folder first, so nothing is
left beside the source. Also Python, JavaScript, TypeScript, Swift, Go, Ruby,
PHP, Perl, Lua, R, Julia, Dart, Scala, Groovy, Haskell, OCaml, Elixir,
Erlang, Clojure, Zig, Nim, Crystal, C# scripts, PowerShell, shell scripts,
awk, Tcl, and any file with a `#!` line.

**Languages install themselves** — Run uses what the Mac already has. When a
language is missing, the tab says so and the Run button becomes *Install
Python* (or Node.js, Java, Go, Rust, Zig, Kotlin, Scala, Groovy, Julia, Lua,
Dart, Crystal, Nim, PowerShell): one click downloads it into
`~/Library/Application Support/Kaimara/toolchains` and runs the file. No
administrator password, nothing added to your PATH or shell profile, and a
language you install yourself later takes precedence. The downloads are done
by [mise](https://mise.jdx.dev), which Kaimara fetches the first time (about
20 MB). *Settings › Languages* lists them with their versions, installs any of
them ahead of time, removes them, and keeps them current: about once a week
Kaimara looks for new releases and installs them (switch *Weekly* off to do it
yourself with *Check Now*). An installed language's version is a menu: follow
the newest release, or stay on one release line (Python 3.12, Java 21) and
get only that line's fixes. C, C++, Objective-C and Swift come from Apple's Command Line Tools:
there the button opens macOS's own installer. For the other languages the tab
gives the command that installs them.

**Trace** — the Debug panel's first mode, and the one to start with. *Trace*
(in the tab bar, ⇧⌘T) runs the file to its end and records every line it
executed; then you walk through the run, forwards **and backwards**: next,
previous, a scrubber to drag through time, play. At each step the editor
marks the line that just ran and the panel draws the program's memory: one
box per running function with its variables, the objects on the heap, arrows
from every pointer and reference to what it points at, and what changed in
this step in yellow. A sentence says what happened ("`a` and `b` refer to the
same list. No copy was made"), and clicking any box explains it: what it is,
its size, where it lives, how long. Beside the line numbers, ×3 says a line
has run three times so far, and a crash is washed in red on its line. Click
beside a line number to jump to where that line runs next (⇧-click: before). With *Live* on, the trace
follows your typing: change one thing, stay on the same step, and see what it
does to memory. *Input* is what the program reads from the keyboard. Python
(`sys.settrace`), C and C++ (LLDB: vectors, strings, maps, `new` and
`delete`, smart pointers, dangling pointers, leaks, crashes explained on
their line) and Java (JDI). The tracers and the diagram are
[Code Trace](https://tracecode.netlify.app), by the same author, built in.

**Debugger** — the panel's *Live* mode. Click beside a line number for a breakpoint (a dot in the
margin; it stays with its line as you edit above it), then F5 or Start in the
Debug panel (the ladybird in the tab bar, ⇧⌘D). Kaimara builds the file with
debug information and runs it; when it stops, the line is washed in the
editor with a pointer in the margin, and the panel shows the call stack and
the variables of the frame you pick. Structures and collections open in
place and stay open from stop to stop, and a value that changed since the
last stop is marked, so a step shows what it did. Step over, into and out
(F10, F11, ⇧F11), continue, pause, restart, stop; breakpoints can be set
while the program runs; an expression can be evaluated where it is paused.
While it is paused, each line of the function so far shows, dimmed after its
end, the values of the variables it mentions (`total = 6   i = 2`), so the
code reads with its data. A breakpoint can wait for a condition: right-click
beside the line, or *when…* on its row in the panel, and type an expression
in the program's own language (`i == 7`); it then stops only when that holds,
and its dot carries an equals sign. *Watch* keeps expressions on show with
their value at every pause, marked when it changed.
*Input* is what the program reads from the keyboard (the same box as Trace's),
prepared before it starts; leave it empty and a field in the panel takes lines
while the program runs, with *End* for "no more input".
The program's output is in a **Debug** tab of the terminal. C, C++,
Objective-C, Swift and Rust run under LLDB, which comes with Apple's tools;
Python under debugpy, which Kaimara fetches into its own folder the first time.
Both speak the Debug Adapter Protocol, so other languages are a matter of
adding their adapter.

**Resizable panels** — drag the divider beside the sidebar, the agent or
source-control panel, the terminal, or between source and preview (Markdown,
LaTeX). The divider lights up under the pointer; double-click it to go back
to the default size. Sizes are remembered between launches, and the panels
give way before the editor gets narrower than 460 points.

**Search in the project** — in the sidebar, as in VS Code: ⇧⌘F switches the
left panel from Files to Search (a selection becomes the query; ⇧⌘1 goes
back). Every file, honouring `.gitignore` and searching what open editors
show (saved or not), with *Aa* (match case), *ab* (whole word) and *.**
(regular expression) chips and, under **…**, files to include and exclude
(`src/**, *.md`; `*.min.js, build`). Results list each file with its
matching lines, matches picked out; a click opens the file with the match
selected, and while Search is showing its matches are highlighted in the open
file too. **Replace** (the chevron, or ⌥⇧⌘F) previews each change inline and
replaces one match, one file or everything (⌥⌘↩, after a confirmation); in
regex mode `$1` refers to groups. Open files change through the editor (one
⌘Z), others on disk.

**Find in the file** — ⌘F opens a small find bar at the top right of the
editor (the selection becomes the query; ⌘E too). Every match is highlighted
in the text and the current one more strongly, with "3 of 12", ↩ / ⇧↩ (or
⌘G / ⇧⌘G) for next and previous, and the same *Aa*, *ab* and *.** options.
⌥⌘F opens it with Replace: replace one (↩) or all (⌥⌘↩), each one ⌘Z.
Highlights follow edits; Esc closes the bar and clears them.

**Clock and focus timer** — the time of day sits at the right of the status
bar (the date on hover), beside a Pomodoro timer: 25-minute focus sessions,
5-minute breaks and a long break after every four, all adjustable. A ring
shows the time left; a soft chime, a notification and a dock bounce mark the
end of each phase; breaks can start by themselves. It keeps running across
relaunches. Right-click either to hide it, or use the ⌘K palette.

**Export** — Markdown and LaTeX files get an **Export** button at the top right
(⇧⌘E, File menu, palette). Markdown exports to **PDF** (the preview's
rendering in the light Paper theme, on paginated A4 or Letter pages by
locale) or to a standalone **HTML** page with a small stylesheet that follows
light and dark mode. An export saved inside the project opens in a tab.
PDFs and code files have no Export button.

**Free and Pro (a preview)** — Pro is not for sale yet; *Settings › Plan*
switches between the two so both can be tried. On Free, one still line sits
under the agent's working status: a tip about Kaimara, or a sponsor's message
with a link, a new one each prompt. It is picked in rotation without looking
at your code or prompts, and nothing is sent anywhere for it; sponsors, when
there are any, come from `sponsors.json` in Kaimara's settings folder (a list of
`{"kind": "sponsored", "text": …, "link": …}`). On Pro there is no such line.
The conversation's total in the agent panel's header opens the usage meter:
tokens read and written and the cost for everyone; on Pro also how full the
context is, a line per model, and, roughly and for fun, what it comes to in
water and electricity.

**LaTeX** — `.tex` files open with the source beside a live PDF preview,
built with Tectonic (or latexmk / pdfLaTeX, whichever is installed) a moment
after typing stops and on save, from the editor's text, saved or not. Builds
go to `~/Library/Caches/Kaimara/latex`, never next to your files; `\input` and
images resolve from the file's folder. Errors are listed under the preview
with their line, and a click jumps there. The reading position survives
rebuilds. LaTeX source is coloured (commands, environments, math, comments)
and Export writes a fresh build. Without an engine, Kaimara says how to get one
(`brew install tectonic`).

**Files and tabs** — **+** and a folder button next to the project name (and
⌘N / ⌥⌘N) create a file or folder: the name is typed in place in the tree,
and a path like `src/util/a.swift` makes the folders in between. Right-click
any item for New File, New Folder, Rename, Move to Trash, Reveal in Finder and
Copy Path; open tabs follow a rename. ⌃⇥ / ⌃⇧⇥ (or ⇧⌘] / ⇧⌘[) switch tabs,
from the terminal too.

**⌘K palette** — files (fuzzy), every command, themes, recent folders, `:` for
a line, `>` for commands only. ⌘P opens files, ⇧⌘P commands.

**Markdown** — editor with Markdown colouring and a live native preview (no
WebView): swift-markdown parses, Kaimara renders to an attributed string
(headings, emphasis, links, lists, task lists, quotes, fenced code with the
same syntax colours, tables, rules, images relative to the file). The preview
re-renders off the main thread 120 ms after typing pauses. Editor / split /
preview toggle.

**PDF** — PDFKit viewer with thumbnails, zoom, fit width, go to page and find.
*Match Theme* re-tones pages for dark themes: lightness is mirrored in OKLab
into the theme's range (white paper → theme background, black ink → soft
text) while hue is kept, then the original pixels are painted back inside every
image rect found by scanning the page's content stream, so photos are
untouched. Scanned pages (one page-sized image) get a gentle dim instead of an
inversion. "Open in PDF Editor" appears when that app is installed (detected by
bundle id), otherwise "Open in Preview".

**Themes** — data files (JSON) with UI tokens, syntax colours, graph lane
colours and optional effects. One theme for Light and one for Dark, following
the system. Paper and Dusk are Kaimara's own; ported: Synthwave '84 (with an
optional, off-by-default neon glow), Nord, Rosé Pine, Rosé Pine Dawn, Gruvbox
Dark, Catppuccin Mocha and Latte, Solarized Dark and Light. Credits and
licences: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Screenshots

All captured from the running app with `screencapture -l` (window only) by
its `KAIMARA_SHOTS` mode, on a small demo repository.

| | Light (Paper) | Dark (Dusk) |
|---|---|---|
| Welcome | ![](docs/screenshots/welcome-light.png) | ![](docs/screenshots/welcome-dark.png) |
| Editor + Source Control | ![](docs/screenshots/editor-git-light.png) | ![](docs/screenshots/editor-git-dark.png) |
| Agent turn with review card and checkpoint | ![](docs/screenshots/agent-light.png) | ![](docs/screenshots/agent-dark.png) |
| History graph | ![](docs/screenshots/history-light.png) | ![](docs/screenshots/history-dark.png) |
| Markdown split view | ![](docs/screenshots/markdown-light.png) | ![](docs/screenshots/markdown-dark.png) |
| ⌘K palette | ![](docs/screenshots/palette-light.png) | ![](docs/screenshots/palette-dark.png) |
| PDF | ![](docs/screenshots/pdf-light.png) | ![](docs/screenshots/pdf-dark.png) |

PDF *Match Theme*, before and after (page 1 of a generated test PDF; the
photo is restored from the original render):

| Original | Match Theme (Dusk) |
|---|---|
| ![](docs/screenshots/pdf-original.png) | ![](docs/screenshots/pdf-match-theme.png) |

## Brand, clips and the site

`docs/brand/` holds the wordmark and the K as SVG (`Scripts/make-brand.py`
draws them; `Scripts/make-icon.swift` makes the app icon from the same K).
`site/` is the landing page: one static `index.html` and its assets, no
build step. The film on it is made from the app itself: a scripted
walkthrough saves a frame at each beat, and `Scripts/make-clip.swift` joins
them with a title card and captions:

```sh
KAIMARA_APPEARANCE=dark KAIMARA_BENCH=1 KAIMARA_SHOT_ONLY=clip-trace \
  KAIMARA_SHOTS=/tmp/frames KAIMARA_OPEN=<a git repo> build/Kaimara.app/Contents/MacOS/Kaimara
swift Scripts/make-clip.swift /tmp/frames site/assets/trace.mp4 "Trace" "See your code run, one step at a time."
```

`KAIMARA_SHOT_ONLY=clip-run` films Run the same way (`site/assets/run.mp4`):
a Lua script on a Mac without Lua, installed on the first Run, then a C++
file. Its install is real, so give it `KAIMARA_TOOLCHAINS=<an empty folder>`
whose path you don't mind being on screen (the install log prints it).
`KAIMARA_SHOT_ONLY=clip-debug` films the Live debugger finding a loop that
starts one too late (`site/assets/debug.mp4`).

## Build and run

Requires macOS 14+ and Xcode (for the SwiftUI/AppKit SDK).

```sh
Scripts/build-app.sh --open      # builds build/Kaimara.app (release) and opens it
swift test                        # all unit tests, no network
```

**Updates.** A build looks for newer versions only when it was given an
address: `KAIMARA_VERSION=0.2 KAIMARA_UPDATE_FEED=https://<site>/updates.json Scripts/build-app.sh`.
The feed is one small JSON file published with the site:

```json
{"version": "0.2", "url": "https://<site>/Kaimara-0.2.dmg", "notes": ["What changed"], "minimumSystem": "14.0"}
```

Once a day at most (Settings › Updates can switch that off) the app fetches
it, and when the version is newer it says so in the status bar and in
Settings, with the notes and a Download button that opens the link in the
browser. The download must be https; a release can be skipped. Nothing else
is sent. A build with no address (the default) never looks.

If `xcode-select` points at the Command Line Tools, prefix commands with
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (the build script
does this for you).

## Providers

Open the Agent panel (⇧⌘A) and pick a provider. The menu groups them by how
they're reached: **Sign in with your plan**, **API key**, **On this Mac**, and
the offline demo. Settings (⌘,) has both at the top. An empty agent panel
offers to connect a model when the chosen one isn't ready (signed out, or no
key).

**Sign in with your plan** — use a subscription you already have, through the
vendor's own CLI, so Kaimara never handles a password or token. *Sign In…* runs
the tool's browser sign-in (for Claude, `claude auth login`) in a small
window: the vendor's page opens in your browser, where Google, email or SSO
work; if the page shows a code, paste it into the window. Status comes from
`claude auth status`; *Sign Out* runs `claude auth logout`. When the tool is
missing, *Install…* runs its installer. Claude works today; ChatGPT (Codex)
and Gemini (Gemini CLI) are listed as coming next.

**API keys** are stored in the login Keychain under the service
`dev.kaimara.api-keys`.

| Provider | Needs | Notes |
|---|---|---|
| Claude (your plan) | signing in (Claude Code) | one live Claude Code session per conversation, like the editor extensions (see below) |
| Anthropic API | API key | Messages API, streaming, tool use |
| OpenAI API, DeepSeek, OpenRouter | API key | OpenAI-compatible chat completions |
| Gemini API | API key | `streamGenerateContent` with function calling |
| Ollama, LM Studio | nothing (on this Mac) | `http://localhost:11434/v1`, `http://localhost:1234/v1` |
| Offline demo | nothing | deterministic; drives the real tool loop (lists, reads, edits a Markdown file) so you can try review and rewind offline |

**Claude in Kaimara works like Claude Code in the terminal** — Kaimara keeps one
`claude -p --input-format stream-json --output-format stream-json
--permission-prompt-tool stdio` process per conversation and talks to it
both ways, as the VS Code extension does:

- Steps read as in the terminal: `● Bash(swift test)` then `⎿` and the first
  lines of output (click for all), `Update(file)` with its diff, the todo
  list as a checklist, a subagent's steps nested under its Task, and
  "✻ Thinking" with whatever thinking the model shares.
- A status line says what is actually happening, not a random verb:
  "Running a command… (12s · ↓ 1.2k tokens · esc to interrupt)".
- Permission questions come to Kaimara: "Make this edit to src/a.swift?" with
  the diff, or "Run this command?", answered with 1 *Yes*, 2 *Yes, and don't
  ask again* (Claude Code's own suggestion: all edits this session, or a rule
  such as `Bash(npm test)`), or 3 *No, and tell Claude what to do differently*.
- **Esc** interrupts the turn; the session stays open for the next message.
- **/** lists Claude Code's own commands too (`/compact`, `/init`, custom
  commands, skills); they're passed through as typed.
- Plan and Ask switch Claude Code's permission mode in place (`plan`), Agent
  is its `default` mode (it asks before edits and commands).
- The bar shows plan usage ("48% of 5-hour limit") instead of a dollar cost.
- New Conversation starts a new Claude Code session; a saved conversation
  resumes its own session (`--resume`). Every turn still gets a checkpoint
  and the review card.

`KAIMARA_LIVE_CLAUDE=1 swift test --filter ClaudeCodeLive` checks this against
the real `claude` (Haiku, a scratch folder): a permission prompt, a second
message in the same session, and an interrupt.

**A fresh profile** — `Scripts/fresh-app.sh` opens "Kaimara (fresh)", a copy of
the built app with its own bundle id: separate settings, keys (Keychain
service `dev.kaimara.api-keys.fresh`), conversations and CLI sign-ins
(`CLAUDE_CONFIG_DIR` and `CODEX_HOME` under its own Application Support
folder). Each run wipes them, so it starts as a new install would: no folder
open, nothing signed in. The everyday Kaimara is not touched.

## Architecture

```
KaimaraApp  (SwiftUI shell + AppKit editor, PDFKit)          Sources/KaimaraApp
  ├─ EditorCore      line index, incremental tree-sitter highlighter,
  │                  caret timing model, fuzzy matcher, run recipes
  ├─ Debugger        Debug Adapter Protocol client and session
  │                  (lldb-dap, debugpy)
  ├─ Tracing         whole-run traces: the Code Trace tracers (Python,
  │                  C/C++ under LLDB, Java under JDI) and their diagram
  ├─ MarkdownRender  swift-markdown -> NSAttributedString, source tokens
  ├─ PDFTone         OKLab tone map, content-stream image-rect scanner
  ├─ Themes          theme JSON + WCAG contrast maths
  ├─ SwiftTerm       terminal emulator view (package dependency)
  └─ Agent           tool loop, workspace tools, review, PTY commands,
                     demo provider
       ├─ Providers  ChatProvider: Anthropic, OpenAI-compatible, Gemini,
       │             Claude Code; SSE / JSONL parsing; Keychain; prices
       └─ GitKit     git CLI wrapper, porcelain v2, diffs and hunks,
                     hidden-ref checkpoints, history + lane layout
```

Every module except the app target is covered by `swift test`.

## Tests

`swift test` runs **255 tests** (Swift Testing), all offline, in about 3 s:

- **GitKit** — porcelain v2 and diff parsing; stage/unstage/discard per hunk
  against temp repos (including paths with spaces and Unicode, binary files,
  executable bits); checkpoints with untracked files and a dirty index, rewind
  and undoing a rewind, surviving `git gc`; the lane layout for linear
  history, branch + merge, octopus merges, multiple roots, crossing branches
  and page-boundary stability; and that `status` never rewrites `.git/index`.
- **Providers** — request encoding and stream parsing for each adapter from
  fixture streams (Anthropic SSE, OpenAI-compatible SSE incl. Ollama, Gemini
  SSE, Claude Code stream-json captured from one real run), errors and usage.
- **Agent** — autocomplete (where it may suggest, context cut at line
  boundaries, reply clean-up); agent commands in a pseudo-terminal (exit codes, a real tty,
  input forwarded, timeout and stop via the process group, a background job
  that keeps the terminal open does not hang the turn) and the terminal
  output clean-up; the editor context block (rendering, size cap, stripping it
  back off, and that it reaches the model but not the checkpoint label);
  where a diff hunk lands in the new file (added lines, the
  anchor for removed lines, deletions at the end and without context); inline edits (line targeting, context cut at line
  boundaries, reply clean-up, the line diff against random inputs);
  the tool loop with scripted providers, approval policies,
  per-hunk review, checkpoint + rewind per turn, external agents whose tools
  are displayed but not executed, cost metering.
- **EditorCore** — incremental line index vs full rescan on random edits,
  incremental and deferred tree-sitter reparses vs full parses, every embedded
  query compiles, caret blink/idle/glide timing, fuzzy matching; the editing
  commands (comment, indent, move, duplicate, pairs, Return, bracket
  matching) as text in, text and selection out; run
  recipes: the command per language, shell quoting, the missing-tool guard
  run as real shell, and install-then-run against a stand-in installer.
- **Tracing** — the tracers run for real: a Python program traced line by
  line with its heap, an error as the last step, a syntax error as a compile
  failure, an endless loop stopped at the step limit, a stuck program timed
  out; C++ with a vector on the heap, plain C, Java, and a compile error
  that names the user's file (each skipped where its tools are absent).
- **Debugger** — message framing across split reads; and against the real
  LLDB adapter (skipped where it is absent): a C program built, stopped at a
  breakpoint, stepped into, out and over, a struct opened, the changed value
  marked, a breakpoint added while paused, output and exit status; a missing
  program explained; a running program paused and stopped.
- **Typeset** — TeX error parsing (Tectonic and classic logs), the build
  folder, and a real build with an `\input` from the source folder (skipped
  without an engine).
- **MarkdownRender** — export to a paginated PDF (page size, text) and to
  standalone HTML; structure and attributes of a fixture document
  (headings, emphasis, links, lists, task lists, code colouring, quote, table,
  rule, relative image).
- **PDFTone** — image-rect extraction on generated PDFs (text only, text +
  image, rotated/scaled image, hand-written inline image, scanned page) and
  the colour mapping (white → background, black → text, hue kept).
- **Themes** — every bundled theme loads and has body text ≥ 4.5:1 and syntax
  colours ≥ 3:1 against its background, computed in the test.

`Scripts/check-flows.sh` drives the built app end to end against a throwaway
repository (real key events into the editor, then the app's own models):
type and save, status, stage, commit, an offline agent turn that edits a file
open in a tab, its review card and checkpoint, and a rewind that restores the
file without touching the index; the agent's change marked in the open
editor and reverted from there; then an inline edit with ⌘I: the diff
appears, save waits, Esc restores the exact text, ⌘⏎ accepts and a single
undo reverts it; then the terminal: ⌃` opens a shell, typed commands run and
their output reaches the agent's context, an approved agent command runs in
the Agent tab with the right exit status and plain output, a denied one does
not run, and ⌃` hides the panel and returns focus to the editor; then
autocomplete: a suggestion appears after a pause, is not in the text, survives
typing what it shows, Esc dismisses it (and it stays quiet until the text
changes), Tab inserts it and one undo removes it, and a fresh line gets a
two-line suggestion whose gap closes on Esc; then files: New File with a
path creates the folders and opens the file, an existing name is refused, a
rename moves the file and its tab follows, and ⌃⇥ / ⌃⇧⇥ switch tabs; then
export: Markdown to PDF and HTML, no Export for code, a LaTeX file builds a
preview, an error is reported on its line, the export is a real PDF, and
nothing is built next to the source; then the agent: `/plan` switches mode, a
Plan turn answers with a plan, changes nothing and makes no checkpoint,
`/agent` switches back, ⌘L puts the selection in the prompt as a mention, and
an @-mention attaches the file; then Search in the sidebar: whole word,
files to include, a result opens with the match selected, and replace on disk
and in an open editor (undone in one step); then find in the file: ⌘F
highlights every match, next and previous wrap, whole word, replace all and
one undo, closing clears the highlights, and project search highlights its
matches in the open file; and a file written from outside the app appears in the
tree and goes when deleted; and Run: a script's output and exit status in the
Run tab, unsaved edits saved first, Stop; and Debug: a C program stopped at a
breakpoint set in the margin, its stack and variables, a step, its output, a
build error explained (with `KAIMARA_BENCH_PYTHON=1`, a Python script too); and
Trace: a Python run recorded, its line marked, two frames and a shared list
drawn with arrows, a step back, a jump to a line, a live re-trace after an
edit, a compile error, and C under LLDB; the editing commands; and the update
check (a newer version offered, skipped, asked for again, an unreadable feed).
All 176 steps pass.
`KAIMARA_BENCH_ONLY=run-debug` runs just the Run, Debug and Trace steps, which
send no keystrokes; `KAIMARA_BENCH_ONLY=languages` (with `KAIMARA_TOOLCHAINS` set
to a scratch folder) installs a language, runs a file with it and removes it. It brings the app to the front and types
into it, so leave the machine alone while it runs.

## Performance

Measured with `Scripts/measure.sh` on an M3 Pro MacBook Pro (macOS 26.6),
release build, **while other benchmark jobs were running on the machine**,
so treat these as upper bounds. Workspace: a mid-size Python repo with three
files open.

| Budget | Target | Measured | |
|---|---|---|---|
| Cold launch to first visible window | < 1 s | 197–212 ms (5 runs) | met |
| Idle CPU, file open, caret blinking | < 0.5 % | 0.06 % (30 × 1 s `top` samples) | met |
| Memory | < ~120 MB | 68 MB `phys_footprint` (RSS 147 MB, which counts shared system frameworks) | met |
| Keystroke to committed frame | ≤ 16 ms | median 13.3 ms, p95 14.8 ms, max 22.8 ms | p95 met, max not |
| Same, 15,350-line / 739 KB Swift file | ≤ 16 ms | median 11.8 ms, p95 13.9 ms, max 24.2 ms | p95 met, max not |
| History, first page of 400 commits (vLLM bare clone, 27.8k commits) | < ~300 ms | `git log` 323 ms + lane layout 0.2 ms | slightly over |
| App bundle | small | 13 MB (no WebViews; most of it is tree-sitter grammar tables) | |

How latency is measured: 300 synthetic key events are posted through
`NSApp.postEvent` at 25 keys/s (so they take the normal
`sendEvent → keyDown` path), and a run-loop observer ordered after Core
Animation's commit records when the frame containing the change is
committed. The time spent inside `keyDown` itself (insertion, incremental
reparse, re-colouring, caret) is median 6.0 ms / p95 7.1 ms; most of the rest
is waiting for the display cycle. It does not include the display's own scan-out.

What keeps it light:

- The caret blink and glide are Core Animation animations on a 2 pt layer,
  composited by the render server (capped at 30 fps); the app does no
  per-frame work and no timers run while idle. The caret stops in non-key or
  hidden windows.
- File changes come from FSEvents; git status is debounced (300 ms) and runs
  off the main thread with `GIT_OPTIONAL_LOCKS=0`, so it never writes
  `.git/index` and re-triggers itself (this loop was the one budget miss
  found and fixed while measuring: idle CPU went from 1.1 % to 0.06 %).
- Tree-sitter reparses incrementally with real row/column edit points;
  only the visible lines are re-coloured per keystroke (with a margin filled
  in on scroll). Above 5,000 lines the reparse runs right after the frame, so
  the glyph appears first in the colours already there.
- The file tree loads folders on expand; history loads in pages; agent
  streaming is coalesced to ≤ 30 UI updates/s; the Markdown preview renders
  off the main thread; PDF pages are re-toned per page at screen resolution
  into a 6-entry LRU, never the whole document.
- Dependencies: SwiftTreeSitter + grammars (parsing) and swift-markdown
  (Markdown). Nothing else.

Reproduce:

```sh
Scripts/build-app.sh
KAIMARA_HISTORY_REPO=/path/to/big.git Scripts/measure.sh /path/to/workspace relative/file.py
Scripts/check-flows.sh
```

## Known limitations

- Keystroke latency meets 16 ms at p95 but single keystrokes reach ~23 ms,
  and the first history page on a 28k-commit repository takes ~320 ms
  because `git log --topo-order` must walk the graph before printing.
- How things were verified: unit tests, the scripted end-to-end flow above,
  and the screenshots. Not yet exercised by hand in this release: the find
  bar, the Settings window, branch switching and creation from the menu, the
  history context-menu actions, PDF find/zoom/go-to-page, and live API
  providers (only the offline demo provider and one tiny Claude Code CLI run
  were used; provider streams are tested against recorded fixtures).
- **Typing fade-in is not implemented.** Newly typed characters appear
  instantly. A per-glyph fade needs per-frame redraws of text fragments,
  which conflicts with the zero-input-latency rule; it was skipped rather than
  shipped janky.
- **Selection** is AppKit's native rectangle in the theme's selection colour;
  rounded, fading selection is not implemented.
- **Soft wrap only**: long lines wrap; there is no horizontal scrolling mode.
- Syntax highlighting needs a tree-sitter grammar: Swift, Python, JS, TS/TSX,
  JSON, C, C++, Java, Ruby, Lua, shell, Go and Rust. Other files are plain text. Files over 5 MB are not
  highlighted.
- The Markdown preview has no scroll sync, and tables are laid out with tab
  stops (no cell borders or wrapping).
- PDF *Match Theme* re-tones vector figures and charts along with the text
  (only raster images are restored). Text selection and find keep working
  because PDFKit still owns the page; the selection highlight is drawn by
  PDFKit on top of the re-toned page.
- The diff view is unified only (no side-by-side).
- History search returns a flat list without lanes.
- The agent's `run_command` runs `/bin/zsh -c` in the workspace (10 minute
  timeout) after you approve it; there is no sandbox beyond that approval.
- SwiftTerm is pinned to 1.11.2, the last release without Metal shaders
  (newer ones need Xcode's optional Metal toolchain to build).
- Languages Kaimara installs come as the latest release, fetched by mise from
  each language's own distribution, and follow new releases (a weekly update
  can move one to its next major version) unless you pick a release line for
  it in Settings. One version of a language at a time, for the whole Mac
  user, not per project.
  Rust, Nim and Crystal still need Apple's Command Line Tools to link.
  Haskell, OCaml, R, Fortran, D, Erlang/Elixir, Clojure, PHP and C# scripts
  are not installed by Kaimara.
- Trace is for single-file programs that finish: up to 1,000 steps and 60
  seconds, one statement per line reads best, and the traced program cannot
  be typed into while it runs (give its input beforehand). Java traces need a
  JDK. The diagram is a web view; everything else in Kaimara is native.
- The debugger debugs one file at a time (no projects, launch configurations
  or arguments yet). The program's keyboard input is given beforehand in the
  Input box; it cannot be typed while the program runs. There are no conditional breakpoints, watch list or values shown inline in the
  source. Java, Go, JavaScript and the rest are not debuggable yet. Only the
  thread that stopped is shown.
- Terminal tabs are not restored after relaunch. No MCP client yet.
- The app is ad-hoc signed and not notarized, so macOS warns on first open.
  `Scripts/release.sh <version>` signs with a Developer ID, notarizes and
  staples it once an Apple Developer account is set up (it has not been run:
  there is no such account on this machine).
- Updates are announced, not installed: the app says a newer version exists
  and opens the download. It does not replace itself.

## Next

- Autocomplete: accept word by word; count its tokens in the cost meter.
- An MCP client over stdio so external tool servers plug
  into the agent loop.
- Side-by-side diffs; rounded, fading selection; optional typing fade-in if it
  can be done without touching input latency.
- Markdown scroll sync; richer table rendering.
- Tree-sitter Markdown grammar; more languages.
- Notarized release build.

## Licence

Apache-2.0. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
