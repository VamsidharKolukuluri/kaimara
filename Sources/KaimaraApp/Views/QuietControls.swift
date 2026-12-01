import SwiftUI

// Kaimara's own small controls, used instead of stock segmented pickers,
// checkboxes, pop-ups and bordered fields: faint fills from the theme, the
// accent only for what is on, hairline edges and quick, soft transitions.

/// A segmented choice: plain words or icons on a faint track, the chosen one
/// lifted on a soft pill that glides between options.
struct QuietSegments<Value: Hashable>: View {
    struct Item {
        let value: Value
        var title: String?
        var symbol: String?
        var help: String?
        init(_ value: Value, title: String? = nil, symbol: String? = nil, help: String? = nil) {
            self.value = value; self.title = title; self.symbol = symbol; self.help = help
        }
    }
    let options: [Item]
    @Binding var selection: Value
    @EnvironmentObject var theme: ThemeStore
    @Namespace private var pill
    @State private var hover: Value?

    var body: some View {
        let p = theme.palette
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { item in
                let on = item.value == selection
                HStack(spacing: 5) {
                    if let s = item.symbol { Image(systemName: s).font(.system(size: 10.5, weight: .medium)) }
                    if let t = item.title { Text(t).font(.system(size: 11.5, weight: on ? .medium : .regular)) }
                }
                .foregroundStyle(on ? p.fg : (hover == item.value ? p.fg.opacity(0.8) : p.dim))
                .padding(.horizontal, item.title == nil ? 8 : 10).frame(height: 22)
                .background {
                    if on {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(nsColor: p.background))
                            .shadow(color: .black.opacity(0.10), radius: 1.5, y: 0.5)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(p.hairline.opacity(0.8), lineWidth: 0.5))
                            .matchedGeometryEffect(id: "pill", in: pill)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(Motion.quick) { selection = item.value } }
                .onHover { hover = $0 ? item.value : (hover == item.value ? nil : hover) }
                .help(item.help ?? item.title ?? "")
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(0.05)))
        .fixedSize()
    }
}

/// An on/off chip: an icon and a word, tinted when on.
struct QuietToggleChip: View {
    let title: String
    let symbol: String
    @Binding var isOn: Bool
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 10, weight: .medium))
            Text(title).font(.system(size: 11.5, weight: isOn ? .medium : .regular))
        }
        .foregroundStyle(isOn ? p.tint : (hover ? p.fg.opacity(0.8) : p.dim))
        .padding(.horizontal, 10).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 8).fill(isOn ? p.tint.opacity(0.13) : p.fg.opacity(hover ? 0.06 : 0)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isOn ? p.tint.opacity(0.25) : p.hairline, lineWidth: 0.5))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation(Motion.quick) { isOn.toggle() } }
        .onHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .fixedSize()
    }
}

/// A borderless text field on a faint fill: optional leading icon, a clear
/// button while it has text, an accent edge while focused.
struct QuietField: View {
    let prompt: String
    var symbol: String? = "magnifyingglass"
    @Binding var text: String
    var clearable = true
    var alignment: TextAlignment = .leading
    var onSubmit: () -> Void = {}
    @EnvironmentObject var theme: ThemeStore
    @FocusState private var focused: Bool

    var body: some View {
        let p = theme.palette
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10.5, weight: .medium)).foregroundStyle(p.dim) }
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(p.dim.opacity(0.8)))
                .textFieldStyle(.plain).font(.system(size: 11.5)).foregroundStyle(p.fg)
                .multilineTextAlignment(alignment)
                .focused($focused)
                .onSubmit(onSubmit)
            if clearable && !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)).foregroundStyle(p.dim)
                }
                .buttonStyle(.plain).help("Clear")
            }
        }
        .padding(.horizontal, symbol == nil ? 7 : 9).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 8).fill(p.fg.opacity(focused ? 0.07 : 0.045)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? p.tint.opacity(0.45) : .clear, lineWidth: 1))
        .animation(Motion.quick, value: focused)
    }
}

typealias QuietSearchField = QuietField

/// A quiet button: an icon, a title, or both; a faint fill on hover.
struct QuietButton: View {
    var title: String?
    var symbol: String?
    var help: String?
    let action: () -> Void
    @EnvironmentObject var theme: ThemeStore
    @State private var hover = false

    var body: some View {
        let p = theme.palette
        Button(action: action) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.system(size: 11, weight: .medium)) }
                if let title { Text(title).font(.system(size: 11.5)) }
            }
            .foregroundStyle(hover ? p.fg : p.dim)
            .padding(.horizontal, title == nil ? 6 : 9).frame(minWidth: 26, minHeight: 26)
            .background(RoundedRectangle(cornerRadius: 7).fill(p.fg.opacity(hover ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .animation(Motion.quick, value: hover)
        .help(help ?? title ?? "")
        .fixedSize()
    }
}
