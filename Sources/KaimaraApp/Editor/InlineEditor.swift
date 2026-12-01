import Agent
import AppKit
import Providers
import QuartzCore
import SwiftUI

/// State the inline bar shows. Owned by `InlineEditor`.
@MainActor
final class InlineEditModel: ObservableObject {
    enum Phase: Equatable { case prompting, streaming, reviewing, failed(String) }
    @Published var phase: Phase = .prompting
    @Published var instruction = ""
    @Published var lastInstruction = ""
    @Published var added = 0
    @Published var removed = 0
    @Published var focusToken = 0
    let providerLabel: String
    /// The target is an empty line: the model writes new code there.
    let isInsert: Bool

    var onSubmit: () -> Void = {}
    var onAccept: () -> Void = {}
    var onEscape: () -> Void = {}

    init(providerLabel: String, isInsert: Bool) {
        self.providerLabel = providerLabel
        self.isInsert = isInsert
    }
}

/// One inline edit (⌘I) in one editor: a prompt bar above the target lines,
/// the reply streamed into the buffer as a line diff, then accept or reject.
///
/// While the diff is shown the buffer holds removed and added lines together,
/// so the editor is read-only and saving waits; rejecting restores the exact
/// original text, accepting replaces it with the proposal as one undo step.
@MainActor
final class InlineEditor {
    struct Setup {
        let providerName: String
        let model: String
        let makeProvider: () throws -> ChatProvider
        let path: String
        let language: String
    }

    unowned let controller: EditorController
    let model: InlineEditModel
    private let setup: Setup
    /// The buffer range the edit currently occupies.
    private var region: NSRange
    private let original: String
    /// What the reply's trailing newline is matched against ("\n" for an empty target).
    private let reference: String
    private let context: InlineEdit.Context
    private let savedSelection: NSRange
    private var rounds: [InlineEdit.Round] = []
    private var proposal: String?
    private var task: Task<Void, Never>?
    private var ranges: [(InlineEdit.LineKind, NSRange)] = []
    private var host: NSHostingView<InlineBar>?

    init(controller: EditorController, setup: Setup) {
        self.controller = controller
        self.setup = setup
        let tv = controller.textView
        let ns = tv.string as NSString
        savedSelection = tv.selectedRange()
        region = InlineEdit.targetRange(in: ns, selection: savedSelection)
        original = ns.substring(with: region)
        reference = original.isEmpty ? "\n" : original
        context = InlineEdit.context(text: ns, target: region, path: setup.path, language: setup.language)
        let model = ["default", "demo", ""].contains(setup.model) ? setup.providerName : "\(setup.providerName) · \(setup.model)"
        self.model = InlineEditModel(providerLabel: model,
                                     isInsert: original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        self.model.onSubmit = { [weak self] in self?.submit() }
        self.model.onAccept = { [weak self] in self?.accept() }
        self.model.onEscape = { [weak self] in self?.escape() }
    }

    var isStreaming: Bool { model.phase == .streaming }

    func begin() {
        let tv = controller.textView
        tv.isEditable = false
        tv.setSelectedRange(NSRange(location: region.location, length: 0))
        let bar = NSHostingView(rootView: InlineBar(model: model, palette: controller.currentPalette))
        bar.wantsLayer = true
        controller.scrollView.addSubview(bar)
        host = bar
        if !Motion.reduce {
            bar.alphaValue = 0
            NSAnimationContext.runAnimationGroup { $0.duration = 0.14; bar.animator().alphaValue = 1 }
        }
        tv.overlay.setLineVisible(false)
        controller.agentChanges.render()   // hides the agent's marks during the edit
        setGap(true)
        decorate()
        positionBar()
    }

    /// Height of the bar and of the gap opened above the edited lines for it.
    static let barHeight: CGFloat = 40
    static let gap: CGFloat = barHeight + 14
    private var gapRange: NSRange?

    /// Opens (or closes) space above the first edited line, so the bar sits
    /// between lines instead of covering code. Paragraph spacing is a layout
    /// attribute only: the text and the undo history are untouched.
    private func setGap(_ on: Bool) {
        guard let storage = controller.textView.textStorage else { return }
        if let old = gapRange, NSMaxRange(old) <= storage.length {
            storage.addAttribute(.paragraphStyle, value: controller.paragraphStyle, range: old)
        }
        gapRange = nil
        guard on else { return }
        let ns = storage.string as NSString
        let para = ns.paragraphRange(for: NSRange(location: min(region.location, ns.length), length: 0))
        guard para.length > 0 else { return }
        let style = controller.paragraphStyle.mutableCopy() as! NSMutableParagraphStyle
        style.paragraphSpacingBefore = Self.gap
        storage.addAttribute(.paragraphStyle, value: style, range: para)
        gapRange = para
    }

    func focus() { model.focusToken += 1 }

    // MARK: Requests

    private func submit() {
        let instruction = model.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !instruction.isEmpty, !isStreaming else { return }
        let provider: ChatProvider
        do { provider = try setup.makeProvider() } catch {
            model.phase = .failed(Self.describe(error)); return
        }
        let request = InlineEdit.request(model: setup.model, context: context, rounds: rounds, instruction: instruction)
        model.lastInstruction = instruction
        model.instruction = ""
        model.phase = .streaming
        show(InlineEdit.streaming(old: original, partial: ""))
        task = Task { [weak self] in
            var reply = ""
            var lastShown = 0.0
            do {
                for try await event in provider.stream(request) {
                    guard case .textDelta(let t) = event else { continue }
                    reply += t
                    // At most ~30 buffer updates a second.
                    let now = CACurrentMediaTime()
                    if now - lastShown > 0.033 {
                        lastShown = now
                        self?.showPartial(reply)
                    }
                }
                try Task.checkCancellation()
                self?.finish(reply: reply, instruction: instruction)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.fail(error)
            }
        }
    }

    private func showPartial(_ reply: String) {
        guard isStreaming else { return }
        show(InlineEdit.streaming(old: original, partial: InlineEdit.clean(reply, original: reference, final: false)))
        // Follow the newest line, gently.
        if let last = ranges.last, last.0 == .added {
            controller.textView.scrollRangeToVisible(NSRange(location: NSMaxRange(last.1), length: 0))
        }
    }

    private func finish(reply: String, instruction: String) {
        let text = InlineEdit.clean(reply, original: reference)
        if text.isEmpty && original.isEmpty {
            fail(ProviderError.invalidResponse("the model replied with nothing"))
            return
        }
        proposal = text
        rounds.append(.init(instruction: instruction, result: text))
        let segments = InlineEdit.diff(old: original, new: text)
        show(segments)
        let s = InlineEdit.stats(segments)
        model.added = s.added
        model.removed = s.removed
        model.phase = .reviewing
        positionBar()
    }

    private func fail(_ error: Error) {
        show(original.isEmpty ? [] : [.init(.same, InlineEdit.lines(original))])
        proposal = nil
        model.phase = .failed(Self.describe(error))
        model.instruction = model.lastInstruction
        positionBar()
    }

    static func describe(_ error: Error) -> String {
        if let e = error as? LocalizedError, let d = e.errorDescription { return d }
        return "\(error)"
    }

    // MARK: Accept / reject

    private func escape() {
        task?.cancel()
        task = nil
        reject()
    }

    func accept() {
        guard model.phase == .reviewing, let proposal else { return }
        let tv = controller.textView
        replaceRegion(with: original)
        tv.isEditable = true
        let range = region
        if tv.shouldChangeText(in: range, replacementString: proposal) {
            tv.textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: proposal, attributes: controller.baseAttributes))
            tv.didChangeText()
            controller.undo.setActionName("Inline Edit")
        }
        let newRange = NSRange(location: range.location, length: (proposal as NSString).length)
        end()
        tv.setSelectedRange(NSRange(location: NSMaxRange(newRange), length: 0))
        controller.flash(range: newRange)
    }

    func reject() {
        task?.cancel()
        task = nil
        replaceRegion(with: original)
        end()
        controller.textView.setSelectedRange(savedSelection)
    }

    private func end() {
        let tv = controller.textView
        tv.isEditable = true
        ranges = []
        setGap(false)
        tv.overlay.setBands([], group: "inline")
        tv.overlay.setLineVisible(true)
        if let host {
            if Motion.reduce { host.removeFromSuperview() } else {
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; host.animator().alphaValue = 0 },
                                                     completionHandler: { host.removeFromSuperview() })
            }
        }
        host = nil
        controller.inline = nil
        controller.agentChanges.render()
        controller.highlightVisible(force: true)
        controller.focus()
    }

    // MARK: Buffer and decorations

    private func show(_ segments: [InlineEdit.Segment]) {
        let d = InlineEdit.display(segments, trailingNewline: reference.hasSuffix("\n") && !(original.isEmpty && segments.isEmpty))
        replaceRegion(with: d.text)
        ranges = d.ranges.map { ($0.0, NSRange(location: region.location + $0.1.location, length: $0.1.length)) }
        decorate()
    }

    /// Changes the buffer without undo registration (temporary diff text).
    private func replaceRegion(with s: String) {
        let tv = controller.textView
        guard let storage = tv.textStorage else { return }
        let len = (s as NSString).length
        if region.length == len, (storage.string as NSString).substring(with: region) == s { return }
        controller.undo.disableUndoRegistration()
        storage.beginEditing()
        storage.replaceCharacters(in: region, with: NSAttributedString(string: s, attributes: controller.baseAttributes))
        storage.endEditing()
        controller.undo.enableUndoRegistration()
        region.length = len
        gapRange = nil
        tv.didChangeText()
        if host != nil { setGap(true) }
    }

    /// Washes behind changed lines (above the text, low alpha) and a thin
    /// marker at the left edge; while prompting, a soft accent wash on the target.
    func decorate() {
        let p = controller.currentPalette
        var bands: [(NSRect, NSColor)] = []
        func add(_ range: NSRange, _ color: NSColor, wash: CGFloat) {
            for r in controller.lineRects(range) {
                bands.append((r, color.withAlphaComponent(wash)))
                bands.append((NSRect(x: 0, y: r.minY, width: 2, height: r.height), color.withAlphaComponent(0.85)))
            }
        }
        if model.phase == .prompting || (model.phase != .streaming && ranges.isEmpty) {
            if region.length > 0 { add(region, p.accent, wash: 0.08) }
        } else {
            for (kind, r) in ranges {
                switch kind {
                case .added: add(r, p.diffAdded, wash: 0.14)
                case .removed: add(r, p.diffRemoved, wash: 0.12)
                case .same: break
                }
            }
        }
        controller.textView.overlay.setBands(bands, group: "inline")
        decorateText()
    }

    /// Removed lines read as removed: dimmed text. Re-applied after every highlight pass.
    func decorateText() {
        guard let tlm = controller.textView.textLayoutManager else { return }
        let dim = controller.currentPalette.secondaryText.withAlphaComponent(0.75)
        for (kind, r) in ranges where kind == .removed {
            if let tr = controller.textRange(r) { tlm.setRenderingAttributes([.foregroundColor: dim], for: tr) }
        }
    }

    /// Above the target's first line, or below its last when there is no room; kept inside the viewport.
    func positionBar() {
        guard let host else { return }
        let tv = controller.textView
        let visible = tv.visibleRect
        let x = tv.textContainerOrigin.x + 4
        let width = min(620, max(260, visible.width - x - 28))
        let height = Self.barHeight
        let lines = controller.lineRects(region.length > 0 ? region : NSRange(location: region.location, length: 0))
        let first = lines.first ?? controller.caretLineRect(at: region.location)
        let last = lines.last ?? first
        var y = gapRange != nil ? first.minY - Self.gap + 6 : first.minY - height - 6
        if gapRange == nil, y < visible.minY + 4 { y = last.maxY + 6 }
        y = min(max(y, visible.minY + 4), visible.maxY - height - 4)
        let rect = NSRect(x: x, y: y, width: width, height: height)
        host.frame = controller.scrollView.convert(rect, from: tv).integral
    }

    /// After a resize the lines may wrap differently.
    func relayout() {
        decorate()
        positionBar()
    }
}

/// The floating prompt / review bar.
struct InlineBar: View {
    @ObservedObject var model: InlineEditModel
    let palette: Palette
    @FocusState private var focused: Bool
    @State private var pulse = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkle")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.tint)
                .opacity(model.phase == .streaming && pulse ? 0.35 : 1)
                .animation(model.phase == .streaming && !Motion.reduce
                           ? .easeInOut(duration: 0.7).repeatForever(autoreverses: true) : .default, value: pulse)
            TextField(placeholder, text: $model.instruction)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(palette.fg)
                .focused($focused)
                .onSubmit { model.onSubmit() }
            trailing
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(nsColor: palette.panel)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(palette.hairline, lineWidth: 1))
        .onAppear { DispatchQueue.main.async { focused = true } }
        .onChange(of: model.focusToken) { _, _ in focused = true }
        .onChange(of: model.phase) { _, phase in
            pulse = phase == .streaming
            if phase != .streaming { focused = true }
        }
    }

    private var placeholder: String {
        switch model.phase {
        case .prompting: model.isInsert ? "Describe the code to write…" : "Describe the change…"
        case .streaming: model.lastInstruction
        case .reviewing: "Ask for a change, or accept"
        case .failed: "Try again…"
        }
    }

    @ViewBuilder private var trailing: some View {
        HStack(spacing: 8) {
            switch model.phase {
            case .prompting:
                Text(model.providerLabel).foregroundStyle(palette.dim).lineLimit(1)
                hint("⏎")
            case .streaming:
                Text("Writing…").foregroundStyle(palette.dim)
            case .reviewing:
                if model.added + model.removed == 0 {
                    Text("No changes").foregroundStyle(palette.dim)
                } else {
                    Text("+\(model.added)").foregroundStyle(Color(nsColor: palette.lane(3)))
                    Text("−\(model.removed)").foregroundStyle(Color(nsColor: palette.lane(4)))
                }
                Button(action: model.onAccept) {
                    HStack(spacing: 4) { Text("Accept"); Text("⌘⏎").opacity(0.7) }
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(palette.tint.opacity(0.18)))
                        .foregroundStyle(palette.fg)
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
            case .failed(let message):
                Text(message).foregroundStyle(Color(nsColor: palette.diffRemoved)).lineLimit(1).truncationMode(.tail)
            }
            Button(action: model.onEscape) {
                HStack(spacing: 4) {
                    Text(model.phase == .streaming ? "Stop" : model.phase == .reviewing ? "Reject" : "Cancel")
                    Text("esc").opacity(0.7)
                }
                .foregroundStyle(palette.dim)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)
        }
        .font(.system(size: 11.5))
        .monospacedDigit()
        .fixedSize()
    }

    private func hint(_ s: String) -> some View {
        Text(s).font(.system(size: 10.5, weight: .medium)).foregroundStyle(palette.dim)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).stroke(palette.hairline))
    }
}
