import SwiftUI
import AppKit
import Carbon.HIToolbox
import CryptoKit
import ServiceManagement

// MARK: - Helpers

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

func sha256(_ d: Data) -> String {
    SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
}

private let relFormatter: RelativeDateTimeFormatter = {
    let f = RelativeDateTimeFormatter()
    f.unitsStyle = .abbreviated
    return f
}()

func relativeTime(_ d: Date) -> String {
    if Date().timeIntervalSince(d) < 10 { return "just now" }
    return relFormatter.localizedString(for: d, relativeTo: Date())
}

enum AppIcons {
    static var cache: [String: NSImage] = [:]
    static func icon(_ bundleID: String?) -> NSImage? {
        guard let id = bundleID else { return nil }
        if let c = cache[id] { return c }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return nil }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        cache[id] = img
        return img
    }
}

// MARK: - Model

struct ClipItem: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case text, image, files }
    var id = UUID()
    var kind: Kind
    var text: String?
    var imageFile: String?
    var paths: [String]?
    var key: String
    var date = Date()
    var pinned = false
    var app: String?
    var appBundle: String?
    var width: Int?
    var height: Int?
}

extension ClipItem {
    var symbol: String {
        switch kind {
        case .text: return "text.alignleft"
        case .image: return "photo"
        case .files: return "doc"
        }
    }
    var kindLabel: String {
        switch kind {
        case .text: return "Text"
        case .image: return "Image"
        case .files: return "Files"
        }
    }
    var title: String {
        switch kind {
        case .text:
            let line = (text ?? "")
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? ""
            return String(line.prefix(90))
        case .image:
            if let w = width, let h = height { return "Image · \(w)×\(h)" }
            return "Image"
        case .files:
            let names = (paths ?? []).map { ($0 as NSString).lastPathComponent }
            if names.count > 1 { return "\(names[0]) +\(names.count - 1) more" }
            return names.first ?? "File"
        }
    }
    var subtitle: String {
        [app, relativeTime(date)].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Store (history + persistence)

final class ClipStore: ObservableObject {
    @Published var items: [ClipItem] = []
    let maxItems = 200
    let dir: URL
    private let thumbCache = NSCache<NSString, NSImage>()
    private var indexURL: URL { dir.appendingPathComponent("history.json") }

    init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let newDir = base.appendingPathComponent("ClipMan", isDirectory: true)
        let oldDir = base.appendingPathComponent("ClipHistory", isDirectory: true)
        let fm = FileManager.default
        if !fm.fileExists(atPath: newDir.path), fm.fileExists(atPath: oldDir.path) {
            try? fm.moveItem(at: oldDir, to: newDir)   // keep history from the old app name
        }
        dir = newDir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: indexURL),
           let arr = try? JSONDecoder().decode([ClipItem].self, from: d) {
            items = arr
        }
    }

    func save() {
        if let d = try? JSONEncoder().encode(items) { try? d.write(to: indexURL) }
    }

    func imageURL(_ name: String) -> URL { dir.appendingPathComponent(name) }

    func thumb(_ name: String) -> NSImage? {
        if let c = thumbCache.object(forKey: name as NSString) { return c }
        guard let img = NSImage(contentsOf: imageURL(name)) else { return nil }
        thumbCache.setObject(img, forKey: name as NSString)
        return img
    }

    private func deleteFile(_ item: ClipItem) {
        if item.kind == .image, let f = item.imageFile {
            try? FileManager.default.removeItem(at: imageURL(f))
            thumbCache.removeObject(forKey: f as NSString)
        }
    }

    func add(_ new: ClipItem) {
        var item = new
        if let idx = items.firstIndex(where: { $0.key == item.key }) {
            item.pinned = items[idx].pinned
            items.remove(at: idx)
        }
        items.insert(item, at: 0)
        trim()
        save()
    }

    private func trim() {
        var count = 0
        var kept: [ClipItem] = []
        for it in items {
            if it.pinned { kept.append(it) }
            else {
                count += 1
                if count <= maxItems { kept.append(it) } else { deleteFile(it) }
            }
        }
        items = kept
    }

    func remove(_ id: UUID) {
        if let it = items.first(where: { $0.id == id }) { deleteFile(it) }
        items.removeAll { $0.id == id }
        save()
    }

    func togglePin(_ id: UUID) {
        if let i = items.firstIndex(where: { $0.id == id }) {
            items[i].pinned.toggle()
            save()
        }
    }

    func clearUnpinned() {
        for it in items where !it.pinned { deleteFile(it) }
        items.removeAll { !$0.pinned }
        save()
    }
}

// MARK: - Pasteboard monitor

final class ClipMonitor {
    let store: ClipStore
    var last = NSPasteboard.general.changeCount
    private var timer: Timer?

    init(store: ClipStore) { self.store = store }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    private func stamp(_ item: ClipItem) -> ClipItem {
        var i = item
        let src = NSWorkspace.shared.frontmostApplication
        i.app = src?.localizedName
        i.appBundle = src?.bundleIdentifier
        return i
    }

    private func poll() {
        let pb = NSPasteboard.general
        guard pb.changeCount != last else { return }
        last = pb.changeCount

        // Skip things password managers mark as secret/transient
        let types = pb.types?.map { $0.rawValue } ?? []
        if types.contains("org.nspasteboard.ConcealedType") ||
           types.contains("org.nspasteboard.TransientType") { return }

        // 1) Files copied in Finder
        if let urls = pb.readObjects(forClasses: [NSURL.self],
                                     options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            let paths = urls.map { $0.path }
            store.add(stamp(ClipItem(kind: .files, paths: paths, key: "f:" + paths.joined(separator: "|"))))
            return
        }
        // 2) Text
        if let s = pb.string(forType: .string),
           !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let text = String(s.prefix(100_000))
            store.add(stamp(ClipItem(kind: .text, text: text, key: "t:" + text)))
            return
        }
        // 3) Images (screenshots, copied pictures)
        if let img = NSImage(pasteboard: pb),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            let h = sha256(png)
            let name = h + ".png"
            try? png.write(to: store.imageURL(name))
            var item = ClipItem(kind: .image, imageFile: name, key: "i:" + h)
            item.width = rep.pixelsWide
            item.height = rep.pixelsHigh
            store.add(stamp(item))
        }
    }

    /// Put an item back on the system clipboard
    func write(_ item: ClipItem) {
        let pb = NSPasteboard.general
        pb.clearContents()
        switch item.kind {
        case .text:
            pb.setString(item.text ?? "", forType: .string)
        case .image:
            if let f = item.imageFile, let img = NSImage(contentsOf: store.imageURL(f)) {
                pb.writeObjects([img])
            }
        case .files:
            let urls = (item.paths ?? []).map { URL(fileURLWithPath: $0) as NSURL }
            pb.writeObjects(urls)
        }
        last = pb.changeCount   // don't re-record our own write
    }
}

// MARK: - Panel state

enum ClipFilter: String, CaseIterable {
    case all = "All", text = "Text", images = "Images", files = "Files", pinned = "Pinned"
    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .text: return "text.alignleft"
        case .images: return "photo"
        case .files: return "doc"
        case .pinned: return "pin"
        }
    }
}

final class PanelState: ObservableObject {
    @Published var query = "" { didSet { selected = 0 } }
    @Published var filter: ClipFilter = .all { didSet { selected = 0 } }
    @Published var selected = 0
    let store: ClipStore
    init(store: ClipStore) { self.store = store }

    var filtered: [ClipItem] {
        var base = store.items.filter { $0.pinned } + store.items.filter { !$0.pinned }
        switch filter {
        case .all: break
        case .text: base = base.filter { $0.kind == .text }
        case .images: base = base.filter { $0.kind == .image }
        case .files: base = base.filter { $0.kind == .files }
        case .pinned: base = base.filter { $0.pinned }
        }
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if q.isEmpty { return base }
        return base.filter { it in
            switch it.kind {
            case .text:  return (it.text ?? "").lowercased().contains(q)
            case .files: return (it.paths ?? []).joined(separator: " ").lowercased().contains(q)
            case .image: return "image screenshot picture photo".contains(q)
            }
        }
    }
}

// MARK: - Glass background

struct VisualEffect: NSViewRepresentable {
    var radius: CGFloat = 20

    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .popover
        v.blendingMode = .behindWindow
        v.state = .active
        v.maskImage = Self.mask(radius: radius)
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}

    static func mask(radius r: CGFloat) -> NSImage {
        let edge = r * 2 + 1
        let img = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.set()
            NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
        img.resizingMode = .stretch
        return img
    }
}

// MARK: - Small UI pieces

struct KeyHint: View {
    let key: String
    let label: String
    var body: some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Color.primary.opacity(0.10)))
            Text(label).font(.system(size: 11)).foregroundColor(.secondary)
        }
    }
}

struct Chip: View {
    let filter: ClipFilter
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: filter.icon).font(.system(size: 10, weight: .semibold))
                Text(filter.rawValue).font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .foregroundColor(active ? .white : .primary.opacity(0.8))
            .background(Capsule().fill(active ? Color.accentColor : Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
    }
}

struct IconButton: View {
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 22, height: 22)
                .background(Circle().fill(Color.primary.opacity(0.10)))
        }
        .buttonStyle(.plain)
    }
}

struct Tile: View {
    let item: ClipItem
    let store: ClipStore
    var size: CGFloat = 34

    var body: some View {
        Group {
            switch item.kind {
            case .image:
                if let f = item.imageFile, let img = store.thumb(f) {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    placeholder
                }
            case .files:
                if let p = item.paths?.first {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().scaledToFit().padding(2)
                } else { placeholder }
            case .text:
                if let icon = AppIcons.icon(item.appBundle) {
                    Image(nsImage: icon).resizable().scaledToFit().padding(2)
                } else { placeholder }
            }
        }
        .frame(width: size, height: size)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private var placeholder: some View {
        Image(systemName: item.symbol)
            .font(.system(size: 14))
            .foregroundColor(.secondary)
    }
}

struct RowView: View {
    let item: ClipItem
    let store: ClipStore
    let index: Int
    let selected: Bool
    let onPin: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Tile(item: item, store: store)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text(item.subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.28)
                               : (hovering ? Color.primary.opacity(0.07) : Color.clear))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(selected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: selected)
    }

    @ViewBuilder private var trailing: some View {
        if hovering {
            HStack(spacing: 4) {
                IconButton(symbol: item.pinned ? "pin.slash" : "pin", action: onPin)
                IconButton(symbol: "trash", action: onDelete)
            }
        } else {
            HStack(spacing: 6) {
                if item.pinned {
                    Image(systemName: "pin.fill").font(.system(size: 10)).foregroundColor(.orange)
                }
                if index < 9 {
                    Text("⌘\(index + 1)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundColor(.secondary.opacity(0.7))
                }
            }
        }
    }
}

// MARK: - Preview pane

struct PreviewView: View {
    let item: ClipItem?
    let store: ClipStore

    var body: some View {
        Group {
            if let item = item {
                VStack(alignment: .leading, spacing: 12) {
                    header(item)
                    content(item)
                    Text(meta(item))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(16)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "eye").font(.system(size: 26)).foregroundColor(.secondary.opacity(0.6))
                    Text("Select an item to preview").font(.system(size: 12)).foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func header(_ item: ClipItem) -> some View {
        HStack(spacing: 8) {
            if let icon = AppIcons.icon(item.appBundle) {
                Image(nsImage: icon).resizable().frame(width: 22, height: 22)
            } else {
                Image(systemName: item.symbol).frame(width: 22, height: 22).foregroundColor(.secondary)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.app ?? item.kindLabel).font(.system(size: 12, weight: .semibold))
                Text(item.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
            Text(item.kindLabel)
                .font(.system(size: 10, weight: .semibold))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
    }

    @ViewBuilder private func content(_ item: ClipItem) -> some View {
        switch item.kind {
        case .text:
            ScrollView {
                Text(String((item.text ?? "").prefix(6000)))
                    .font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        case .image:
            Group {
                if let f = item.imageFile, let img = store.thumb(f) {
                    Image(nsImage: img).resizable().scaledToFit().padding(8)
                } else {
                    Image(systemName: "photo").foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        case .files:
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(item.paths ?? [], id: \.self) { p in
                        HStack(spacing: 10) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: p)).resizable().frame(width: 30, height: 30)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((p as NSString).lastPathComponent).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                Text((p as NSString).deletingLastPathComponent)
                                    .font(.system(size: 11)).foregroundColor(.secondary).lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.05)))
        }
    }

    private func meta(_ item: ClipItem) -> String {
        switch item.kind {
        case .text:
            let t = item.text ?? ""
            let words = t.split { $0.isWhitespace || $0.isNewline }.count
            return "\(t.count) characters · \(words) words"
        case .image:
            if let w = item.width, let h = item.height { return "\(w) × \(h) px" }
            return "Image"
        case .files:
            let n = item.paths?.count ?? 0
            return n == 1 ? "1 item" : "\(n) items"
        }
    }
}

// MARK: - Main panel view

struct HistoryView: View {
    @ObservedObject var state: PanelState
    @ObservedObject var store: ClipStore
    var onChoose: (ClipItem) -> Void
    var onShowShortcuts: () -> Void = {}
    @FocusState private var focused: Bool
    @State private var appeared = false

    var body: some View {
        let list = state.filtered
        VStack(spacing: 0) {
            header
            Divider().opacity(0.4)
            HStack(spacing: 0) {
                listColumn(list).frame(width: 300)
                Divider().opacity(0.4)
                PreviewView(item: list[safe: state.selected], store: store)
                    .frame(maxWidth: .infinity)
            }
            Divider().opacity(0.4)
            footer(count: list.count)
        }
        .frame(width: 700, height: 440)
        .background(VisualEffect(radius: 20))
        .overlay(sheen)
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(border)
        .scaleEffect(appeared ? 1 : 0.96)
        .opacity(appeared ? 1 : 0)
        .onAppear {
            DispatchQueue.main.async { focused = true }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { appeared = true }
        }
    }

    // Glass sheen + edge highlight
    private var sheen: some View {
        LinearGradient(colors: [Color.white.opacity(0.14), Color.white.opacity(0.0)],
                       startPoint: .top, endPoint: .center)
            .allowsHitTesting(false)
    }

    private var border: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(LinearGradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0.06)],
                                             startPoint: .top, endPoint: .bottom), lineWidth: 1)
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }

    private var header: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(.secondary)
                TextField("Search ClipMan", text: $state.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                if !state.query.isEmpty {
                    Button { state.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1))

            HStack(spacing: 6) {
                ForEach(ClipFilter.allCases, id: \.self) { f in
                    Chip(filter: f, active: state.filter == f) { state.filter = f }
                }
                Spacer()
            }
        }
        .padding(14)
    }

    @ViewBuilder private func listColumn(_ list: [ClipItem]) -> some View {
        if list.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 30, weight: .light))
                    .foregroundColor(.secondary.opacity(0.6))
                Text(state.query.isEmpty && state.filter == .all ? "Nothing copied yet" : "No matches")
                    .font(.system(size: 12)).foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 2) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                            RowView(item: item,
                                    store: store,
                                    index: idx,
                                    selected: idx == state.selected,
                                    onPin: { store.togglePin(item.id) },
                                    onDelete: {
                                        store.remove(item.id)
                                        state.selected = max(0, min(state.selected, list.count - 2))
                                    })
                                .id(item.id)
                                .onTapGesture(count: 2) { onChoose(item) }
                                .onTapGesture { state.selected = idx }
                        }
                    }
                    .padding(8)
                }
                .onChange(of: state.selected) { _ in
                    if let it = list[safe: state.selected] { proxy.scrollTo(it.id) }
                }
            }
        }
    }

    private func footer(count: Int) -> some View {
        HStack(spacing: 14) {
            KeyHint(key: "↩", label: "Paste selected")
            KeyHint(key: "⇥", label: "Filter")
            KeyHint(key: "⌘P", label: "Pin")
            KeyHint(key: "⌘⌫", label: "Delete")
            Button(action: onShowShortcuts) {
                KeyHint(key: "⌘/", label: "All shortcuts")
            }
            .buttonStyle(.plain)
            Spacer()
            Text("\(count) item\(count == 1 ? "" : "s")")
                .font(.system(size: 11)).foregroundColor(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }
}

// MARK: - Shortcuts window

struct ShortcutsView: View {
    struct Row: Identifiable {
        let id = UUID()
        let keys: String
        let label: String
    }
    struct Section: Identifiable {
        let id = UUID()
        let title: String
        let rows: [Row]
    }

    let sections: [Section] = [
        Section(title: "Global", rows: [
            Row(keys: "⌃ ⌘ V", label: "Open / close clipboard history")
        ]),
        Section(title: "Navigate", rows: [
            Row(keys: "↑  ↓", label: "Move selection"),
            Row(keys: "Click", label: "Select an item (then press ↩ to paste)"),
            Row(keys: "Double-click", label: "Paste that item"),
            Row(keys: "↩", label: "Paste selected item"),
            Row(keys: "⌘ 1 – 9", label: "Paste item 1 to 9 instantly"),
            Row(keys: "⇥", label: "Next filter (All, Text, Images, Files, Pinned)"),
            Row(keys: "⇧ ⇥", label: "Previous filter"),
            Row(keys: "esc", label: "Close the panel")
        ]),
        Section(title: "Manage", rows: [
            Row(keys: "⌘ P", label: "Pin / unpin selected item"),
            Row(keys: "⌘ ⌫", label: "Delete selected item"),
            Row(keys: "⌘ /", label: "Show this shortcuts list"),
            Row(keys: "Hover", label: "Pin and delete buttons appear on the row")
        ]),
        Section(title: "Menu bar icon", rows: [
            Row(keys: "Click", label: "Show history, launch at login, clear history, quit")
        ])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "keyboard")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundColor(.accentColor)
                Text("Keyboard Shortcuts")
                    .font(.system(size: 20, weight: .semibold))
            }
            .padding(.top, 8)
            .padding(.bottom, 14)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    ForEach(sections) { sec in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(sec.title.uppercased())
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(.secondary)
                            VStack(spacing: 0) {
                                ForEach(Array(sec.rows.enumerated()), id: \.element.id) { i, row in
                                    HStack(spacing: 12) {
                                        Text(row.keys)
                                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                                            .padding(.horizontal, 8).padding(.vertical, 4)
                                            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(Color.primary.opacity(0.10)))
                                            .frame(minWidth: 96, alignment: .leading)
                                        Text(row.label).font(.system(size: 13))
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 8)
                                    if i < sec.rows.count - 1 { Divider().opacity(0.5) }
                                }
                            }
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.primary.opacity(0.05)))
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Text("ClipMan · © 2026 Salman")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(.top, 12)
        }
        .padding(20)
        .frame(width: 480, height: 560)
    }
}

// MARK: - Floating panel

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = ClipStore()
    lazy var monitor = ClipMonitor(store: store)
    lazy var state = PanelState(store: store)
    var panel: FloatingPanel!
    var statusItem: NSStatusItem!
    var keyMonitor: Any?
    var hotKeyRef: EventHotKeyRef?
    var loginItem: NSMenuItem!

    let panelSize = NSSize(width: 700, height: 440)
    let digitKeys: [Int] = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                            kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    func applicationDidFinishLaunching(_ notification: Notification) {
        panel = FloatingPanel(contentRect: NSRect(origin: .zero, size: panelSize),
                              styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        setupMainMenu()
        setupStatusItem()
        registerHotKey()
        installKeyMonitor()
        monitor.start()

        // Needed to send ⌘V into the app you're working in
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    // Main menu (needed now that the app has a Dock icon)
    func setupMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let aboutItem = NSMenuItem(title: "About ClipMan",
                                   action: #selector(showAbout), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Show ClipMan  (⌃⌘V)", action: #selector(showFromMenu), keyEquivalent: "").target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide ClipMan", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit ClipMan", action: #selector(quit), keyEquivalent: "q").target = self
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    // Clicking the Dock icon opens ClipMan
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showPanel() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // Menu bar icon
    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "doc.on.clipboard",
                                           accessibilityDescription: "ClipMan")
        statusItem.button?.toolTip = "ClipMan  (⌃⌘V)"
        let menu = NSMenu()
        menu.addItem(withTitle: "Show ClipMan  (⌃⌘V)", action: #selector(showFromMenu), keyEquivalent: "").target = self
        menu.addItem(.separator())
        loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        loginItem.target = self
        if #available(macOS 13.0, *) {
            loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        menu.addItem(loginItem)
        menu.addItem(withTitle: "Clear History (keeps pinned)", action: #selector(clearHistory), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Keyboard Shortcuts…", action: #selector(showShortcuts), keyEquivalent: "").target = self
        menu.addItem(withTitle: "About ClipMan", action: #selector(showAbout), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self
        statusItem.menu = menu
    }

    @objc func showFromMenu() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.showPanel() }
    }
    @objc func clearHistory() { store.clearUnpinned() }

    var shortcutsWindow: NSWindow?

    @objc func showShortcuts() {
        panel.orderOut(nil)
        if shortcutsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 560),
                             styleMask: [.titled, .closable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Keyboard Shortcuts"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: ShortcutsView())
            w.center()
            shortcutsWindow = w
        }
        NSApp.activate(ignoringOtherApps: true)
        shortcutsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc func showAbout() {
        panel.orderOut(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "ClipMan",
            .applicationVersion: "1.0",
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 Salman. All rights reserved.",
            .credits: NSAttributedString(
                string: "ClipMan – a simple clipboard manager for macOS.\nCreated by Salman.",
                attributes: [.font: NSFont.systemFont(ofSize: 11),
                             .foregroundColor: NSColor.secondaryLabelColor])
        ])
    }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func toggleLogin(_ sender: NSMenuItem) {
        if #available(macOS 13.0, *) {
            do {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
                else { try SMAppService.mainApp.register() }
            } catch { NSLog("Login item error: \(error)") }
            sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
    }

    // Global hotkey: Control + Command + V
    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            let me = Unmanaged<AppDelegate>.fromOpaque(userData!).takeUnretainedValue()
            DispatchQueue.main.async { me.togglePanel() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)

        let id = EventHotKeyID(signature: OSType(0x434C4950), id: 1)
        RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | cmdKey), id,
                            GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func togglePanel() {
        if panel.isVisible { panel.orderOut(nil) } else { showPanel() }
    }

    func showPanel() {
        state.query = ""
        state.filter = .all
        state.selected = 0
        panel.contentView = NSHostingView(rootView:
            HistoryView(state: state, store: store,
                        onChoose: { [weak self] in self?.choose($0) },
                        onShowShortcuts: { [weak self] in
                            DispatchQueue.main.async { self?.showShortcuts() }
                        }))

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let f = screen?.visibleFrame {
            let origin = NSPoint(x: f.midX - panelSize.width / 2, y: f.midY - panelSize.height / 2 + 60)
            panel.setFrame(NSRect(origin: origin, size: panelSize), display: true)
        }
        panel.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { self.panel.invalidateShadow() }
    }

    func choose(_ item: ClipItem) {
        panel.orderOut(nil)
        monitor.write(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            if AXIsProcessTrusted() { Self.sendCmdV() }
        }
    }

    static func sendCmdV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    // Keyboard navigation inside the panel
    func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard let self = self, self.panel.isVisible else { return e }
            let list = self.state.filtered
            let cmd = e.modifierFlags.contains(.command)
            let code = Int(e.keyCode)

            // ⌘1…⌘9 quick paste
            if cmd, let n = self.digitKeys.firstIndex(of: code) {
                if let it = list[safe: n] { self.choose(it) }
                return nil
            }

            switch code {
            case kVK_DownArrow:
                self.state.selected = min(self.state.selected + 1, max(list.count - 1, 0))
                return nil
            case kVK_UpArrow:
                self.state.selected = max(self.state.selected - 1, 0)
                return nil
            case kVK_Return, kVK_ANSI_KeypadEnter:
                if let it = list[safe: self.state.selected] { self.choose(it) }
                return nil
            case kVK_Escape:
                self.panel.orderOut(nil)
                return nil
            case kVK_Tab:
                let all = ClipFilter.allCases
                let i = all.firstIndex(of: self.state.filter) ?? 0
                let step = e.modifierFlags.contains(.shift) ? -1 : 1
                self.state.filter = all[(i + step + all.count) % all.count]
                return nil
            case kVK_Delete where cmd:
                if let it = list[safe: self.state.selected] {
                    self.store.remove(it.id)
                    self.state.selected = max(0, min(self.state.selected, list.count - 2))
                }
                return nil
            case kVK_ANSI_Slash where cmd:
                self.showShortcuts()
                return nil
            case kVK_ANSI_P where cmd:
                if let it = list[safe: self.state.selected] { self.store.togglePin(it.id) }
                return nil
            default:
                return e
            }
        }
    }
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)   // menu bar icon + Dock icon
app.run()
