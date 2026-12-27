// SPDX-License-Identifier: MIT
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

struct PicturesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetData.picturesKind, provider: PicturesProvider()) { entry in
            PictureView(entry: entry)
        }
        .configurationDisplayName("Pictures")
        .description("Photos by VRChat players and your newest screenshots. Click the widget to see them all and to choose what it shows.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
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

struct PicturesProvider: TimelineProvider {
    /// macOS asks for a new timeline only a few dozen times a day. With a short interval, the pictures of one come
    /// again and again until then.
    private static let shortestTimeline: TimeInterval = 40 * 60

    /// Up to 20, but large ones take much more memory.
    private static func count(_ interval: Int, in context: Context) -> Int {
        context.family == .systemLarge ? 8 : min(max(Int(shortestTimeline) / interval, 8), 20)
    }

    func placeholder(in context: Context) -> PictureEntry { PictureEntry(date: .now) }

    private enum Choice {
        case picture(WidgetData.Picture), artwork(WidgetData.Artwork)
    }

    /// The next pictures, one for each interval. The launcher reloads the widget when there are new
    /// screenshots, and the viewer when the user changes the settings.
    private static func choices(_ settings: WidgetData.Settings, count: Int, at date: Date) -> [Choice] {
        if !settings.changes { return kept(settings).map { [$0] } ?? [] }
        let artworks = WidgetData.artworks().list.shuffled()
        let pictures = settings.source == .artwork ? [] : WidgetData.pictures()
        guard let newest = pictures.first else { return artworks.prefix(count).map(Choice.artwork) }
        if settings.source == .screenshots {
            guard settings.order == .newest else {
                return pictures.shuffled().prefix(count).map(Choice.picture)
            }
            // A new picture comes first, then older ones.
            let start = max(newest.date, settings.saved)
            let step = Int(max(0, date.timeIntervalSince(start)) / Double(settings.interval))
            return (0..<min(count, pictures.count)).map { .picture(pictures[(step + $0) % pictures.count]) }
        }
        // Up to half are screenshots, so that a few do not get lost among the artworks.
        let mine = pictures.shuffled().prefix(count / 2)
        return (mine.map(Choice.picture) + artworks.prefix(count - mine.count).map(Choice.artwork)).shuffled()
    }

    /// The one picture of a widget that never changes: the user's choice, or one that stays the same until
    /// the settings change.
    private static func kept(_ settings: WidgetData.Settings) -> Choice? {
        let artworks = WidgetData.artworks().list, pictures = WidgetData.pictures()
        if let picture = pictures.first(where: { $0.original == settings.kept }) { return .picture(picture) }
        if let artwork = artworks.first(where: { $0.id == settings.kept }) { return .artwork(artwork) }
        if settings.source == .screenshots, settings.order == .newest, let newest = pictures.first { return .picture(newest) }
        var all: [Choice] = settings.source == .artwork ? [] : pictures.map(Choice.picture)
        if settings.source != .screenshots || all.isEmpty { all += artworks.map(Choice.artwork) }
        guard !all.isEmpty else { return nil }
        return all[Int(max(0, settings.saved.timeIntervalSinceReferenceDate)) % all.count]
    }

    private static func entry(at date: Date, _ choice: Choice?, filling size: CGSize) -> PictureEntry {
        switch choice {
        case .picture(let picture):
            if let image = image(picture.copy, filling: size) {
                return PictureEntry(date: date, picture: picture, image: image)
            }
            // It cannot be read, or the launcher deleted it.
            return entry(at: date, WidgetData.artworks().list.randomElement().map(Choice.artwork), filling: size)
        case .artwork(let artwork):
            let image = image(WidgetData.artworks().folder.appending(path: artwork.file), filling: size)
            return PictureEntry(date: date, artwork: image == nil ? nil : artwork, image: image)
        case nil: return PictureEntry(date: date)
        }
    }

    func getSnapshot(in context: Context, completion: @escaping (PictureEntry) -> Void) {
        completion(Self.entry(at: .now, Self.choices(.load(), count: 2, at: .now).first, filling: context.displaySize))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PictureEntry>) -> Void) {
        let now = Date.now, settings = WidgetData.Settings.load(), interval = Double(settings.interval)
        var entries = Self.choices(settings, count: Self.count(settings.interval, in: context), at: now).enumerated().map { index, choice in
            autoreleasepool { Self.entry(at: now + Double(index) * interval, choice, filling: context.displaySize) }
        }
        if entries.count > 1 {
            let count = max(entries.count, Int((Self.shortestTimeline / interval).rounded(.up)))
            let pictures = entries.count
            for index in pictures..<count {
                var entry = entries[index % pictures]
                entry.date = now + Double(index) * interval
                entries.append(entry)
            }
        }
        guard !entries.isEmpty else {
            return completion(Timeline(entries: [PictureEntry(date: now)], policy: .after(now + 3600)))
        }
        completion(Timeline(entries: entries, policy: !settings.changes ? .never : .after(now + Double(entries.count) * interval)))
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

    /// The license of the artworks asks for the photographer's name. The viewer has the license, and CREDITS.md the rest.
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
    @Environment(\.colorScheme) private var colorScheme
    var entry: PlayTimeEntry

    var body: some View {
        GeometryReader { geometry in
            let layout = PlayCalendar(size: geometry.size, today: entry.date)
            let times = layout.days.map { entry.playTime[WidgetData.day($0)] ?? 0 }
            let played = times.count { $0 > 0 }, days = played == 1 ? "1 day" : "\(played) days"
            let today = entry.playTime[WidgetData.day(entry.date)] ?? 0, total = times.reduce(0, +)
            let day = WidgetData.day(entry.date), month = entry.playTime.filter { $0.key.prefix(7) == day.prefix(7) }
                .values.reduce(0, +)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(family == .systemSmall ? "\(Self.time(month, .narrow)) this month" : "\(Self.time(today, .narrow)) today")
                        .font(.callout)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    if family != .systemSmall {
                        Text("\(Self.time(total, .narrow)) in \(days)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(height: PlayCalendar.headerHeight, alignment: .top)
                PlayWeeks(layout: layout, playTime: entry.playTime, scale: PlayScale(entry.playTime, today: entry.date))
            }
            .accessibilityElement()
            .accessibilityLabel("VRChat play time")
            .accessibilityValue("""
                \(Self.time(today, .wide)) today, \(Self.time(month, .wide)) this month. In the last \(layout.weeks.count) weeks, \
                \(Self.time(total, .wide)) in \(days).
                """)
        }
        // Neither black nor white (the owner). The dark one is between GitHub's dark and "Dark dimmed" pages.
        .containerBackground(Color(hex: colorScheme == .dark ? 0x181e25 : 0xeaeef2), for: .widget)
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
    static let gap: CGFloat = 3 / 13

    /// The distance from one day to the next.
    var pitch: CGFloat
    /// Each week's first day, oldest first.
    private(set) var weeks: [Date] = []
    private var today: Date

    init(size: CGSize, today: Date) {
        self.today = today
        let height = size.height - Self.headerHeight - Self.monthHeight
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

    /// A label needs the space of three weeks. In the last ones it ends with its week.
    func endsWithWeek(at index: Int) -> Bool { index + 2 >= weeks.count }

    /// The month above a week: the first week, and each that has a month's first day.
    func month(above index: Int) -> String? {
        let calendar = Calendar.current
        func newMonth(_ start: Date) -> Date? { days(from: start).first { calendar.component(.day, from: $0) == 1 } }
        if let first = newMonth(weeks[index]) {
            return first.formatted(.dateTime.month(.abbreviated))
        }
        guard index == 0, !weeks.dropFirst().prefix(2).contains(where: { newMonth($0) != nil }) else { return nil }
        return weeks[0].formatted(.dateTime.month(.abbreviated))
    }
}

/// GitHub's four steps: equal parts of the time from nothing to the longest day of the last year. A year with
/// very few much longer days would look pale, so the longest 1% of the days played do not count.
struct PlayScale {
    private var longest: Int

    init(_ playTime: [String: Int], today: Date) {
        let first = Calendar.current.date(byAdding: .year, value: -1, to: today).map(WidgetData.day) ?? ""
        let times = playTime.filter { $0.key > first && $0.value > 0 }.values.sorted()
        longest = times.isEmpty ? 1 : times[(times.count * 99 + 99) / 100 - 1]
    }

    /// 0 for a day without VRChat, else 1 to 4.
    func level(_ seconds: Int) -> Int { min(4, (max(0, seconds) * 4 + longest - 1) / longest) }
}

struct PlayWeeks: View {
    var layout: PlayCalendar
    var playTime: [String: Int]
    var scale: PlayScale

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(layout.weeks.enumerated()), id: \.offset) { index, start in
                VStack(spacing: 0) {
                    Color.clear
                        .frame(height: PlayCalendar.monthHeight)
                        .overlay(alignment: layout.endsWithWeek(at: index) ? .topTrailing : .topLeading) {
                            if let month = layout.month(above: index) {
                                Text(month)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.secondary)
                                    .fixedSize()
                                    .padding(.trailing, layout.endsWithWeek(at: index) ? layout.pitch * PlayCalendar.gap : 0)
                            }
                        }
                    ForEach(layout.days(from: start), id: \.self) { day in
                        DayCell(level: scale.level(playTime[WidgetData.day(day)] ?? 0), size: layout.pitch * (1 - PlayCalendar.gap))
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
    var level: Int
    var size: CGFloat

    /// The blue that GitHub's contribution graph has for winter, from its style sheets. The dark ones are of its
    /// "Dark dimmed" theme. The empty days fit the widget's background instead of GitHub's.
    private static let light: [UInt32] = [0xd8dee4, 0xb6e3ff, 0x54aeff, 0x0969da, 0x0a3069]
    private static let dark: [UInt32] = [0x232a33, 0x143d79, 0x255ab2, 0x539bf5, 0xc6e6ff]
    /// Where macOS replaces the colors, only opacity remains.
    private static let opacities = [0.09, 0.35, 0.55, 0.78, 1]

    private var style: Color {
        guard renderingMode == .fullColor else { return .primary.opacity(Self.opacities[level]) }
        return Color(hex: (colorScheme == .dark ? Self.dark : Self.light)[level])
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.2)
        shape.fill(style)
            .overlay { shape.strokeBorder(Color(hex: colorScheme == .dark ? 0x010409 : 0x1f2328).opacity(0.05), lineWidth: 0.5) }
            .frame(width: size, height: size)
            .widgetAccentable(level > 0)
    }
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }
}
