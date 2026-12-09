// The text editor: CodeMirror 6, set up to look and behave like Kaimara on the Mac.
import { EditorState, StateEffect, StateField, Compartment } from '@codemirror/state';
import { EditorView, keymap, lineNumbers, highlightActiveLine, highlightActiveLineGutter, drawSelection, dropCursor, Decoration, rectangularSelection, crosshairCursor } from '@codemirror/view';
import { defaultKeymap, history, historyKeymap, indentWithTab, toggleComment } from '@codemirror/commands';
import { indentOnInput, bracketMatching, syntaxHighlighting, HighlightStyle, indentUnit, StreamLanguage, foldKeymap } from '@codemirror/language';
import { closeBrackets, closeBracketsKeymap, autocompletion, completionKeymap } from '@codemirror/autocomplete';
import { searchKeymap, highlightSelectionMatches, search, openSearchPanel } from '@codemirror/search';
import { tags as t } from '@lezer/highlight';
import { javascript } from '@codemirror/lang-javascript';
import { python } from '@codemirror/lang-python';
import { cpp } from '@codemirror/lang-cpp';
import { java } from '@codemirror/lang-java';
import { rust } from '@codemirror/lang-rust';
import { go } from '@codemirror/lang-go';
import { json } from '@codemirror/lang-json';
import { markdown } from '@codemirror/lang-markdown';
import { html } from '@codemirror/lang-html';
import { css } from '@codemirror/lang-css';
import { php } from '@codemirror/lang-php';
import { sql } from '@codemirror/lang-sql';
import { xml } from '@codemirror/lang-xml';
import { yaml } from '@codemirror/lang-yaml';
import { ruby } from '@codemirror/legacy-modes/mode/ruby';
import { shell } from '@codemirror/legacy-modes/mode/shell';
import { lua } from '@codemirror/legacy-modes/mode/lua';
import { swift } from '@codemirror/legacy-modes/mode/swift';
import { toml } from '@codemirror/legacy-modes/mode/toml';
import { kotlin, csharp, scala, dart } from '@codemirror/legacy-modes/mode/clike';
import { powerShell } from '@codemirror/legacy-modes/mode/powershell';
import { dockerFile } from '@codemirror/legacy-modes/mode/dockerfile';
import { perl } from '@codemirror/legacy-modes/mode/perl';
import { r } from '@codemirror/legacy-modes/mode/r';
import { julia } from '@codemirror/legacy-modes/mode/julia';
import { haskell } from '@codemirror/legacy-modes/mode/haskell';

const legacy = mode => () => StreamLanguage.define(mode);

/** Extension -> [everyday name, language support, spaces per indent]. */
const LANGUAGES = {
  py: ['Python', python, 4], pyw: ['Python', python, 4],
  js: ['JavaScript', () => javascript(), 2], mjs: ['JavaScript', () => javascript(), 2], cjs: ['JavaScript', () => javascript(), 2],
  jsx: ['JavaScript', () => javascript({ jsx: true }), 2],
  ts: ['TypeScript', () => javascript({ typescript: true }), 2], mts: ['TypeScript', () => javascript({ typescript: true }), 2],
  tsx: ['TypeScript', () => javascript({ typescript: true, jsx: true }), 2],
  c: ['C', cpp, 4], h: ['C', cpp, 4], cpp: ['C++', cpp, 4], cc: ['C++', cpp, 4], cxx: ['C++', cpp, 4], hpp: ['C++', cpp, 4], hh: ['C++', cpp, 4],
  java: ['Java', java, 4], rs: ['Rust', rust, 4], go: ['Go', go, 4],
  json: ['JSON', json, 2], md: ['Markdown', markdown, 2], markdown: ['Markdown', markdown, 2],
  html: ['HTML', html, 2], htm: ['HTML', html, 2], css: ['CSS', css, 2], php: ['PHP', php, 4], sql: ['SQL', sql, 2],
  xml: ['XML', xml, 2], svg: ['XML', xml, 2], yaml: ['YAML', yaml, 2], yml: ['YAML', yaml, 2],
  rb: ['Ruby', legacy(ruby), 2], sh: ['Shell', legacy(shell), 2], bash: ['Shell', legacy(shell), 2], zsh: ['Shell', legacy(shell), 2],
  lua: ['Lua', legacy(lua), 2], swift: ['Swift', legacy(swift), 4], toml: ['TOML', legacy(toml), 2],
  kt: ['Kotlin', legacy(kotlin), 4], kts: ['Kotlin', legacy(kotlin), 4], cs: ['C#', legacy(csharp), 4], scala: ['Scala', legacy(scala), 2],
  dart: ['Dart', legacy(dart), 2], ps1: ['PowerShell', legacy(powerShell), 4], pl: ['Perl', legacy(perl), 4], r: ['R', legacy(r), 2],
  jl: ['Julia', legacy(julia), 4], hs: ['Haskell', legacy(haskell), 2],
};
const BY_NAME = { dockerfile: ['Dockerfile', legacy(dockerFile), 4], makefile: ['Makefile', null, 4] };

export function languageOf(fileName) {
  const lower = (fileName || '').toLowerCase();
  const ext = lower.includes('.') ? lower.split('.').pop() : '';
  const entry = LANGUAGES[ext] || BY_NAME[lower];
  return entry ? { name: entry[0], support: entry[1], indent: entry[2] } : { name: 'Plain Text', support: null, indent: 4 };
}

// Colours come from CSS variables, so changing the theme repaints without touching the editor.
const v = name => `var(--syn-${name})`;
const highlight = HighlightStyle.define([
  { tag: [t.keyword, t.controlKeyword, t.operatorKeyword, t.definitionKeyword, t.moduleKeyword, t.modifier, t.self], color: v('keyword') },
  { tag: [t.string, t.special(t.string), t.character, t.regexp, t.escape], color: v('string') },
  { tag: [t.comment, t.lineComment, t.blockComment, t.docComment, t.meta], color: v('comment'), fontStyle: 'italic' },
  { tag: [t.number, t.integer, t.float], color: v('number') },
  { tag: [t.bool, t.null, t.atom, t.constant(t.variableName), t.standard(t.variableName)], color: v('constant') },
  { tag: [t.typeName, t.className, t.namespace, t.tagName], color: v('type') },
  { tag: [t.function(t.variableName), t.function(t.propertyName), t.definition(t.function(t.variableName)), t.macroName], color: v('function') },
  { tag: [t.propertyName, t.attributeName, t.labelName], color: v('property') },
  { tag: [t.annotation, t.processingInstruction, t.attributeValue], color: v('attribute') },
  { tag: [t.operator, t.punctuation, t.separator, t.bracket], color: v('operator') },
  { tag: t.heading, color: v('keyword'), fontWeight: '700' },
  { tag: t.strong, fontWeight: '700' }, { tag: t.emphasis, fontStyle: 'italic' },
  { tag: [t.link, t.url], color: v('function'), textDecoration: 'underline' },
  { tag: t.invalid, color: 'var(--bad)' },
]);

/** The line a trace is on (1-based, or 0 for none), drawn as a wash across the line. */
export const setTraceLine = StateEffect.define();
const traceLine = StateField.define({
  create: () => Decoration.none,
  update(deco, tr) {
    deco = deco.map(tr.changes);
    for (const e of tr.effects) {
      if (!e.is(setTraceLine)) continue;
      const { line, crash } = e.value || {};
      if (!line || line > tr.state.doc.lines) { deco = Decoration.none; continue; }
      deco = Decoration.set([Decoration.line({ class: crash ? 'cm-trace-crash' : 'cm-trace-line' }).range(tr.state.doc.line(line).from)]);
    }
    return deco;
  },
  provide: f => EditorView.decorations.from(f),
});

/** A fresh editor state for one file. `on` carries the page's callbacks. */
export function createState(text, fileName, on) {
  const lang = languageOf(fileName);
  return EditorState.create({
    doc: text,
    extensions: [
      lineNumbers(), highlightActiveLine(), highlightActiveLineGutter(), history(), drawSelection({ cursorBlinkRate: 1250 }), dropCursor(),
      EditorState.allowMultipleSelections.of(true), rectangularSelection(), crosshairCursor(),
      indentOnInput(), bracketMatching(), closeBrackets(), autocompletion({ icons: false }), highlightSelectionMatches(),
      search({ top: true }), syntaxHighlighting(highlight), traceLine,
      EditorState.tabSize.of(4), indentUnit.of(' '.repeat(lang.indent)),
      lang.support ? lang.support() : [],
      keymap.of([...closeBracketsKeymap, ...defaultKeymap, ...searchKeymap, ...historyKeymap, ...foldKeymap, ...completionKeymap, indentWithTab]),
      EditorView.updateListener.of(u => {
        if (u.docChanged) on.change(u.state);
        if (u.selectionSet || u.docChanged) on.cursor(u.state);
      }),
    ],
  });
}

export function createView(parent) { return new EditorView({ parent, state: EditorState.create({ doc: '' }) }); }
export const commands = { openSearchPanel, toggleComment };
export { EditorView };
