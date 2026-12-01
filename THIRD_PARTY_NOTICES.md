# Third-party notices

Kaimara is Apache-2.0 licensed. It depends on, or ports data from, the
following projects. Each is used under its own licence, reproduced or
referenced below.

## Swift packages

| Package | Licence | Used for |
|---|---|---|
| [SwiftTreeSitter](https://github.com/ChimeHQ/SwiftTreeSitter) 0.9.0 | BSD-3-Clause | tree-sitter runtime bindings |
| tree-sitter grammars: [swift](https://github.com/alex-pinkus/tree-sitter-swift), [python](https://github.com/tree-sitter/tree-sitter-python), [javascript](https://github.com/tree-sitter/tree-sitter-javascript), [typescript](https://github.com/tree-sitter/tree-sitter-typescript), [json](https://github.com/tree-sitter/tree-sitter-json), [c](https://github.com/tree-sitter/tree-sitter-c), [go](https://github.com/tree-sitter/tree-sitter-go), [rust](https://github.com/tree-sitter/tree-sitter-rust), [cpp](https://github.com/tree-sitter/tree-sitter-cpp), [java](https://github.com/tree-sitter/tree-sitter-java), [ruby](https://github.com/tree-sitter/tree-sitter-ruby), [bash](https://github.com/tree-sitter/tree-sitter-bash) | MIT | parsers; their `queries/highlights.scm` files are embedded in `Sources/EditorCore/HighlightQueries.swift` |
| [swift-markdown](https://github.com/swiftlang/swift-markdown) 0.7.3 (with swift-cmark) | Apache-2.0 (cmark: BSD-2-Clause) | Markdown parsing |
| [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 1.11.2 | MIT | Terminal emulator for the terminal panel |

## Fetched at run time (not part of the app)

| Tool | License | When |
|---|---|---|
| [mise](https://mise.jdx.dev) | MIT | Downloaded into `~/Library/Application Support/Kaimara/toolchains` the first time you ask Kaimara to install a language; it then downloads that language from its own distribution, under that language's licence. |
| [debugpy](https://github.com/microsoft/debugpy) | MIT | Downloaded with `pip` into the same folder the first time a Python file is debugged in Live mode. |

Trace mode's tracers and diagram come from Code Trace, by the same author as Kaimara.

## Colour themes

The bundled themes in `Sources/Themes/Themes/` other than Paper and Dusk are
ports of published palettes. Colours whose contrast against the background
was below 3:1 were nudged (see each theme's `credit` field).

| Theme | Source | Licence |
|---|---|---|
| Synthwave '84 | [robb0wen/synthwave-vscode](https://github.com/robb0wen/synthwave-vscode) | MIT, notice below |
| Nord | [nordtheme/nord](https://github.com/nordtheme/nord) | MIT, Copyright (c) 2016-present Sven Greb |
| Rosé Pine, Rosé Pine Dawn | [rose-pine/rose-pine-theme](https://github.com/rose-pine/rose-pine-theme) | MIT, Copyright (c) 2023 Rosé Pine |
| Gruvbox Dark | [morhetz/gruvbox](https://github.com/morhetz/gruvbox) | MIT/X11 (stated in its README), Copyright (c) Pavel Pertsev |
| Catppuccin Mocha, Latte | [catppuccin/catppuccin](https://github.com/catppuccin/catppuccin) | MIT, Copyright (c) 2021 Catppuccin |
| Solarized Dark, Light | [altercation/solarized](https://github.com/altercation/solarized) | MIT, Copyright (c) 2011 Ethan Schoonover |

### SynthWave '84 — MIT License

Copyright (c) 2019 Robb Owen

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

The MIT licence text above applies equally to the other MIT-licensed
projects listed, with their respective copyright lines.
