// SPDX-License-Identifier: MIT
import AppIntents
import ImageIO
import SwiftUI
import WidgetKit

@main
struct VRChatWidgets: WidgetBundle {
    var body: some Widget {
        PicturesWidget()
        PlayTimeWidget()
    }
}

// MARK: - Pictures

/// What the user chooses under Edit in the widget's menu.
enum PictureSource: String, AppEnum {
    case both, artwork, screenshots

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Pictures"
    static let caseDisplayRepresentations: [PictureSource: DisplayRepresentation] = [
        .both: "Artwork and My Screenshots",
        .artwork: "Artwork",
        .screenshots: "My Screenshots",
    ]
}

struct PicturesIntent: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Pictures"
    static let description = IntentDescription("Choose what the widget shows.")

    @Parameter(title: "Show", default: .both)
    var source: PictureSource
}

struct PicturesWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: WidgetData.picturesKind, intent: PicturesIntent.self,
                               provider: PicturesProvider()) { entry in
            PictureView(entry: entry)
        }
        .configurationDisplayName("Pictures")
        .description("Photos by VRChat players and your newest screenshots, a different one each hour. Edit the widget to choose.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
        .containerBackgroundRemovable(false)
    }
}

struct PictureEntry: TimelineEntry {
    var date: Date
    var picture: WidgetData.Picture?
    /// In place of a screenshot.
    var artwork: WidgetData.Artwork?
    var image: CGImage?
}

struct PicturesProvider: AppIntentTimelineProvider {
    private static let hour: TimeInterval = 3600
    private static let entriesPerTimeline = 8

    func placeholder(in context: Context) -> PictureEntry { PictureEntry(date: .now) }

    /// None if the widget shows only artworks. Without screenshots it always does.
    private static func pictures(for intent: PicturesIntent) -> [WidgetData.Picture] {
        intent.source == .artwork ? [] : WidgetData.pictures()
    }

    private enum Choice {
        case picture(WidgetData.Picture), artwork(WidgetData.Artwork)
    }

    /// In random order. Up to half are screenshots, so that a few do not get lost among the artworks.
    private static func mix(_ pictures: [WidgetData.Picture]) -> [Choice] {
        let pictures = pictures.shuffled().prefix(entriesPerTimeline / 2)
        let artworks = WidgetData.artworks.shuffled().prefix(entriesPerTimeline - pictures.count)
        return (pictures.map(Choice.picture) + artworks.map(Choice.artwork)).shuffled()
    }

    private static func entry(at date: Date, _ choice: Choice, filling size: CGSize) -> PictureEntry {
        switch choice {
        case .picture(let picture): entry(at: date, [picture], filling: size)
        case .artwork(let artwork): entry(at: date, artwork, filling: size)
        }
    }

    func snapshot(for intent: PicturesIntent, in context: Context) async -> PictureEntry {
        let pictures = Self.pictures(for: intent)
        if intent.source != .screenshots, let choice = Self.mix(pictures).first {
            return Self.entry(at: .now, choice, filling: context.displaySize)
        }
        return Self.entry(at: .now, pictures, filling: context.displaySize)
    }

    func timeline(for intent: PicturesIntent, in context: Context) async -> Timeline<PictureEntry> {
        let now = Date.now, pictures = Self.pictures(for: intent)
        guard intent.source == .screenshots, let newest = pictures.first else {
            // The launcher reloads the widget when there are new screenshots.
            let entries = Self.mix(pictures).enumerated().map { index, choice in
                Self.entry(at: now + Double(index) * Self.hour, choice, filling: context.displaySize)
            }
            return Timeline(entries: entries, policy: .after(now + Double(entries.count) * Self.hour))
        }
        // A new picture stays for its first hour.
        let start = min(newest.date, now)
        let hours = (now.timeIntervalSince(start) / Self.hour).rounded(.down)
        let changes = pictures.count > 1 ? Self.entriesPerTimeline : 1
        let entries = (0..<changes).map { index in
            let date = index == 0 ? now : start.addingTimeInterval((hours + Double(index)) * Self.hour)
            return Self.entry(at: date, pictures, filling: context.displaySize)
        }
        return Timeline(entries: entries, policy: pictures.count > 1 ? .atEnd : .never)
    }

    static func entry(at date: Date, _ pictures: [WidgetData.Picture], filling size: CGSize) -> PictureEntry {
        let hours = pictures.first.map { Int(max(0, date.timeIntervalSince($0.date)) / hour) } ?? 0
        // A picture that cannot be read is skipped.
        for offset in pictures.indices {
            let picture = pictures[(hours + offset) % pictures.count]
            if let image = autoreleasepool(invoking: { image(picture.copy, filling: size) }) {
                return PictureEntry(date: date, picture: picture, image: image)
            }
        }
        return entry(at: date, WidgetData.artworks.randomElement(), filling: size)
    }

    private static func entry(at date: Date, _ artwork: WidgetData.Artwork?, filling size: CGSize) -> PictureEntry {
        guard let artwork else { return PictureEntry(date: date) }
        // The launcher saves them in its folder. The extension's own are for the time before that.
        let folders = [WidgetData.artworksFolder, Bundle.main.resourceURL?.appending(path: "Artworks")].compactMap(\.self)
        let image = folders.lazy.compactMap { folder in
            autoreleasepool { Self.image(folder.appending(path: "\(artwork.id).jpg"), filling: size) }
        }.first
        return PictureEntry(date: date, artwork: image == nil ? nil : artwork, image: image)
    }

    /// The picture, no larger than it needs to be to fill the widget on a Retina display.
    private static func image(_ url: URL, filling size: CGSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat, height > 0 else { return nil }
        let scale = min(1, 2 * max(size.width / width, size.height / height))
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(3000, (max(width, height) * scale).rounded(.up)),
        ] as CFDictionary)
    }
}

struct PictureView: View {
    var entry: PictureEntry

    var body: some View {
        Group {
            if let image = entry.image {
                // The clear color takes the widget's size. The picture alone would exceed it.
                Color.clear
                    .overlay {
                        Image(decorative: image, scale: 2)
                            .resizable()
                            .widgetAccentedRenderingMode(.fullColor)
                            .scaledToFill()
                    }
                    .clipped()
                    .overlay(alignment: .bottomLeading) { credit }
                    .accessibilityElement()
                    .accessibilityLabel(label)
                    .widgetURL(entry.picture?.link ?? entry.artwork?.link)
            } else {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.title)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("No VRChat pictures")
            }
        }
        .containerBackground(.background, for: .widget)
    }

    /// The license of the artworks asks for the photographer's name. The click leads to the rest.
    @ViewBuilder private var credit: some View {
        if let artwork = entry.artwork {
            Text("Photo by \(artwork.photographer)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 2)
                .padding(.horizontal, 14)
                .padding(.bottom, 11)
                .padding(.top, 24)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .top, endPoint: .bottom))
        }
    }

    private var label: String {
        if let artwork = entry.artwork { return "VRChat photo by \(artwork.photographer)" }
        guard let picture = entry.picture else { return "VRChat picture" }
        return "VRChat picture, \(picture.date.formatted(date: .long, time: .shortened))"
    }
}

// MARK: - Play time

struct PlayTimeWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetData.playTimeKind, provider: PlayTimeProvider()) { entry in
            PlayTimeView(entry: entry)
        }
        .configurationDisplayName("Play Calendar")
        .description("How long you played VRChat each day. A stronger color means more time.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct PlayTimeEntry: TimelineEntry {
    var date: Date
    /// By day, as in `WidgetData.playTime`.
    var playTime: [String: Int]
}

struct PlayTimeProvider: TimelineProvider {
    func placeholder(in context: Context) -> PlayTimeEntry { PlayTimeEntry(date: .now, playTime: [:]) }

    func getSnapshot(in context: Context, completion: @escaping (PlayTimeEntry) -> Void) {
        let playTime = Self.playTime()
        completion(PlayTimeEntry(date: .now, playTime: playTime.isEmpty && context.isPreview ? Self.sample : playTime))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PlayTimeEntry>) -> Void) {
        // The launcher reloads the widget during and after play. Otherwise only a new day changes it.
        let now = Date.now, calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now + 86400
        completion(Timeline(entries: [PlayTimeEntry(date: now, playTime: Self.playTime())], policy: .after(tomorrow)))
    }

    private static func playTime() -> [String: Int] { (try? WidgetData.playTime()) ?? [:] }

    /// Shown only in the widget gallery, before the first play.
    private static var sample: [String: Int] {
        let minutes = [135, 0, 80, 0, 0, 190, 300, 45, 30, 0, 0, 100, 260, 0, 0, 50, 0, 150, 75]
        return Dictionary(uniqueKeysWithValues: (0..<250).compactMap { day in
            Calendar.current.date(byAdding: .day, value: -day, to: .now)
                .map { (WidgetData.day($0), 60 * minutes[(day * day / 5 + day) % minutes.count]) }
        })
    }
}

struct PlayTimeView: View {
    @Environment(\.widgetFamily) private var family
    var entry: PlayTimeEntry

    var body: some View {
        GeometryReader { geometry in
            let layout = PlayCalendar(size: geometry.size, showsMonths: family != .systemSmall, today: entry.date)
            let times = layout.days.map { entry.playTime[WidgetData.day($0)] ?? 0 }
            let played = times.count { $0 > 0 }, days = played == 1 ? "1 day" : "\(played) days"
            let today = entry.playTime[WidgetData.day(entry.date)] ?? 0, total = times.reduce(0, +)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(Self.time(today, .narrow)) today")
                        .font(.headline)
                    Spacer(minLength: 4)
                    if family != .systemSmall {
                        Text("\(Self.time(total, .narrow)) in \(days)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(height: PlayCalendar.headerHeight, alignment: .top)
                PlayWeeks(layout: layout, playTime: entry.playTime)
            }
            .accessibilityElement()
            .accessibilityLabel("VRChat play time")
            .accessibilityValue("""
                \(Self.time(today, .wide)) today. In the last \(layout.weeks.count) weeks, \
                \(Self.time(total, .wide)) in \(days).
                """)
        }
        .containerBackground(.background, for: .widget)
    }

    /// In hours and minutes. Less than a minute counts as one.
    private static func time(_ seconds: Int, _ width: Duration.UnitsFormatStyle.UnitWidth) -> String {
        Duration.seconds((seconds + 59) / 60 * 60).formatted(.units(allowed: [.hours, .minutes], width: width))
    }
}

/// Weeks as columns, as many as fit, ending with the current one.
struct PlayCalendar {
    static let headerHeight: CGFloat = 24
    static let monthHeight: CGFloat = 14
    /// The space between two days, as a part of `pitch`.
    static let gap: CGFloat = 0.18

    var showsMonths: Bool
    /// The distance from one day to the next.
    var pitch: CGFloat
    /// Each week's first day, oldest first.
    private(set) var weeks: [Date] = []
    private var today: Date

    init(size: CGSize, showsMonths: Bool, today: Date) {
        self.showsMonths = showsMonths
        self.today = today
        let height = size.height - Self.headerHeight - (showsMonths ? Self.monthHeight : 0)
        let fitting = max(1, height / 7)
        // Whole weeks from edge to edge. The last has no space after it.
        let columns = max(1, Int((size.width / fitting + Self.gap).rounded(.up)))
        pitch = min(fitting, size.width / (CGFloat(columns) - Self.gap))
        let calendar = Calendar.current
        guard let week = calendar.dateInterval(of: .weekOfYear, for: today)?.start else { return }
        weeks = (0..<columns).reversed().compactMap { calendar.date(byAdding: .weekOfYear, value: -$0, to: week) }
    }

    var days: [Date] { weeks.flatMap(days(from:)) }

    /// The days of a week up to today.
    func days(from start: Date) -> [Date] {
        (0..<7).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: start) }.filter { $0 <= today }
    }

    /// The month above a week: the first week, and each that has a month's first day.
    func month(above index: Int) -> String? {
        let calendar = Calendar.current
        func newMonth(_ start: Date) -> Date? { days(from: start).first { calendar.component(.day, from: $0) == 1 } }
        if let first = newMonth(weeks[index]) {
            // A label needs the space of three weeks.
            return index + 2 < weeks.count ? first.formatted(.dateTime.month(.abbreviated)) : nil
        }
        guard index == 0, !weeks.dropFirst().prefix(2).contains(where: { newMonth($0) != nil }) else { return nil }
        return weeks[0].formatted(.dateTime.month(.abbreviated))
    }
}

struct PlayWeeks: View {
    var layout: PlayCalendar
    var playTime: [String: Int]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(layout.weeks.enumerated()), id: \.offset) { index, start in
                VStack(spacing: 0) {
                    if layout.showsMonths {
                        Color.clear
                            .frame(height: PlayCalendar.monthHeight)
                            .overlay(alignment: .topLeading) {
                                if let month = layout.month(above: index) {
                                    Text(month)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                }
                            }
                    }
                    ForEach(layout.days(from: start), id: \.self) { day in
                        DayCell(seconds: playTime[WidgetData.day(day)] ?? 0, size: layout.pitch * (1 - PlayCalendar.gap))
                            .frame(width: layout.pitch, height: layout.pitch, alignment: .topLeading)
                    }
                }
                .frame(width: layout.pitch)
            }
        }
    }
}

struct DayCell: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode
    var seconds: Int
    var size: CGFloat

    /// One hue, further from the background with more time: up to 1, 2 and 4 hours, and more.
    private static let light: [UInt32] = [0x84b9f3, 0x338ced, 0x1b64be, 0x0e3d7e]
    private static let dark: [UInt32] = [0x1757ac, 0x257de0, 0x6aabf1, 0xb6d5f8]
    /// Where macOS replaces the colors, only opacity remains.
    private static let opacities = [0.35, 0.55, 0.78, 1]

    private var level: Int { [1, 2, 4].count { seconds >= $0 * 3600 } }

    private var style: Color {
        guard seconds > 0 else { return .primary.opacity(0.09) }
        guard renderingMode == .fullColor else { return .primary.opacity(Self.opacities[level]) }
        let hex = (colorScheme == .dark ? Self.dark : Self.light)[level]
        return Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(style)
            .frame(width: size, height: size)
            .widgetAccentable(seconds > 0)
    }
}
