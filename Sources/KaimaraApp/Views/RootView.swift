import SwiftUI

struct RootView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var theme: ThemeStore

    var body: some View {
        let p = theme.palette
        ZStack {
            p.bg.ignoresSafeArea()
            if let ws = app.workspace {
                WorkspaceView(ws: ws)
                    .transition(.opacity)
            } else {
                WelcomeView()
                    .transition(.opacity)
            }
            if app.showPalette {
                CommandPalette()
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                    .zIndex(10)
            }
        }
        .animation(Motion.quick, value: app.showPalette)
        .animation(Motion.fade, value: p.theme.id)
        .preferredColorScheme(p.theme.appearance == .dark ? .dark : .light)
        .tint(p.tint)
        .foregroundStyle(p.fg)
    }
}

/// Calm empty state: the signpost mark, recent folders, keyboard hints.
struct WelcomeView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hovered: URL?

    var body: some View {
        let p = theme.palette
        VStack(spacing: 28) {
            Spacer()
            KaimaraMark(palette: p).frame(width: 64, height: 64)
            VStack(spacing: 6) {
                Text("Kaimara").font(.system(size: 26, weight: .light))
                Text("A quiet editor with git and an agent that leaves checkpoints.")
                    .font(.system(size: 13)).foregroundStyle(p.dim)
            }
            Button { app.chooseFolder() } label: {
                Text("Open Folder…").font(.system(size: 13, weight: .medium))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(p.tint.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)

            if !app.recentFolders.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recent").font(.system(size: 11, weight: .medium)).foregroundStyle(p.dim).padding(.leading, 10)
                    ForEach(app.recentFolders.prefix(5), id: \.self) { url in
                        Button { app.open(folder: url) } label: {
                            HStack {
                                Text(url.lastPathComponent).font(.system(size: 13))
                                Spacer(minLength: 16)
                                Text((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                                    .font(.system(size: 11)).foregroundStyle(p.dim).lineLimit(1).truncationMode(.middle)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(hovered == url ? p.fg.opacity(0.06) : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovered = $0 ? url : (hovered == url ? nil : hovered) }
                    }
                }
                .frame(width: 380)
            }
            Spacer()
            HStack(spacing: 18) {
                KeyHint(keys: "⌘O", label: "open folder")
                KeyHint(keys: "⌘K", label: "everything else")
            }
            .padding(.bottom, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct KeyHint: View {
    @EnvironmentObject var theme: ThemeStore
    let keys: String
    let label: String
    var body: some View {
        HStack(spacing: 6) {
            Text(keys).font(.system(size: 11, weight: .medium, design: .rounded))
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).stroke(theme.palette.hairline))
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(theme.palette.dim)
    }
}

/// The app mark: the K of the wordmark, a heavy slab letter, drawn, not an
/// image asset. The same shapes as `Scripts/make-brand.py` and the app icon.
struct KaimaraMark: View {
    let palette: Palette
    var body: some View {
        Canvas { ctx, size in
            // The letter is 114 by 100; centred and scaled to fit.
            let scale = min(size.width / 114, size.height / 100) * 0.9
            let origin = CGPoint(x: (size.width - 114 * scale) / 2, y: (size.height - 100 * scale) / 2)
            var path = Path()
            for shape in KaimaraMark.k {
                path.addLines(shape.map { CGPoint(x: origin.x + $0.0 * scale, y: origin.y + $0.1 * scale) })
                path.closeSubpath()
            }
            let color = Color(nsColor: palette.accent)
            ctx.fill(path, with: .color(color))
            ctx.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.6 * scale, lineJoin: .round))
        }
    }

    /// The K as four-cornered pieces, on a 100-unit cap height, y down: stem,
    /// its two slabs, the arm and its slab, the leg and its slab.
    static let k: [[(CGFloat, CGFloat)]] = [
        [(10, 0), (42, 0), (42, 100), (10, 100)],
        [(0, 0), (52, 0), (52, 17), (0, 17)], [(0, 83), (52, 83), (52, 100), (0, 100)],
        [(36, 60), (74, 15), (93, 15), (38, 80)],
        [(64, 0), (103, 0), (103, 17), (64, 17)],
        [(53, 63), (71, 40), (108, 83), (76, 83)],
        [(67, 83), (114, 83), (114, 100), (67, 100)],
    ]
}
