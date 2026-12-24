import AppKit
import SwiftUI

/// 列表行的模型与动作，供视图与键盘导航共用，保证键鼠操作同一份数据。
@MainActor
struct WheelFlyoutModel {
    struct Row {
        let label: String
        var help: String?
        var symbol = "circle"
        var isLink = false
        var path: String?
        var detail: String?
        var link: URL?
        var project: WheelProject?
        var action: (() -> Void)? = nil
    }

    static func rows(module: WheelModule, wheel: ProjectWheelController, preferences: WheelPreferences) -> [Row] {
        switch module {
        case .projects:
            guard !wheel.visibleEntries.isEmpty else {
                return [Row(label: L10n.t("Choose quick projects"), symbol: "folder.badge.plus") {
                    wheel.openPage(.wheel, section: .projects)
                }]
            }
            let projects = Array(wheel.visibleEntries)
            return projects.map { entry in
                Row(label: entry.name, help: entry.id, symbol: "folder", path: entry.id,
                    detail: WheelFlyout.projectDetail(entry, among: projects), project: entry) {
                    wheel.open(entry)
                }
            }
        case .websites where !preferences.websites.isEmpty:
            return preferences.websites.map { url in
                Row(label: preferences.websiteLabel(url), help: url.absoluteString, symbol: "globe", isLink: true, link: url) {
                    wheel.openWebsite(url)
                }
            }
        case .clipboard where !preferences.clipSnapshot.isEmpty:
            return preferences.clipSnapshot.map { text in
                let preview = WheelFlyout.clipPreview(text)
                return Row(label: preview.label, symbol: preview.symbol, isLink: preview.isLink) {
                    wheel.restoreClip(text)
                }
            }
        case .chat:
            return []
        case .clipboard where preferences.recording:
            return [Row(label: L10n.t("Copy text to see it here"))]
        case .clipboard:
            return [Row(label: L10n.t("Enable clipboard history…"), symbol: "clipboard") { wheel.openPage(.wheel, section: .clipboard) }]
        case .websites:
            return [Row(label: L10n.t("Add website"), symbol: "plus") { wheel.openPage(.wheel, section: .websites) }]
        }
    }

    static func popupSize(module: WheelModule, rows values: [Row], rowHeight: CGFloat, showsHandle: Bool) -> CGSize {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let caption = NSFont.preferredFont(forTextStyle: .caption1)
        let handle: CGFloat = showsHandle ? 18 : 0
        let width = values.map { row -> CGFloat in
            let detail = row.detail.map { ($0 as NSString).size(withAttributes: [.font: caption]).width + 10 } ?? 0
            let icon: CGFloat = row.path == nil && row.action != nil ? 22 : 0
            return (row.label as NSString).size(withAttributes: [.font: font]).width + detail + icon + handle
        }.max() ?? 0
        let titleWidth = (module.title as NSString).size(withAttributes: [.font: caption]).width + 22
        return CGSize(width: min(ceil(max(width, titleWidth)) + 26, module == .websites ? 190 : 264),
                      height: CGFloat(values.count) * rowHeight + 32)
    }
}

struct WheelFlyout: View {
    @ObservedObject var wheel: ProjectWheelController
    @ObservedObject var preferences: WheelPreferences
    let module: WheelModule
    @State private var hovered: Int?
    @State private var dragID = UUID().uuidString
    @State private var dropTarget: Int?
    @ObservedObject private var settings = SettingsStore.shared
    @ReducedMotion private var reduceMotion
    private var rowHeight: CGFloat { wheel.rowHeight() }

    private var rows: [WheelFlyoutModel.Row] {
        WheelFlyoutModel.rows(module: module, wheel: wheel, preferences: preferences)
    }

    static func projectDetail(_ entry: WheelProject, among projects: [WheelProject]) -> String? {
        let matches = projects.filter { $0.name == entry.name && $0.id != entry.id }
        guard !matches.isEmpty else { return nil }
        let parent = (entry.id as NSString).deletingLastPathComponent
        let others = matches.map { ($0.id as NSString).deletingLastPathComponent }
        let parts = (parent as NSString).pathComponents
        for count in parts.indices.map({ $0 + 1 }) where !others.contains(where: {
            ($0 as NSString).pathComponents.suffix(count).elementsEqual(parts.suffix(count))
        }) {
            return NSString.path(withComponents: Array(parts.suffix(count)))
        }
        return entry.id
    }

    struct ClipPreview {
        let label: String
        let symbol: String
        var isLink: Bool { symbol == "link" }
    }

    static func clipPreview(_ text: String) -> ClipPreview {
        // Limit the amount of text parsed on the UI thread. Restoration uses the original string.
        let sample = String(text.prefix(4097))
        let trimmed = sample.trimmingCharacters(in: .whitespacesAndNewlines)
        let scheme = trimmed.prefix(while: { $0 != ":" }).lowercased()
        if ["http", "https"].contains(scheme), !trimmed.contains(where: \.isWhitespace),
           var url = URLComponents(string: trimmed), let host = url.host, !host.isEmpty {
            url.user = nil
            url.password = nil
            if let address = url.string, let scheme = address.range(of: "://") {
                return ClipPreview(label: String(address[scheme.upperBound...]), symbol: "link")
            }
        }
        let label = trimmed.prefix(180).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if trimmed.isEmpty { return ClipPreview(label: L10n.t("Whitespace"), symbol: "doc.on.doc") }
        if sample.count <= 4096, trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
           (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) != nil {
            return ClipPreview(label: label, symbol: "curlybraces")
        }
        if trimmed.contains(where: \.isNewline) {
            let first = String(trimmed.prefix(while: { !$0.isNewline }).prefix(180))
            let code = ["{", "}", ";", "=>", "func ", "def ", "import ", "let ", "const ", "```", "#!/"].contains { trimmed.contains($0) }
            if code { return ClipPreview(label: first, symbol: "chevron.left.forwardslash.chevron.right") }
        } else if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") {
            return ClipPreview(label: (trimmed as NSString).lastPathComponent, symbol: "folder")
        } else if trimmed.allSatisfy(\.isNumber) {
            return ClipPreview(label: trimmed, symbol: "number")
        }
        return ClipPreview(label: label, symbol: "doc.on.doc")
    }

    var popupSize: CGSize {
        WheelFlyoutModel.popupSize(module: module, rows: rows, rowHeight: rowHeight, showsHandle: wheel.pinned)
    }

    private func popupSize(for values: [WheelFlyoutModel.Row]) -> CGSize {
        WheelFlyoutModel.popupSize(module: module, rows: values, rowHeight: rowHeight, showsHandle: wheel.pinned)
    }

    var body: some View {
        let values = rows
        let size = popupSize(for: values)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: module.symbol).accessibilityHidden(true)
                Text(module.title)
            }
            .font(T.section).foregroundStyle(T.muted)
            .padding(.horizontal, 8).frame(height: 23, alignment: .leading)
            Hairline().frame(height: 1)
            ForEach(values.indices, id: \.self) { index in
                let row = values[index]
                rowButton(index, row)
                    .overlay(alignment: .top) {
                        if dropTarget == index {
                            Rectangle().fill(T.accent).frame(height: 2)
                        }
                    }
                    .contextMenu { contextMenu(for: row) }
            }
        }.padding(4).font(T.seg).foregroundStyle(T.fg)
        .frame(width: size.width, height: size.height)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(T.card))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(T.line, lineWidth: 0.5))
        .fixedSize().onHover { inside in
            wheel.pointerInFlyout = inside
            wheel.track(inside)
        }
        .onChange(of: size) { _, _ in DispatchQueue.main.async { wheel.positionFlyout() } }
    }

    @ViewBuilder private func contextMenu(for row: WheelFlyoutModel.Row) -> some View {
        if let entry = row.project, let path = row.path {
            Button(L10n.t("Open")) { wheel.open(entry) }
            Divider()
            Button("Visual Studio Code") { wheel.open(entry, bundleID: "com.microsoft.VSCode") }
                .disabled(wheel.opener.applicationURL("com.microsoft.VSCode") == nil)
            Button("Cursor") { wheel.open(entry, bundleID: "com.todesktop.230313mzl4w4u92") }
                .disabled(wheel.opener.applicationURL("com.todesktop.230313mzl4w4u92") == nil)
            Button("Finder") { wheel.open(entry, bundleID: "com.apple.finder") }
            Button("Terminal") { wheel.open(entry, bundleID: "com.apple.Terminal") }
            Divider()
            Button(L10n.t("Copy path")) { wheel.copy(path) }
            Button(L10n.t("Remove from quick list"), role: .destructive) { wheel.removeQuickProject(entry) }
        } else if let link = row.link {
            Button(L10n.t("Copy link")) { wheel.copy(link.absoluteString) }
        }
    }

    private func dragToken(_ index: Int) -> String {
        "\(dragID):\(module.rawValue):\(index)"
    }

    private func drop(_ items: [String], onto target: Int) -> Bool {
        dropTarget = nil
        guard wheel.pinned, let token = items.first else { return false }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, String(parts[0]) == dragID, let tokenModule = WheelModule(rawValue: String(parts[1])),
              tokenModule == module, let source = Int(parts[2]), source != target else { return false }
        wheel.moveEntry(module: module, from: source, to: target)
        return true
    }

    @ViewBuilder private func rowButton(_ index: Int, _ row: WheelFlyoutModel.Row) -> some View {
        let highlighted = wheel.keyboardRow ?? wheel.pointerRow ?? hovered
        if let action = row.action {
            HStack(spacing: 4) {
                if wheel.pinned, row.link != nil || row.project != nil {
                    Image(systemName: "line.3.horizontal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(T.muted)
                        .frame(width: 14, height: rowHeight)
                        .contentShape(Rectangle())
                        .pointerCursor(.openHand)
                        .accessibilityLabel(L10n.t("Drag to reorder"))
                        .draggable(dragToken(index)) {
                            Text(verbatim: row.label).font(T.seg).padding(.horizontal, 6)
                        }
                }
                Button {
                    wheel.keyboardRow = nil
                    action()
                } label: {
                    HStack(spacing: 8) {
                        if row.path == nil {
                            WheelRowIcon(symbol: row.symbol, website: row.link)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(highlighted == index ? T.accent : T.muted)
                                .frame(width: 14, height: 14)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: row.label)
                            .lineLimit(1)
                            .truncationMode(row.isLink ? .middle : .tail)
                            .foregroundStyle(highlighted == index ? T.accent : T.fg)
                        if let detail = row.detail {
                            Text(verbatim: detail).font(T.micro).lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                                .foregroundStyle(highlighted == index ? T.accent : T.muted)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: rowHeight)
                    .contentShape(Rectangle())
                }
                .buttonStyle(WheelRowStyle(highlighted: highlighted == index, reduceMotion: reduceMotion))
                .help(row.help ?? row.label)
                .onHover { inside in
                    guard inside else { if hovered == index { hovered = nil }; return }
                    wheel.keyboardRow = nil
                    wheel.pointerRow = nil
                    hovered = index
                }
            }
            .dropDestination(for: String.self) { items, _ in drop(items, onto: index) } isTargeted: { targeted in
                dropTarget = targeted ? index : nil
            }
        } else {
            Text(verbatim: row.label).font(T.small).foregroundStyle(T.muted).padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading).frame(height: rowHeight)
        }
    }
}

private struct WheelRowStyle: ButtonStyle {
    let highlighted: Bool
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(configuration.isPressed ? T.accent.opacity(0.2) : (highlighted ? T.accentSoft : .clear))
            }
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.98 : (highlighted ? 1.02 : 1)))
            .animation(reduceMotion ? nil : InteractionMotion.hover, value: highlighted)
    }
}

private struct WheelRowIcon: View {
    let symbol: String
    let website: URL?
    @State private var cached: NSImage?

    var body: some View {
        Group {
            if let cached { Image(nsImage: cached).resizable().scaledToFit() }
            else { Image(systemName: symbol) }
        }.task(id: website) {
            cached = nil
            // Consult only this app's existing cache. Never contact a site on hover.
            guard let website, let icon = URL(string: "/favicon.ico", relativeTo: website)?.absoluteURL,
                  let response = URLCache.shared.cachedResponse(for: URLRequest(url: icon)),
                  response.data.count <= 256 * 1024 else { return }
            cached = NSImage(data: response.data)
        }
    }
}
