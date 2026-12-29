import AppKit
import CryptoKit
import SwiftUI

/// Clipboard history that slides out of a small tab on the right edge of the screen, near the bottom.
/// Every copy (text, image, files) is collected: the newest 300 are kept, plus everything saved. Images stay on disk and load when shown.
/// The panel opens when you click the tab and closes when you click outside it.

// MARK: - Model

struct ClipItem: Identifiable {
    enum Kind {
        case text(String)
        case image(file: URL, pixels: CGSize, type: NSPasteboard.PasteboardType)
        case files([URL])
    }
    let id: UUID
    let kind: Kind
    let key: String
    let date: Date
    var saved: Bool                 // pinned to the top, not counted in the limit, survives Clear

    init(kind: Kind, key: String, id: UUID = UUID(), date: Date = Date(), saved: Bool = false) {
        self.kind = kind; self.key = key; self.id = id; self.date = date; self.saved = saved
    }

    var imageFile: URL? {
        if case .image(let file, _, _) = kind { return file }
        return nil
    }
}

/// On-disk form of an item (images are stored as separate files next to the index).
private struct ClipRecord: Codable {
    var id: UUID
    var date: Date
    var key: String
    var text: String?
    var paths: [String]?
    var imageFile: String?
    var imageType: String?
    var width: Double?
    var height: Double?
    var saved: Bool?
}

final class ClipboardStore: ObservableObject {
    @Published var items: [ClipItem] = []
    @Published var justCopied: UUID?
    @Published var pulse = 0                    // bumped on every copy: the tab glows
    @Published var hover = false                // mouse is over the tab
    @Published var open = false                 // drives the expand/collapse animation
    @Published var showSaved = false            // the panel lists saved items instead of recent ones
    @Published var panelSize = CGSize(width: 380, height: 120)

    static let maxItems = 300                   // saved items don't count

    private let pb: NSPasteboard
    private let dir: URL
    private var lastChange: Int
    private var timer: Timer?
    var onNewItem: (() -> Void)?
    var onOpen: (() -> Void)?

    init(pasteboard: NSPasteboard = .general, directory: URL = ClipboardStore.defaultDirectory) {
        pb = pasteboard
        dir = directory
        lastChange = pasteboard.changeCount
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
    }

    func start() {
        load()
        timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.poll() }
    }

    func stop() { timer?.invalidate(); timer = nil }

    func poll() {
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        // Password managers mark secrets as concealed/transient: never record those.
        let types = pb.types?.map(\.rawValue) ?? []
        if types.contains("org.nspasteboard.ConcealedType") || types.contains("org.nspasteboard.TransientType") { return }
        guard var item = read() else { return }
        if let old = items.first(where: { $0.key == item.key }) { item.saved = old.saved }   // copying again keeps it saved
        items.removeAll { $0.key == item.key }
        items.insert(item, at: 0)
        arrange()
        // Only a new copy pushes old ones out, so un-saving an old item never deletes it on the spot.
        let overflow = Set(items.filter { !$0.saved }.dropFirst(Self.maxItems).map(\.id))
        if !overflow.isEmpty { drop { overflow.contains($0.id) } }
        persist()
        onNewItem?()
    }

    private func read() -> ClipItem? {
        // Files first, then text, then raw images (Excel/Pages put both text and an image: text wins).
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return ClipItem(kind: .files(urls), key: "f:" + urls.map(\.path).joined(separator: "|"))
        }
        if let s = pb.string(forType: .string), !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ClipItem(kind: .text(s), key: Self.key(text: s))
        }
        for type in [NSPasteboard.PasteboardType.png, .tiff] {
            guard let data = pb.data(forType: type), let pixels = Self.pixelSize(CGImageSourceCreateWithData(data as CFData, nil)) else { continue }
            let hash = Self.hash(data)
            let file = dir.appendingPathComponent("\(hash).\(type == .png ? "png" : "tiff")")
            if !FileManager.default.fileExists(atPath: file.path) {
                guard (try? data.write(to: file, options: .atomic)) != nil else { return nil }
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            }
            return ClipItem(kind: .image(file: file, pixels: pixels, type: type), key: "i:" + hash)
        }
        return nil
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func key(text: String) -> String { "t:" + hash(Data(text.utf8)) }

    /// nil if it isn't a readable image. Only reads the header.
    private static func pixelSize(_ source: CGImageSource?) -> CGSize? {
        guard let source, CGImageSourceGetCount(source) > 0 else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return CGSize(width: (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0,
                      height: (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0)
    }

    func copy(_ item: ClipItem) {
        var imageData: Data?
        if case .image(let file, _, _) = item.kind {
            guard let data = try? Data(contentsOf: file) else { return }   // file gone: leave the clipboard alone
            imageData = data
        }
        pb.clearContents()
        switch item.kind {
        case .text(let s): pb.setString(s, forType: .string)
        case .image(_, _, let type): pb.setData(imageData, forType: type)
        case .files(let urls): pb.writeObjects(urls as [NSURL])
        }
        lastChange = pb.changeCount      // our own write is not a new item
        justCopied = item.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.justCopied == item.id { self?.justCopied = nil }
        }
    }

    /// Saved items first, then the rest newest-first.
    private func arrange() {
        items = items.filter(\.saved) + items.filter { !$0.saved }.sorted { $0.date > $1.date }
    }

    /// Clear keeps saved items.
    func clear() { discard { !$0.saved } }

    private func discard(_ matches: (ClipItem) -> Bool) {
        drop(matches)
        persist()
    }

    /// Removes items along with image files nothing else uses.
    private func drop(_ matches: (ClipItem) -> Bool) {
        let gone = items.filter(matches)
        items.removeAll(where: matches)
        let used = Set(items.compactMap(\.imageFile))
        let files = Set(gone.compactMap(\.imageFile)).subtracting(used)
        files.forEach { try? FileManager.default.removeItem(at: $0) }
    }

    func toggleSave(_ item: ClipItem) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[i].saved.toggle()
        arrange()
        persist()
    }

    /// Removes one item from the history (the system clipboard itself is left as it is).
    func remove(_ item: ClipItem) {
        discard { $0.id == item.id }
    }

    // MARK: history kept across restarts (~/Library/Application Support/WinMac/Clipboard, owner-only)

    static let defaultDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("WinMac/Clipboard")
    private var index: URL { dir.appendingPathComponent("index.json") }
    private let ioQueue = DispatchQueue(label: "local.winmac.clipboard-io", qos: .utility)
    private let pendingLock = NSLock()
    private var pending: [ClipItem]?

    /// Only the newest state is written: copies made while a write is running share the next one.
    private func persist() {
        pendingLock.lock()
        let queued = pending != nil
        pending = items
        pendingLock.unlock()
        guard !queued else { return }
        ioQueue.async { [self] in
            pendingLock.lock()
            let snapshot = pending ?? []
            pending = nil
            pendingLock.unlock()
            let records = snapshot.map { it -> ClipRecord in
                var r = ClipRecord(id: it.id, date: it.date, key: it.key, saved: it.saved)
                switch it.kind {
                case .text(let t): r.text = t
                case .files(let urls): r.paths = urls.map(\.path)
                case .image(let file, let pixels, let type):
                    r.imageFile = file.lastPathComponent
                    r.imageType = type.rawValue
                    r.width = pixels.width
                    r.height = pixels.height
                }
                return r
            }
            guard let data = try? JSONEncoder().encode(records) else { return }
            try? data.write(to: index, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: index.path)
        }
    }

    /// Waits for pending writes, so the last copies aren't lost when the app quits.
    func flush() { ioQueue.sync {} }

    private func load() {
        let fm = FileManager.default
        guard items.isEmpty, fm.fileExists(atPath: index.path) else { return }
        guard let data = try? Data(contentsOf: index),
              let records = try? JSONDecoder().decode([ClipRecord].self, from: data) else {
            // Unreadable: set the whole folder aside rather than overwrite the history.
            let aside = dir.deletingLastPathComponent()
                .appendingPathComponent("\(dir.lastPathComponent)-unreadable-\(Int(Date().timeIntervalSince1970))")
            try? fm.moveItem(at: dir, to: aside)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return
        }
        items = records.compactMap { r in
            let kind: ClipItem.Kind
            var key = r.key
            if let t = r.text {
                kind = .text(t)
                key = Self.key(text: t)         // older versions used the text itself as the key
            } else if let paths = r.paths, !paths.isEmpty {
                kind = .files(paths.map { URL(fileURLWithPath: $0) })
            } else if let f = r.imageFile, let type = r.imageType {
                let file = dir.appendingPathComponent(f)
                guard fm.fileExists(atPath: file.path) else { return nil }
                let pixels = r.width.flatMap { w in r.height.map { CGSize(width: w, height: $0) } }
                    ?? Self.pixelSize(CGImageSourceCreateWithURL(file as CFURL, nil)) ?? .zero
                kind = .image(file: file, pixels: pixels, type: NSPasteboard.PasteboardType(type))
            } else { return nil }
            return ClipItem(kind: kind, key: key, id: r.id, date: r.date, saved: r.saved ?? false)
        }
        arrange()
        // Images whose entry never made it into the index (e.g. after a crash).
        let keep = Set(records.compactMap(\.imageFile))
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        where ["png", "tiff"].contains((f as NSString).pathExtension) && !keep.contains(f) {
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
    }
}

// MARK: - Views

/// The row icons, drawn from the 24×24 SVGs (bookmark, bookmark-solid, xmark, copy): 1.5 pt round strokes.
private struct SVGIcon: Shape {
    enum Kind { case bookmark, xmark, copy }
    let kind: Kind

    func path(in rect: CGRect) -> Path {
        var p = Path()
        switch kind {
        case .bookmark:
            p.move(to: CGPoint(x: 5, y: 21))
            p.addLine(to: CGPoint(x: 5, y: 5))
            p.addCurve(to: CGPoint(x: 7, y: 3), control1: CGPoint(x: 5, y: 3.89543), control2: CGPoint(x: 5.89543, y: 3))
            p.addLine(to: CGPoint(x: 17, y: 3))
            p.addCurve(to: CGPoint(x: 19, y: 5), control1: CGPoint(x: 18.1046, y: 3), control2: CGPoint(x: 19, y: 3.89543))
            p.addLine(to: CGPoint(x: 19, y: 21))
            p.addLine(to: CGPoint(x: 13.0815, y: 17.1953))
            p.addCurve(to: CGPoint(x: 10.9185, y: 17.1953), control1: CGPoint(x: 12.4227, y: 16.7717), control2: CGPoint(x: 11.5773, y: 16.7717))
            p.closeSubpath()
        case .xmark:
            let c = CGPoint(x: 12.0009, y: 12)
            for end in [CGPoint(x: 6.75827, y: 17.2426), CGPoint(x: 17.2435, y: 6.75736),
                        CGPoint(x: 6.75827, y: 6.75736), CGPoint(x: 17.2435, y: 17.2426)] {
                p.move(to: end); p.addLine(to: c)
            }
        case .copy:
            p.addRoundedRect(in: CGRect(x: 9, y: 9, width: 11, height: 11), cornerSize: CGSize(width: 0.6, height: 0.6))
            p.move(to: CGPoint(x: 15, y: 9))
            p.addLine(to: CGPoint(x: 15, y: 4.6))
            p.addQuadCurve(to: CGPoint(x: 14.4, y: 4), control: CGPoint(x: 15, y: 4))
            p.addLine(to: CGPoint(x: 4.6, y: 4))
            p.addQuadCurve(to: CGPoint(x: 4, y: 4.6), control: CGPoint(x: 4, y: 4))
            p.addLine(to: CGPoint(x: 4, y: 14.4))
            p.addQuadCurve(to: CGPoint(x: 4.6, y: 15), control: CGPoint(x: 4, y: 15))
            p.addLine(to: CGPoint(x: 9, y: 15))
        }
        let k = min(rect.width, rect.height) / 24
        return p.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: k, y: k))
    }
}

/// Mac window-button colours: the fill, its thin darker rim, and the dark glyph shown on hover.
private enum MacColor {
    struct Style { let fill: Color; let rim: Color; let glyph: Color }
    static let red = Style(fill: Color(red: 1.0, green: 0.373, blue: 0.341),       // #FF5F57
                           rim: Color(red: 0.88, green: 0.24, blue: 0.21),
                           glyph: Color(red: 0.30, green: 0.0, blue: 0.0))
    static let gray = Style(fill: Color(red: 0.84, green: 0.84, blue: 0.84),       // #D6D6D6
                            rim: Color(red: 0.72, green: 0.72, blue: 0.72),
                            glyph: Color(white: 0.25))
    static let green = Style(fill: Color(red: 0.157, green: 0.784, blue: 0.251),   // #28C840
                             rim: Color(red: 0.10, green: 0.64, blue: 0.17),
                             glyph: Color(red: 0.0, green: 0.30, blue: 0.0))
}

/// A Mac window-style button: a small coloured dot; its glyph appears only while the group is hovered
/// (or when it carries state, like a saved bookmark or a fresh checkmark).
private struct MacButton<Label: View>: View {
    let style: MacColor.Style
    let help: String
    let showGlyph: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    var body: some View {
        Button(action: action) {
            label()
                .foregroundColor(style.glyph.opacity(0.85))
                .opacity(showGlyph ? 1 : 0)
                .frame(width: 16, height: 16)
                .background(Circle().fill(style.fill))
                .overlay(Circle().strokeBorder(style.rim, lineWidth: 0.5))
                .contentShape(Circle().inset(by: -3))      // a little easier to hit than it looks
        }
        .buttonStyle(MacPress())
        .help(help)
        .animation(.easeOut(duration: 0.12), value: showGlyph)
    }
}

/// Darkens while pressed, like the real buttons.
private struct MacPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.brightness(configuration.isPressed ? -0.12 : 0)
    }
}

/// Stroked like the SVG (1.5 of 24), optionally filled (bookmark-solid).
private struct IconView: View {
    let kind: SVGIcon.Kind
    var filled = false
    var size: CGFloat = 14
    var body: some View {
        let line = max(1.5 * size / 24, 1.4)
        ZStack {
            if filled { SVGIcon(kind: kind).fill() }
            SVGIcon(kind: kind).stroke(style: StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
    }
}

/// Small decoded copies for the rows on screen, made in the background and dropped when memory is needed.
private enum Thumbnails {
    private static let cache: NSCache<NSURL, NSImage> = { let c = NSCache<NSURL, NSImage>(); c.countLimit = 200; return c }()
    private static let queue = DispatchQueue(label: "local.winmac.thumbnails", qos: .userInitiated)

    static func cached(_ file: URL) -> NSImage? { cache.object(forKey: file as NSURL) }

    static func load(_ file: URL, completion: @escaping (NSImage) -> Void) {
        queue.async {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 160]
            guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return }
            let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            cache.setObject(image, forKey: file as NSURL)
            DispatchQueue.main.async { completion(image) }
        }
    }
}

private struct ThumbnailView: View {
    let file: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.1)
            if let image = image ?? Thumbnails.cached(file) { Image(nsImage: image).resizable().scaledToFill() }
        }
        .onAppear {
            if image == nil, Thumbnails.cached(file) == nil { Thumbnails.load(file) { image = $0 } }
        }
    }
}

private struct ClipRow: View {
    let item: ClipItem
    @ObservedObject var store: ClipboardStore
    @State private var hoverButtons = false
    @State private var confirmRemove = false      // saved items are only removed after a second, explicit click

    var body: some View {
        HStack(spacing: 8) {
            thumb.frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 2) {
                Text(confirmRemove ? "Delete this bookmarked item?" : title)
                    .font(.system(size: 12.5)).foregroundColor(.white).lineLimit(2)
            }
            Spacer(minLength: 6)
            if confirmRemove { confirmButtons } else { buttons }
        }
        .padding(.horizontal, 10)
        .frame(height: NotchPanelView.rowHeight)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))
        .onChange(of: store.open) { _ in confirmRemove = false }
        .onChange(of: item.saved) { _ in confirmRemove = false }
    }

    private var confirmButtons: some View {
        HStack(spacing: 6) {
            Button { confirmRemove = false } label: { pill("Cancel", Color.white.opacity(0.15), .white) }
            Button { store.remove(item) } label: { pill("Delete", MacColor.red.fill, MacColor.red.glyph) }
        }
        .buttonStyle(MacPress())
    }

    private func pill(_ text: String, _ fill: Color, _ ink: Color) -> some View {
        Text(text).font(.system(size: 11.5, weight: .medium)).foregroundColor(ink)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(fill)).contentShape(Capsule())
    }

    private var buttons: some View {
        let copied = store.justCopied == item.id
        return HStack(spacing: 8) {
            MacButton(style: MacColor.gray, help: copied ? "Copied" : "Copy",
                      showGlyph: hoverButtons || copied, action: { store.copy(item) }) {
                if copied { Image(systemName: "checkmark").font(.system(size: 10.5, weight: .heavy)) }
                else { IconView(kind: .copy, size: 13) }
            }
            MacButton(style: MacColor.green, help: item.saved ? "Remove bookmark" : "Bookmark (kept, even after Clear)",
                      showGlyph: hoverButtons || item.saved, action: { store.toggleSave(item) }) {
                IconView(kind: .bookmark, filled: item.saved, size: 13)
            }
            MacButton(style: MacColor.red, help: item.saved ? "Remove (asks first)" : "Remove",
                      showGlyph: hoverButtons, action: {
                          if item.saved { hoverButtons = false; confirmRemove = true } else { store.remove(item) }
                      }) {
                IconView(kind: .xmark, size: 13)
            }
        }
        .padding(.vertical, 6)                       // hovering near the dots counts
        .contentShape(Rectangle())
        .onHover { hoverButtons = $0 }
    }

    @ViewBuilder private var thumb: some View {
        switch item.kind {
        case .image(let file, _, _):
            ThumbnailView(file: file).frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .onHover { $0 ? ImagePreview.show(file) : ImagePreview.hide() }
        case .files(let urls):
            Image(nsImage: NSWorkspace.shared.icon(forFile: urls[0].path)).resizable().scaledToFit()
        case .text:
            Image(systemName: "text.alignleft").font(.system(size: 17)).foregroundColor(.white.opacity(0.7))
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.1)))
        }
    }

    private var title: String {
        switch item.kind {
        case .text(let s): return String(s.drop { $0.isWhitespace }.prefix(300))    // two lines are shown
        case .image(_, let px, _): return px.width > 0 ? "Image  \(Int(px.width))×\(Int(px.height))" : "Image"
        case .files(let u): return u.count == 1 ? u[0].lastPathComponent : "\(u[0].lastPathComponent) + \(u.count - 1) more"
        }
    }
}

private struct NotchPanelView: View {
    @ObservedObject var store: ClipboardStore
    static let tab = CGSize(width: 24, height: 80)
    static let edge: CGFloat = 12
    static let topEdge: CGFloat = 10
    static let headerHeight: CGFloat = 24
    static let headerGap: CGFloat = 8
    static let rowHeight: CGFloat = 50
    static let rowGap: CGFloat = 6
    static let floatGap: CGFloat = 12             // between the open panel and the screen edge
    static let pad: CGFloat = 16                  // transparent margin so the glow has room
    @State private var confirmClear = false       // Clear needs a second click
    @State private var glow: CGFloat = 1          // 0 = full glow, 1 = none

    var body: some View {
        let open = store.open
        let w = store.panelSize.width, h = store.panelSize.height
        // The tab is attached to the screen edge, so only its left corners are round; the open panel floats.
        let radius: CGFloat = open ? 22 : 10
        let shape = UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: radius,
                                           bottomTrailingRadius: open ? radius : 0, topTrailingRadius: open ? radius : 0,
                                           style: .continuous)
        ZStack(alignment: .bottomTrailing) {
            // Copy glow, behind the tab.
            shape.fill(Color(red: 0.55, green: 0.82, blue: 1))
                .frame(width: Self.tab.width + 3, height: Self.tab.height).blur(radius: 7)
                .opacity((1 - glow) * (open ? 0 : 1))
            // The full-size content never changes size: the black shape around it grows and clips it,
            // so the whole animation is one cheap spring on a frame (no re-layout per frame).
            panelContent
                .frame(width: w, height: h, alignment: .top)
                .opacity(open ? 1 : 0)
                .animation(open ? .easeOut(duration: 0.22).delay(0.12) : .easeIn(duration: 0.1), value: open)
                .frame(width: open ? w : Self.tab.width, height: open ? h : Self.tab.height, alignment: .bottomTrailing)
                .background(shape.fill(Color.black))
                .overlay {
                    // Reads bottom to top, along the screen edge.
                    Text("Clipboard").font(.system(size: 11.5, weight: .medium)).fixedSize()
                        .foregroundColor(.white.opacity(store.hover ? 1 : 0.75))
                        .rotationEffect(.degrees(-90))
                        .offset(x: 1)           // 2 pt more room on the left than on the screen-edge side
                        .opacity(open ? 0 : 1)
                }
                .clipShape(shape)
                // A faint rim keeps the black tab visible on dark windows.
                .overlay(shape.stroke(Color.white.opacity(open ? 0 : store.hover ? 0.45 : 0.2), lineWidth: 1))
                .animation(.easeOut(duration: 0.18), value: store.hover)
                .contentShape(shape)
                .onTapGesture { if !open { store.onOpen?() } }
        }
        .padding(.bottom, Self.pad)
        .padding(.trailing, open ? Self.floatGap : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .animation(.spring(response: 0.46, dampingFraction: 0.84), value: open)
        .onChange(of: store.open) { _ in confirmClear = false }
        .onChange(of: store.pulse) { _ in
            guard !store.open else { return }
            glow = 0
            DispatchQueue.main.async { withAnimation(.easeOut(duration: 1.1)) { glow = 1 } }
        }
    }

    private func tab(_ title: String, count: Int, saved: Bool) -> some View {
        let on = store.showSaved == saved
        return Button { store.showSaved = saved; confirmClear = false } label: {
            Text("\(title) (\(count))").font(.system(size: 11.5, weight: .medium)).monospacedDigit()
                .foregroundColor(.white.opacity(on ? 1 : 0.55))
                .padding(.horizontal, 10).frame(height: 20)
                .background(Capsule().fill(Color.white.opacity(on ? 0.2 : 0)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Always five rows tall, however many items there are; longer lists scroll.
    static let listHeight: CGFloat = 5 * rowHeight + 4 * rowGap

    private var panelContent: some View {
        let saved = store.items.filter(\.saved), recent = store.items.filter { !$0.saved }
        let shown = store.showSaved ? saved : recent
        // 12 pt of black on the sides and bottom, 10 pt on top.
        return VStack(spacing: Self.headerGap) {
            HStack {
                HStack(spacing: 0) {
                    tab("Recents", count: recent.count, saved: false)
                    tab("Bookmarked", count: saved.count, saved: true)
                }
                .padding(2).background(Capsule().fill(Color.white.opacity(0.08)))
                Spacer()
                if !store.showSaved, !recent.isEmpty {     // Clear only touches recent items
                    Button(confirmClear ? "Delete \(recent.count)?" : "Clear") {
                        if confirmClear { store.clear() }
                        confirmClear.toggle()
                    }
                    .buttonStyle(.plain).font(.system(size: 11.5))
                    .foregroundColor(confirmClear ? MacColor.red.fill : .white.opacity(0.55))
                }
            }
            .frame(height: Self.headerHeight)
            .padding(.trailing, 10)
            if shown.isEmpty {
                VStack(spacing: 12) {
                    EmptyIllustration(kind: store.showSaved ? .bookmark : .zzz)
                    Text(store.showSaved ? "No bookmarks yet" : "Nothing copied yet")
                        .font(.system(size: 12)).foregroundColor(.white.opacity(0.6))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: Self.rowGap) {
                        ForEach(shown) { ClipRow(item: $0, store: store) }
                    }
                }
                .id(store.showSaved)        // each list starts at its top
            }
        }
        .padding([.horizontal, .bottom], Self.edge)
        .padding(.top, Self.topEdge)
    }
}

// MARK: - Image preview

/// Hover an image thumbnail: a larger copy zooms up beside it; it goes away when the mouse leaves.
private enum ImagePreview {
    private final class Model: ObservableObject { @Published var shown = false }

    private struct Content: View {
        let image: NSImage
        @ObservedObject var model: Model
        var body: some View {
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.white.opacity(0.15), lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 14, y: 6)
                .padding(20)                                // room for the shadow
                .scaleEffect(model.shown ? 1 : 0.7, anchor: .trailing)
                .opacity(model.shown ? 1 : 0)
                .animation(.spring(response: 0.28, dampingFraction: 0.85), value: model.shown)
        }
    }

    private static var window: NSPanel?
    private static var model: Model?
    private static let maxSide: CGFloat = 320

    static func show(_ file: URL) {
        hideNow()
        guard let image = NSImage(contentsOf: file) else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.screens[0]
        // Up to 320 pt on the long side, never larger than the image's real size.
        let px = image.representations.first.map { CGSize(width: $0.pixelsWide, height: $0.pixelsHigh) } ?? image.size
        let real = CGSize(width: px.width / screen.backingScaleFactor, height: px.height / screen.backingScaleFactor)
        let k = min(1, maxSide / max(real.width, real.height, 1))
        let fit = CGSize(width: max(real.width * k, 40), height: max(real.height * k, 40))
        let pad: CGFloat = 20
        let size = CGSize(width: fit.width + 2 * pad, height: fit.height + 2 * pad)

        // To the left of the thumbnail, vertically centred on the mouse, kept on screen.
        let v = screen.visibleFrame
        var x = mouse.x - 30 - size.width + pad
        if x < v.minX { x = mouse.x + 30 - pad }                 // no room on the left: show it on the right
        var y = mouse.y - size.height / 2
        y = min(max(y, v.minY), screen.frame.maxY - size.height)

        let w = NSPanel(contentRect: NSRect(x: x, y: y, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = NSWindow.Level(NSWindow.Level.popUpMenu.rawValue + 1)
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        let m = Model()
        w.contentView = NSHostingView(rootView: Content(image: image, model: m))
        w.orderFrontRegardless()
        window = w; model = m
        DispatchQueue.main.async { m.shown = true }
    }

    static func hide() {
        guard let w = window, let m = model else { return }
        m.shown = false
        window = nil; model = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { w.orderOut(nil) }
    }

    private static func hideNow() { window?.orderOut(nil); window = nil; model = nil }
}

// MARK: - Copy flight

/// A glowing comet that flies from the mouse to the tab when you copy. Core Animation only (GPU, no per-frame code).
private enum CopyFlight {
    static func run(on screen: NSScreen, from start: CGPoint, to end: CGPoint, completion: @escaping () -> Void) {
        let w = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .popUpMenu
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        let view = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        w.contentView = view

        let o = screen.frame.origin
        let a = CGPoint(x: start.x - o.x, y: start.y - o.y)
        let b = CGPoint(x: end.x - o.x, y: end.y - o.y)
        let dx = b.x - a.x, dy = b.y - a.y
        let ctrl = CGPoint(x: (a.x + b.x) / 2 - dy * 0.28, y: (a.y + b.y) / 2 + dx * 0.28 + 60)   // bows into a curve
        let path = CGMutablePath()
        path.move(to: a)
        path.addQuadCurve(to: b, control: ctrl)

        let duration: CFTimeInterval = 0.7
        let count = 8
        let now = CACurrentMediaTime()
        let tint = NSColor(red: 0.62, green: 0.85, blue: 1, alpha: 1).cgColor
        for i in 0..<count {
            let size = 16 - CGFloat(i) * 1.5
            let l = CALayer()
            l.bounds = CGRect(x: 0, y: 0, width: size, height: size)
            l.cornerRadius = size / 2
            l.backgroundColor = tint
            l.shadowColor = tint
            l.shadowOpacity = 1
            l.shadowRadius = 6
            l.shadowOffset = .zero
            l.position = b
            l.opacity = 0
            view.layer?.addSublayer(l)

            let pos = CAKeyframeAnimation(keyPath: "position")
            pos.path = path
            pos.timingFunction = CAMediaTimingFunction(controlPoints: 0.55, 0.0, 0.85, 0.5)   // eases in: pulled toward the tab
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.0, 1.0 - Double(i) * 0.1, 1.0 - Double(i) * 0.1, 0.0]
            fade.keyTimes = [0, 0.08, 0.88, 1]
            let shrink = CABasicAnimation(keyPath: "transform.scale")
            shrink.fromValue = 1; shrink.toValue = 0.35
            let g = CAAnimationGroup()
            g.animations = [pos, fade, shrink]
            g.duration = duration
            g.beginTime = now + Double(i) * 0.035
            g.fillMode = .backwards
            l.add(g, forKey: "fly")
        }

        w.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + Double(count) * 0.035 + 0.05) {
            w.orderOut(nil)
            completion()
        }
    }
}

// MARK: - Panel controller

final class ClipboardNotch {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    private let store = ClipboardStore()
    private var panel: Panel?
    private var clickMonitor: Any?
    private var moveMonitors: [Any] = []
    private var shown = false
    private var collapseWork: DispatchWorkItem?

    private let width: CGFloat = 380      // 330 + 15%
    private static let margin: CGFloat = 40      // from the bottom of the screen; at least `pad`
    var enabled = true {
        didSet { enabled ? start() : stop() }
    }

    func start() {
        guard enabled, panel == nil else { return }
        store.start()
        store.onNewItem = { [weak self] in self?.copied() }
        store.onOpen = { [weak self] in self?.show() }

        let p = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        let host = NSHostingView(rootView: NotchPanelView(store: store))
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        panel = p
        store.panelSize = fullSize()
        p.setFrame(tabFrame(Self.screen()), display: true)
        p.orderFrontRegardless()

        // A click anywhere outside the panel collapses it back into the tab.
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self, self.shown, let p = self.panel else { return }
            // Only the panel itself counts as inside, not the clear margin around it.
            var inside = p.frame
            inside.size.width -= NotchPanelView.floatGap
            inside.origin.y += NotchPanelView.pad
            inside.size.height -= NotchPanelView.pad
            if !inside.contains(NSEvent.mouseLocation) { self.hide() }
        }
        let moved: (NSEvent) -> Void = { [weak self] _ in self?.updateHover() }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved, handler: moved) { moveMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved, handler: { e in moved(e); return e }) { moveMonitors.append(l) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            guard let self, let p = self.panel else { return }
            p.setFrame(self.shown ? self.fullFrame(Self.screen()) : self.tabFrame(Self.screen()), display: true)
        }
    }

    func flush() { store.flush() }

    func stop() {
        store.stop()
        collapseWork?.cancel()
        if let c = clickMonitor { NSEvent.removeMonitor(c); clickMonitor = nil }
        moveMonitors.forEach { NSEvent.removeMonitor($0) }; moveMonitors = []
        store.hover = false
        panel?.orderOut(nil)
        panel = nil
        shown = false
        store.open = false
    }

    // MARK: geometry (the bottom edge is the same open and closed)

    private static func screen() -> NSScreen {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Bottom and right edges of the tab and the panel.
    private func bottom(_ s: NSScreen) -> CGFloat { s.frame.minY + Self.margin }
    private func right(_ s: NSScreen) -> CGFloat { s.frame.maxX }

    private func fullSize() -> CGSize {
        typealias V = NotchPanelView
        let inner = V.headerHeight + V.headerGap + V.listHeight
        return CGSize(width: width, height: inner + V.edge + V.topEdge)
    }

    // Windows include a transparent margin (`pad`) around the shape, so the glow isn't clipped.
    private func fullFrame(_ s: NSScreen) -> NSRect {
        let z = fullSize(), pad = NotchPanelView.pad, gap = NotchPanelView.floatGap
        return NSRect(x: right(s) - z.width - gap, y: bottom(s) - pad, width: z.width + gap, height: z.height + pad)
    }

    private func tabFrame(_ s: NSScreen) -> NSRect {
        let tab = NotchPanelView.tab, pad = NotchPanelView.pad
        return NSRect(x: right(s) - tab.width - pad, y: bottom(s) - pad, width: tab.width + pad, height: tab.height + 2 * pad)
    }

    // MARK: show / hide

    /// The tab lights up while the mouse is over it.
    private func updateHover() {
        let s = Self.screen()
        let tab = NotchPanelView.tab
        // 1 pt wider, so the very edge of the screen counts.
        let spot = NSRect(x: right(s) - tab.width, y: bottom(s), width: tab.width + 1, height: tab.height)
        let over = !shown && spot.contains(NSEvent.mouseLocation)
        if over != store.hover { store.hover = over }
    }

    /// A copy never opens the panel: a comet flies to the tab and it glows (or, if open, the list just grows).
    private func copied() {
        if shown { show(); return }
        let s = Self.screen()
        let end = CGPoint(x: right(s) - NotchPanelView.tab.width / 2, y: bottom(s) + NotchPanelView.tab.height / 2)
        var start = NSEvent.mouseLocation
        if !s.frame.contains(start) { start = CGPoint(x: s.frame.midX, y: s.frame.midY) }
        // The copy flies to the tab, and the tab glows when it lands.
        CopyFlight.run(on: s, from: start, to: end) { [weak self] in self?.store.pulse += 1 }
    }

    /// Opens (or refreshes) the panel; it stays until you click outside it.
    private func show() {
        guard let panel else { return }
        let s = Self.screen()
        collapseWork?.cancel(); collapseWork = nil
        store.panelSize = fullSize()
        panel.setFrame(fullFrame(s), display: true)     // window is full size first; the content animates inside it
        panel.orderFrontRegardless()
        if !shown {
            shown = true
            store.showSaved = false             // always opens on recent copies
            DispatchQueue.main.async { self.store.open = true }
        }
    }

    private func hide() {
        guard let panel, shown else { return }
        shown = false
        store.open = false
        ImagePreview.hide()
        // Once the shrink has played, make the window itself tab-sized so it stops covering the screen.
        let w = DispatchWorkItem { [weak self] in
            guard let self, !self.shown else { return }
            panel.setFrame(self.tabFrame(Self.screen()), display: true)
        }
        collapseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: w)
    }
}
