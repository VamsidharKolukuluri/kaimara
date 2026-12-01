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

/// The app mark: a kaimara, the signpost at a crossroads. A post with two
/// boards pointing opposite ways, drawn, not an image asset.
struct KaimaraMark: View {
    let palette: Palette
    var body: some View {
        Canvas { ctx, size in
            let w = size.width, h = size.height
            let accent = Color(nsColor: palette.accent)
            for shape in KaimaraMark.shapes {
                ctx.fill(shape.path(in: CGRect(x: 0, y: 0, width: w, height: h)), with: .color(accent.opacity(shape.opacity)))
            }
        }
    }

    /// One part of the mark, in unit coordinates (y down), shared with the icon's proportions.
    struct Shape {
        let opacity: Double
        let build: (CGFloat, CGFloat) -> Path
        func path(in r: CGRect) -> Path { build(r.width, r.height) }
    }

    static let shapes: [Shape] = [
        // The post.
        Shape(opacity: 0.55) { w, h in Path(roundedRect: CGRect(x: 0.465 * w, y: 0.14 * h, width: 0.07 * w, height: 0.74 * h), cornerRadius: 0.035 * w) },
        // The upper board, pointing right.
        Shape(opacity: 1) { w, h in board(x: 0.30, y: 0.22, width: 0.50, height: 0.17, pointsRight: true, w: w, h: h) },
        // The lower board, pointing left.
        Shape(opacity: 0.78) { w, h in board(x: 0.20, y: 0.46, width: 0.46, height: 0.16, pointsRight: false, w: w, h: h) },
        // The ground.
        Shape(opacity: 0.4) { w, h in Path(ellipseIn: CGRect(x: 0.34 * w, y: 0.84 * h, width: 0.32 * w, height: 0.07 * h)) },
    ]

    /// A board with one pointed end, corners softened.
    static func board(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, pointsRight: Bool, w: CGFloat, h: CGFloat) -> Path {
        let r = CGRect(x: x * w, y: y * h, width: width * w, height: height * h)
        let tip = r.height * 0.55
        var p = Path()
        if pointsRight {
            p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - tip, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX - tip, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        } else {
            p.move(to: CGPoint(x: r.maxX, y: r.minY)); p.addLine(to: CGPoint(x: r.minX + tip, y: r.minY))
            p.addLine(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.minX + tip, y: r.maxY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
        }
        p.closeSubpath()
        return p.strokedPath(StrokeStyle(lineWidth: r.height * 0.18, lineJoin: .round)).union(p)
    }
}
