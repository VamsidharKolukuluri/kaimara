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

/// Calm empty state: a small cairn, recent folders, keyboard hints.
struct WelcomeView: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var theme: ThemeStore
    @State private var hovered: URL?

    var body: some View {
        let p = theme.palette
        VStack(spacing: 28) {
            Spacer()
            CairnMark(palette: p).frame(width: 64, height: 64)
            VStack(spacing: 6) {
                Text("Cairn").font(.system(size: 26, weight: .light))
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

/// The app mark: three stacked stones, drawn, not an image asset.
struct CairnMark: View {
    let palette: Palette
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let stones: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (0.18, 0.66, 0.64, 0.24), (0.27, 0.42, 0.46, 0.22), (0.36, 0.22, 0.28, 0.19),
            ]
            for (i, s) in stones.enumerated() {
                let rect = CGRect(x: s.0 * w, y: s.1 * h, width: s.2 * w, height: s.3 * h)
                let color = Color(nsColor: palette.accent).opacity(1 - Double(i) * 0.22)
                ctx.fill(Path(ellipseIn: rect), with: .color(color))
            }
        }
    }
}
