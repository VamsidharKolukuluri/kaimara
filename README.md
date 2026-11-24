# Cairn

A small, quiet, native macOS code editor with Git built in and a
bring-your-own-provider AI agent whose every turn leaves a **git checkpoint**
you can rewind to.

> Status: an early v0.1 built as a portfolio project. Everything listed under
> *Features* is implemented and covered by tests or was checked by hand as
> described; gaps are listed plainly under *Known limitations* and *Next*.

## Why

Most AI editors let an agent rewrite your files and leave you to sort out the
result. Cairn treats the working tree as something to protect:

- **Every agent turn starts with a checkpoint.** Before a turn runs, Cairn
  snapshots the whole working tree (tracked, modified and untracked files) as a
  commit on a hidden ref, `refs/cairn/checkpoints/<n>`, written through a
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
JavaScript, TypeScript/TSX, JSON, C, Go, Rust) that reparses incrementally and
colours only the visible lines plus a margin; line numbers; current-line wash;
find bar; go to line; undo; save; auto-indent; tabs; file tree that loads
folders on expand; files changed on disk (by the agent or git) reload in place
with a brief warm highlight on the changed lines, unless you have unsaved edits.

**The caret** — drawn by Cairn on Core Animation, not by AppKit:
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
all branches vs current; Cairn's checkpoint refs hidden unless you ask; context
menu with Copy Hash, Create Branch Here, Check Out (asks first if the tree is
dirty).

**Agent panel** — provider and model picker, streaming text (coalesced to
≤ 30 UI updates/s), tool-call cards, per-hunk review cards, an approval card
before `run_command`, the checkpoint "cairn" (one small stone per checkpoint;
click one to rewind), and a token / cost meter (configurable price table).
Tools: `list_files`, `read_file`, `search_text`, `propose_edit` (exact
old/new string replacement), `run_command` (needs approval).

**⌘K palette** — files (fuzzy), every command, themes, recent folders, `:` for
a line, `>` for commands only. ⌘P opens files, ⇧⌘P commands.

**Markdown** — editor with Markdown colouring and a live native preview (no
WebView): swift-markdown parses, Cairn renders to an attributed string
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
the system. Paper and Dusk are Cairn's own; ported: Synthwave '84 (with an
optional, off-by-default neon glow), Nord, Rosé Pine, Rosé Pine Dawn, Gruvbox
Dark, Catppuccin Mocha and Latte, Solarized Dark and Light. Credits and
licences: [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## Build and run

Requires macOS 14+ and Xcode (for the SwiftUI/AppKit SDK).

```sh
Scripts/build-app.sh --open      # builds build/Cairn.app (release) and opens it
swift test                        # all unit tests, no network
```

If `xcode-select` points at the Command Line Tools, prefix commands with
`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (the build script
does this for you).

## Providers

Open the Agent panel (⇧⌘A) and pick a provider. Keys go in Settings (⌘,) and
are stored in the login Keychain under the service `dev.cairn.api-keys`.

| Provider | Needs | Notes |
|---|---|---|
| Offline demo | nothing | deterministic; drives the real tool loop (lists, reads, edits a Markdown file) so you can try review and rewind offline |
| Anthropic | API key | Messages API, streaming, tool use |
| OpenAI-compatible | key (not for local servers) | OpenAI, DeepSeek, OpenRouter, Ollama `http://localhost:11434/v1`, LM Studio `http://localhost:1234/v1` |
| Google Gemini | API key | `streamGenerateContent` with function calling |
| Claude Code | the `claude` CLI, logged in | runs `claude -p --output-format stream-json` in the folder; Claude Code runs its own tools, Cairn shows them and still checkpoints the turn |

## Architecture

```
CairnApp  (SwiftUI shell + AppKit editor, PDFKit)          Sources/CairnApp
  ├─ EditorCore      line index, incremental tree-sitter highlighter,
  │                  caret timing model, fuzzy matcher
  ├─ MarkdownRender  swift-markdown -> NSAttributedString, source tokens
  ├─ PDFTone         OKLab tone map, content-stream image-rect scanner
  ├─ Themes          theme JSON + WCAG contrast maths
  └─ Agent           tool loop, workspace tools, review, demo provider
       ├─ Providers  ChatProvider: Anthropic, OpenAI-compatible, Gemini,
       │             Claude Code; SSE / JSONL parsing; Keychain; prices
       └─ GitKit     git CLI wrapper, porcelain v2, diffs and hunks,
                     hidden-ref checkpoints, history + lane layout
```

Every module except the app target is covered by `swift test`.

## Tests

TEST_SUMMARY

## Performance

PERF_SECTION

## Known limitations

- **Typing fade-in is not implemented.** Newly typed characters appear
  instantly. A per-glyph fade needs per-frame redraws of text fragments,
  which conflicts with the zero-input-latency rule; it was skipped rather than
  shipped janky.
- **Selection** is AppKit's native rectangle in the theme's selection colour;
  rounded, fading selection is not implemented.
- **Soft wrap only**: long lines wrap; there is no horizontal scrolling mode.
- Syntax highlighting needs a tree-sitter grammar: Swift, Python, JS, TS/TSX,
  JSON, C, Go and Rust. Other files are plain text. Files over 5 MB are not
  highlighted.
- The Markdown preview has no scroll sync, and tables are laid out with tab
  stops (no cell borders or wrapping).
- PDF *Match Theme* re-tones vector figures and charts along with the text
  (only raster images are restored). Text selection and find keep working
  because PDFKit still owns the page; the selection highlight is drawn by
  PDFKit on top of the re-toned page.
- The diff view is unified only (no side-by-side).
- History search returns a flat list without lanes.
- The agent's `run_command` runs `/bin/zsh -c` in the workspace (120 s timeout) after you
  approve it; there is no sandbox beyond that approval.
- No integrated terminal and no MCP client yet.
- The app is ad-hoc signed and not notarized.

## Next

- Integrated terminal (SwiftTerm) and an MCP client over stdio so external
  tool servers plug into the agent loop.
- Side-by-side diffs; rounded, fading selection; optional typing fade-in if it
  can be done without touching input latency.
- Markdown scroll sync; richer table rendering.
- Tree-sitter Markdown grammar; more languages.
- Notarized release build.

## Licence

Apache-2.0. See [LICENSE](LICENSE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
