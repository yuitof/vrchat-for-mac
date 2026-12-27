// SPDX-License-Identifier: MIT
//
// The small app that opens when the picture widget is clicked (ADR-0062): the user's screenshots, the
// artworks, and what the widget shows. It is an app of its own, so that it never starts VRChat.

import AppKit
import QuickLookThumbnailing
import SwiftUI

enum ViewerTab: String, CaseIterable {
    case screenshots = "Screenshots"
    case artwork = "Artwork"
}

struct ViewerItem: Identifiable, Equatable {
    var id: String
    var url: URL
    /// The photographer or the date.
    var caption: String
    var time: String?
    var label: String
    var page: URL?
}

@MainActor
final class ViewerModel: ObservableObject {
    @Published var tab = ViewerTab.screenshots {
        didSet { if tab != oldValue { dismiss() } }
    }
    @Published private(set) var screenshots: [ViewerItem] = []
    @Published private(set) var artworks: [ViewerItem] = []
    @Published private(set) var opened: ViewerItem.ID?
    /// The opened picture is large. It grows out of its tile, and shrinks back before it closes.
    @Published private(set) var isExpanded = false
    /// Where each tile is in the window. Scrolling changes it often, so it redraws nothing.
    var tileFrames: [ViewerItem.ID: CGRect] = [:]
    /// The picture the user clicked in the widget.
    @Published private(set) var clicked: ViewerItem.ID?
    @Published var settings = WidgetData.Settings.load() {
        didSet { if settings != oldValue { saveSettings() } }
    }
    @Published var settingsError: String?
    /// The times the user chose, the last one first.
    @Published private(set) var recentIntervals = (UserDefaults.standard.array(forKey: recentIntervalsKey) as? [Int] ?? [])
        .filter(WidgetData.Settings.intervals.contains)
    private static let recentIntervalsKey = "recentIntervals"
    private var update: Task<Void, Never>?

    var items: [ViewerItem] { tab == .screenshots ? screenshots : artworks }

    func reload() {
        let bundle = Bundle(url: WidgetData.launcherURL)?.bundleIdentifier
        let folders = Screenshot.resolve(Screenshot.folders(bundle.flatMap(UserDefaults.init(suiteName:)) ?? .standard))
        Task {
            let found = await Task.detached { Screenshot.list(in: folders) }.value
            screenshots = found.map { picture in
                let date = picture.taken.formatted(date: .abbreviated, time: .omitted)
                let time = picture.taken.formatted(date: .omitted, time: .shortened)
                return ViewerItem(id: picture.id, url: picture.url, caption: date, time: time,
                                  label: "Screenshot, \(date), \(time)")
            }
        }
        let (folder, list) = WidgetData.artworks()
        artworks = list.map {
            ViewerItem(id: $0.id, url: folder.appending(path: $0.file), caption: $0.photographer,
                       label: "Photo by \($0.photographer)", page: $0.page)
        }
    }

    /// The link names a copy or an artwork that this app knows, not a path or a page.
    func show(_ link: String) {
        if let artwork = WidgetData.artworks().list.first(where: { $0.link?.absoluteString == link }) {
            tab = .artwork
            clicked = artwork.id
        } else if let picture = WidgetData.pictures().first(where: { $0.link?.absoluteString == link }) {
            tab = .screenshots
            clicked = URL(filePath: picture.original).path
        }
        dismiss()
    }

    func open(_ id: ViewerItem.ID) { opened = id }

    func expand() {
        withAnimation(.spring(duration: 0.42, bounce: 0.14)) { isExpanded = true }
    }

    func close() {
        guard isExpanded else { return }
        withAnimation(.spring(duration: 0.34, bounce: 0)) {
            isExpanded = false
        } completion: {
            if !self.isExpanded { self.opened = nil }
        }
    }

    /// Without the animation, because the tile may not be there anymore.
    private func dismiss() {
        opened = nil
        isExpanded = false
    }

    func step(_ offset: Int) {
        guard isExpanded, let index = items.firstIndex(where: { $0.id == opened }),
              items.indices.contains(index + offset) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { opened = items[index + offset].id }
    }

    func canStep(_ offset: Int) -> Bool {
        items.firstIndex { $0.id == opened }.map { items.indices.contains($0 + offset) } ?? false
    }

    /// Nil keeps one picture.
    func change(every minutes: Int?) {
        var settings = settings
        settings.changes = minutes != nil
        if let minutes {
            settings.interval = minutes
            recentIntervals = Array(([minutes] + recentIntervals.filter { $0 != minutes }).prefix(6))
            UserDefaults.standard.set(recentIntervals, forKey: Self.recentIntervalsKey)
        }
        self.settings = settings
    }

    /// The widget shows this picture and no other.
    func keep(_ item: ViewerItem) {
        var settings = settings
        settings.kept = item.id
        settings.changes = false
        self.settings = settings
    }

    func isKept(_ item: ViewerItem) -> Bool { !settings.changes && settings.kept == item.id }

    private func saveSettings() {
        do {
            try settings.save()
            settingsError = nil
        } catch {
            settingsError = error.localizedDescription
            return
        }
        update?.cancel()
        update = Task {
            // The user may still be choosing.
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { updateWidgets() }
        }
    }

    /// macOS lets only VRChat.app reload its widgets, so its program does it, without a window.
    func updateWidgets(fetchingArtworks: Bool = false) {
        let process = Process()
        process.executableURL = WidgetData.launcherURL.appending(path: "Contents/MacOS/VRChatForMac")
        process.arguments = ["--update-widgets"] + (fetchingArtworks ? ["--fetch-artworks"] : [])
        process.terminationHandler = { _ in
            if fetchingArtworks { Task { @MainActor in self.reload() } }
        }
        do { try process.run() } catch { NSLog("Could not update the widgets. %@", error.localizedDescription) }
    }
}

/// The guest wrote the screenshots, so this app never decodes them. macOS does, in a process of its own.
@MainActor
enum Thumbnails {
    private static let cache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 256 << 20
        return cache
    }()

    /// Wide enough that a 16:9 picture fills a tile's height.
    static let tileSize = CGSize(width: 260, height: 260)

    private static func key(_ url: URL, _ size: CGSize, _ scale: CGFloat) -> NSString {
        "\(url.path)|\(Int(size.width))x\(Int(size.height))@\(scale)" as NSString
    }

    /// The image a tile already shows.
    static func tile(_ url: URL, scale: CGFloat) -> CGImage? { cache.object(forKey: key(url, tileSize, scale)) }

    static func image(_ url: URL, fitting size: CGSize, scale: CGFloat) async -> CGImage? {
        let key = key(url, size, scale)
        if let image = cache.object(forKey: key) { return image }
        let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: scale, representationTypes: .thumbnail)
        let image = await withTaskCancellationHandler {
            try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage
        } onCancel: {
            QLThumbnailGenerator.shared.cancel(request)
        }
        if let image { cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height) }
        return image
    }
}

struct ViewerView: View {
    nonisolated static let space = "viewer"
    static let background = NSColor(white: 0.09, alpha: 1)
    private static let barHeight: CGFloat = 52
    @ObservedObject var model: ViewerModel
    @State private var choosesTime = false

    var body: some View {
        ZStack {
            Color(Self.background).ignoresSafeArea()
            grid
                .scrollEdgeEffectHidden()
                .opacity(model.isExpanded ? 0 : 1)
                .allowsHitTesting(model.opened == nil)
                .accessibilityHidden(model.opened != nil)
            if let item = model.items.first(where: { $0.id == model.opened }) {
                PictureDetail(model: model, item: item)
            }
        }
        .coordinateSpace(.named(Self.space))
        .toolbar {
            ToolbarItem(placement: .navigation) {
                if model.isExpanded {
                    Button("Back", systemImage: "chevron.left") { model.close() }
                        .help("Back to all pictures")
                }
            }
            ToolbarItem(placement: .principal) {
                Picker("Pictures", selection: $model.tab) {
                    ForEach(ViewerTab.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItem(placement: .primaryAction) {
                WidgetMenu(model: model) { choosesTime = true }
            }
        }
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .sheet(isPresented: $choosesTime) { IntervalSheet(model: model) }
        .alert("Could Not Save the Widget's Settings", isPresented: Binding { model.settingsError != nil } set: { _ in
            model.settingsError = nil
        }) {} message: { Text(model.settingsError ?? "") }
        // With the bar, the window's smallest size is the Clock app's, 600 by 640.
        .frame(minWidth: 600, minHeight: 640 - Self.barHeight)
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var grid: some View {
        if model.items.isEmpty {
            ContentUnavailableView(
                model.tab == .screenshots ? "No Screenshots" : "No Artwork", systemImage: "photo.on.rectangle.angled",
                description: Text(model.tab == .screenshots ? "Pictures you take with the camera in VRChat appear here." : ""))
        } else {
            GeometryReader { geometry in
                ScrollViewReader { reader in
                    ScrollView {
                        let layout = TileColumns(width: geometry.size.width)
                        LazyVGrid(columns: layout.columns, spacing: 40) {
                            ForEach(model.items) { item in
                                PictureTile(model: model, item: item) {
                                    model.open(item.id)
                                }
                                .onGeometryChange(for: CGRect.self) { geometry in
                                    // The picture is the square at the top, above the caption.
                                    let frame = geometry.frame(in: .named(Self.space))
                                    return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: frame.width)
                                } action: { model.tileFrames[item.id] = $0 }
                                .id(item.id)
                            }
                        }
                        .padding(.vertical, 28)
                        .frame(maxWidth: .infinity)
                    }
                    .id(model.tab)
                    .onAppear { scroll(reader) }
                    .onChange(of: model.clicked) { scroll(reader) }
                    .onChange(of: model.opened) { last, now in
                        // Another picture is open, so closing it needs its tile.
                        if last != nil, let now { reader.scrollTo(now) }
                    }
                }
            }
        }
    }

    private func scroll(_ reader: ScrollViewProxy) {
        guard let clicked = model.clicked, model.items.contains(where: { $0.id == clicked }) else { return }
        reader.scrollTo(clicked, anchor: .center)
    }
}

/// Blurs the part of a picture that is under the bar. macOS's own effect would give the bar another color
/// than the window's.
struct BlurUnderBar: ViewModifier {
    /// Below the bar, where the blur ends.
    nonisolated private static let fade: CGFloat = 18
    /// More than a tile's height.
    nonisolated private static let reach: CGFloat = 400

    func body(content: Content) -> some View {
        content
            .mask { edge(above: .clear, below: .black) }
            .overlay {
                content
                    .visualEffect { content, geometry in
                        let isNear = Self.top(geometry) < Self.fade
                        return content.blur(radius: isNear ? 12 : 0).opacity(isNear ? 0.6 : 0)
                    }
                    .mask { edge(above: .black, below: .clear) }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }

    /// The viewer's coordinates begin under the bar.
    nonisolated private static func top(_ geometry: GeometryProxy) -> CGFloat {
        geometry.frame(in: .named(ViewerView.space)).minY
    }

    private func edge(above: Color, below: Color) -> some View {
        Color.clear.overlay(alignment: .top) {
            VStack(spacing: 0) {
                above.frame(height: Self.reach)
                LinearGradient(colors: [above, below], startPoint: .top, endPoint: .bottom).frame(height: Self.fade)
                below.frame(height: Self.reach)
            }
            // The blur and the ring around the clicked picture are wider than the picture.
            .padding(.horizontal, -30)
            .fixedSize(horizontal: false, vertical: true)
            .visualEffect { content, geometry in content.offset(y: -Self.top(geometry) - Self.reach) }
        }
    }
}

/// As many tiles of one size as fit. The rest of the width goes between them, and half as much to each edge.
struct TileColumns {
    private static let smallestGap: CGFloat = 44
    var columns: [GridItem]

    init(width: CGFloat) {
        let count = max(1, Int(width / (PictureTile.side + Self.smallestGap)))
        let gap = max(0, width / CGFloat(count) - PictureTile.side)
        columns = Array(repeating: GridItem(.fixed(PictureTile.side), spacing: gap), count: count)
    }
}

struct PictureTile: View {
    @ObservedObject var model: ViewerModel
    var item: ViewerItem
    var open: () -> Void
    @Environment(\.displayScale) private var scale
    @State private var image: CGImage?
    @State private var failed = false
    @State private var isHovered = false

    static let side: CGFloat = 136
    static let cornerRadius: CGFloat = 26
    private static let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

    var body: some View {
        VStack(spacing: 8) {
            Button(action: open) {
                Color.white.opacity(0.07)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let image {
                            Image(decorative: image, scale: scale).resizable().scaledToFill()
                        } else if failed {
                            Image(systemName: "photo.badge.exclamationmark").font(.title).foregroundStyle(.secondary)
                        }
                    }
                    .clipShape(Self.shape)
                    .overlay { Self.shape.strokeBorder(.white.opacity(isHovered ? 0.35 : 0.08)) }
                    .overlay {
                        if item.id == model.clicked { Self.shape.inset(by: -4).stroke(Color.accentColor, lineWidth: 2.5) }
                    }
                    .modifier(BlurUnderBar())
                    .contentShape(Self.shape)
            }
            .buttonStyle(.plain)
            // The large picture has left its tile.
            .opacity(item.id == model.opened ? 0 : 1)
            .onHover { isHovered = $0 }
            .accessibilityLabel(item.label)
            VStack(spacing: 1) {
                Text(item.caption).font(.callout.weight(.medium))
                if let time = item.time { Text(time).font(.caption).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .modifier(BlurUnderBar())
            .accessibilityHidden(true)
        }
        .contextMenu { PictureActions(model: model, item: item) }
        .task(id: item.url) {
            image = await Thumbnails.image(item.url, fitting: Thumbnails.tileSize, scale: scale)
            failed = image == nil && !Task.isCancelled
        }
    }
}

struct PictureActions: View {
    @ObservedObject var model: ViewerModel
    var item: ViewerItem

    var body: some View {
        Button("Show in Widget") { model.keep(item) }
            .disabled(model.isKept(item))
        Divider()
        if let page = item.page {
            Link("Open on Knowbody Online", destination: page)
        } else {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Button("Open") { NSWorkspace.shared.open(item.url) }
        }
    }
}

struct PictureDetail: View {
    @ObservedObject var model: ViewerModel
    var item: ViewerItem

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                LargePicture(model: model, item: item)
                    .id(item.id)
                    .transition(.opacity)
            }
            HStack(spacing: 16) {
                Button("Previous", systemImage: "chevron.left") { model.step(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(!model.canStep(-1))
                VStack(spacing: 2) {
                    Text(item.page == nil ? [item.caption, item.time].compactMap(\.self).joined(separator: ", ") : item.label)
                        .font(.headline)
                    HStack(spacing: 4) {
                        if let page = item.page {
                            Link("Knowbody Online", destination: page)
                            Text("·").foregroundStyle(.secondary)
                            Link("CC BY-SA 4.0", destination: URL(string: "https://creativecommons.org/licenses/by-sa/4.0/")!)
                        } else {
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
                        }
                        Text("·").foregroundStyle(.secondary)
                        if model.isKept(item) {
                            Text("In Widget").foregroundStyle(.secondary)
                        } else {
                            Button("Show in Widget") { model.keep(item) }
                                .help("The widget shows this picture and does not change")
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                .frame(minWidth: 200)
                Button("Next", systemImage: "chevron.right") { model.step(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(!model.canStep(1))
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            .controlSize(.large)
            .opacity(model.isExpanded ? 1 : 0)
        }
        .padding(20)
        .background {
            Button("Back") { model.close() }.keyboardShortcut(.cancelAction).hidden()
        }
        .contextMenu { PictureActions(model: model, item: item) }
        .onAppear { model.expand() }
    }
}

/// Grows from its tile's rounded square to the whole picture. With Reduce Motion it only fades.
struct LargePicture: View {
    @ObservedObject var model: ViewerModel
    var item: ViewerItem
    @Environment(\.displayScale) private var scale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var loaded: CGImage?
    @State private var failed = false

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                if let image = loaded ?? Thumbnails.tile(item.url, scale: scale) {
                    let frame = frame(of: image, in: geometry)
                    Image(decorative: image, scale: scale).resizable().scaledToFill()
                        .frame(width: frame.width, height: frame.height)
                        .clipShape(RoundedRectangle(cornerRadius: isSmall ? PictureTile.cornerRadius : 12, style: .continuous))
                        .position(x: frame.midX, y: frame.midY)
                } else if failed {
                    ContentUnavailableView("Could Not Open the Picture", systemImage: "photo.badge.exclamationmark")
                }
            }
            .opacity(reduceMotion && !model.isExpanded ? 0 : 1)
            .frame(width: geometry.size.width, height: geometry.size.height)
            .task(id: Request(width: Self.step(geometry.size.width), height: Self.step(geometry.size.height))) {
                let size = CGSize(width: Self.step(geometry.size.width), height: Self.step(geometry.size.height))
                let new = await Thumbnails.image(item.url, fitting: size, scale: scale)
                guard !Task.isCancelled else { return }
                loaded = new
                failed = new == nil
            }
        }
        .accessibilityElement()
        .accessibilityLabel(item.label)
    }

    private var isSmall: Bool { !model.isExpanded && !reduceMotion }

    private func frame(of image: CGImage, in geometry: GeometryProxy) -> CGRect {
        if isSmall, let tile = model.tileFrames[item.id] {
            let origin = geometry.frame(in: .named(ViewerView.space)).origin
            return tile.offsetBy(dx: -origin.x, dy: -origin.y)
        }
        let area = geometry.size, width = CGFloat(image.width), height = CGFloat(image.height)
        let factor = min(area.width / width, area.height / height)
        let size = CGSize(width: width * factor, height: height * factor)
        return CGRect(x: (area.width - size.width) / 2, y: (area.height - size.height) / 2, width: size.width, height: size.height)
    }

    private struct Request: Equatable {
        var width, height: CGFloat
    }

    /// Resizing the window asks for a new image only now and then.
    private static func step(_ length: CGFloat) -> CGFloat { max(200, (length / 200).rounded(.up) * 200) }
}

/// What the widget shows and how often it changes.
struct WidgetMenu: View {
    @ObservedObject var model: ViewerModel
    var chooseTime: () -> Void
    private static let presets = [5, 10, 15, 20, 30, 45, 60, 120, 360, 720]

    var body: some View {
        Menu("Widget", systemImage: "slider.horizontal.3") {
            Section("Show in Widget") {
                Picker("Show in Widget", selection: source) {
                    Text("Artwork and Screenshots").tag(WidgetData.Settings.Source.both)
                    Text("Screenshots").tag(WidgetData.Settings.Source.screenshots)
                    Text("Artwork").tag(WidgetData.Settings.Source.artwork)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Divider()
            if model.settings.source == .screenshots {
                Picker("Order", selection: $model.settings.order) {
                    Text("Newest First").tag(WidgetData.Settings.Order.newest)
                    Text("Random").tag(WidgetData.Settings.Order.random)
                }
                .pickerStyle(.menu)
            }
            Section("Change Every") {
                Button("Custom Time…", action: chooseTime)
                Menu("Presets") { ForEach(Self.presets, id: \.self, content: time) }
                Toggle("Never", isOn: Binding { !model.settings.changes } set: { _ in model.change(every: nil) })
            }
            Section("Recents") { ForEach(recents, id: \.self, content: time) }
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Widget")
        .help("Choose what the widget shows")
    }

    /// Always with the current time, which has a check mark.
    private var recents: [Int] {
        let current = model.settings.interval
        return model.recentIntervals.contains(current) ? model.recentIntervals : [current] + model.recentIntervals
    }

    private func time(_ minutes: Int) -> some View {
        Toggle(Duration.seconds(minutes * 60).formatted(.units(allowed: [.hours, .minutes], width: .wide)), isOn: Binding {
            model.settings.changes && model.settings.interval == minutes
        } set: { _ in model.change(every: minutes) })
    }

    /// Another source ends the choice of one picture.
    private var source: Binding<WidgetData.Settings.Source> {
        Binding { model.settings.source } set: { source in
            var settings = model.settings
            settings.source = source
            settings.kept = nil
            model.settings = settings
        }
    }
}

struct IntervalSheet: View {
    @ObservedObject var model: ViewerModel
    @Environment(\.dismiss) private var dismiss
    @State private var minutes = 0

    var body: some View {
        VStack(spacing: 0) {
            IntervalField(minutes: $minutes)
            Text("The widget changes its picture this often, every 5 minutes at most.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 14)
                .padding(.bottom, 24)
            HStack(spacing: 12) {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Set") {
                    model.change(every: minutes)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .tint(.green)
                .disabled(!WidgetData.Settings.intervals.contains(minutes))
            }
            .controlSize(.large)
        }
        .padding(20)
        .frame(width: 460)
        .onAppear { minutes = model.settings.interval }
    }
}

/// Hours and minutes like in the Clock app's timers: click a number, then type or use the arrow keys.
struct IntervalField: View {
    private enum Part { case hours, minutes }

    @Binding var minutes: Int
    @FocusState private var focus: Part?

    var body: some View {
        HStack(alignment: .bottom, spacing: 2) {
            number(.hours, "hr")
            Text(":").font(Self.font).padding(.bottom, 5)
            number(.minutes, "min")
        }
        .onAppear { focus = .minutes }
    }

    private static let font = Font.system(size: 56, weight: .thin).monospacedDigit()

    private subscript(_ part: Part) -> Int {
        get { part == .hours ? minutes / 60 : minutes % 60 }
        nonmutating set { minutes = part == .hours ? newValue * 60 + minutes % 60 : minutes / 60 * 60 + newValue }
    }

    private func number(_ part: Part, _ label: String) -> some View {
        let value = self[part]
        return VStack(spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(String(format: "%02d", value))
                .font(Self.font)
                .padding(.horizontal, 6)
                .background(Color.accentColor.opacity(focus == part ? 0.35 : 0), in: .rect(cornerRadius: 10))
                .contentShape(.rect)
                .focusable(interactions: .edit)
                .focused($focus, equals: part)
                .focusEffectDisabled()
                .onTapGesture { focus = part }
                .onKeyPress(phases: [.down, .repeat]) { press(part, $0) }
        }
        .accessibilityElement()
        .accessibilityLabel(part == .hours ? "Hours" : "Minutes")
        .accessibilityValue("\(value)")
        .accessibilityAdjustableAction { step(part, $0 == .increment ? 1 : -1) }
    }

    private func press(_ part: Part, _ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .upArrow: step(part, 1)
        case .downArrow: step(part, -1)
        case .leftArrow: focus = .hours
        case .rightArrow: focus = .minutes
        case .delete: self[part] /= 10
        default:
            guard let digit = press.characters.first?.wholeNumberValue, press.modifiers.subtracting(.numericPad).isEmpty else {
                return .ignored
            }
            let typed = self[part] * 10 + digit
            self[part] = typed < Self.count(part) ? typed : digit
        }
        return .handled
    }

    private func step(_ part: Part, _ offset: Int) {
        self[part] = (self[part] + offset + Self.count(part)) % Self.count(part)
    }

    private static func count(_ part: Part) -> Int { part == .hours ? 24 : 60 }
}

@MainActor
final class ViewerDelegate: NSObject, NSApplicationDelegate {
    private let model = ViewerModel()
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        let view = NSHostingView(rootView: ViewerView(model: model))
        view.sceneBridgingOptions = [.toolbars]
        view.sizingOptions = .minSize
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 640),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "VRChat Pictures"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.appearance = NSAppearance(named: .darkAqua)
        window.backgroundColor = ViewerView.background
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.center()
        window.setFrameAutosaveName("Pictures")
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate()
        model.updateWidgets(fetchingArtworks: true)
    }

    func applicationDidBecomeActive(_ notification: Notification) { model.reload() }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let link = urls.last?.absoluteString { model.show(link) }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    @objc private func showTab(_ item: NSMenuItem) { model.tab = ViewerTab.allCases[item.tag] }

    private func installMenu() {
        let menu = NSMenu()
        func add(_ title: String) -> NSMenu {
            let item = NSMenuItem(), submenu = NSMenu(title: title)
            item.submenu = submenu
            menu.addItem(item)
            return submenu
        }
        let app = add("VRChat Pictures")
        app.addItem(withTitle: "Hide VRChat Pictures", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit VRChat Pictures", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        add("File").addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let view = add("View")
        for (index, tab) in ViewerTab.allCases.enumerated() {
            let item = view.addItem(withTitle: tab.rawValue, action: #selector(showTab(_:)), keyEquivalent: "\(index + 1)")
            item.target = self
            item.tag = index
        }
        let window = add("Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.mainMenu = menu
        NSApp.windowsMenu = window
    }
}

@main
enum Viewer {
    @MainActor static func main() {
        let delegate = ViewerDelegate()
        NSApplication.shared.delegate = delegate
        NSApp.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { NSApp.run() }
    }
}
