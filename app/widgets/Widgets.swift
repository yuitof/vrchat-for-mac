// SPDX-License-Identifier: MIT
import ImageIO
import SwiftUI
import WidgetKit

@main
struct VRChatWidgets: WidgetBundle {
    var body: some Widget {
        PicturesWidget()
        LaunchesWidget()
    }
}

// MARK: - Pictures

struct PicturesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetData.picturesKind, provider: PicturesProvider()) { entry in
            PictureView(entry: entry)
        }
        .configurationDisplayName("Pictures")
        .description("Your newest VRChat pictures, a different one each hour.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .systemExtraLarge])
        .contentMarginsDisabled()
        .containerBackgroundRemovable(false)
    }
}

struct PictureEntry: TimelineEntry {
    var date: Date
    var picture: WidgetData.Picture?
    var image: CGImage?
}

struct PicturesProvider: TimelineProvider {
    private static let hour: TimeInterval = 3600
    private static let entriesPerTimeline = 8

    func placeholder(in context: Context) -> PictureEntry { PictureEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (PictureEntry) -> Void) {
        completion(Self.entry(at: .now, WidgetData.pictures(), filling: context.displaySize))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PictureEntry>) -> Void) {
        let pictures = WidgetData.pictures()
        guard let newest = pictures.first else {
            // The launcher reloads the widget when there are pictures.
            return completion(Timeline(entries: [PictureEntry(date: .now)], policy: .never))
        }
        // A new picture stays for its first hour.
        let now = Date.now, start = min(newest.date, now)
        let hours = (now.timeIntervalSince(start) / Self.hour).rounded(.down)
        let changes = pictures.count > 1 ? Self.entriesPerTimeline : 1
        let entries = (0..<changes).map { index in
            let date = index == 0 ? now : start.addingTimeInterval((hours + Double(index)) * Self.hour)
            return Self.entry(at: date, pictures, filling: context.displaySize)
        }
        completion(Timeline(entries: entries, policy: pictures.count > 1 ? .atEnd : .never))
    }

    static func entry(at date: Date, _ pictures: [WidgetData.Picture], filling size: CGSize) -> PictureEntry {
        guard let newest = pictures.first else { return PictureEntry(date: date) }
        let hours = Int(max(0, date.timeIntervalSince(newest.date)) / hour)
        // A picture that cannot be read is skipped.
        for offset in pictures.indices {
            let picture = pictures[(hours + offset) % pictures.count]
            if let image = autoreleasepool(invoking: { image(picture.copy, filling: size) }) {
                return PictureEntry(date: date, picture: picture, image: image)
            }
        }
        return PictureEntry(date: date)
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
            if let image = entry.image, let picture = entry.picture {
                // The clear color takes the widget's size. The picture alone would exceed it.
                Color.clear
                    .overlay {
                        Image(decorative: image, scale: 2)
                            .resizable()
                            .widgetAccentedRenderingMode(.fullColor)
                            .scaledToFill()
                    }
                    .clipped()
                    .accessibilityElement()
                    .accessibilityLabel("VRChat picture, \(picture.date.formatted(date: .long, time: .shortened))")
                    .widgetURL(picture.link)
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No Pictures")
                        .font(.headline)
                    Text("Pictures you take in VRChat appear here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .padding()
            }
        }
        .containerBackground(.background, for: .widget)
    }
}

// MARK: - Launches

struct LaunchesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WidgetData.launchesKind, provider: LaunchesProvider()) { entry in
            LaunchesView(entry: entry)
        }
        .configurationDisplayName("Launch Calendar")
        .description("The days you played VRChat. A stronger color means more launches.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct LaunchesEntry: TimelineEntry {
    var date: Date
    /// By day, as in `WidgetData.launches`.
    var launches: [String: Int]
}

struct LaunchesProvider: TimelineProvider {
    func placeholder(in context: Context) -> LaunchesEntry { LaunchesEntry(date: .now, launches: [:]) }

    func getSnapshot(in context: Context, completion: @escaping (LaunchesEntry) -> Void) {
        let launches = Self.launches()
        completion(LaunchesEntry(date: .now, launches: launches.isEmpty && context.isPreview ? Self.sample : launches))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LaunchesEntry>) -> Void) {
        // The launcher reloads the widget after a launch. Otherwise only a new day changes it.
        let now = Date.now, calendar = Calendar.current
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now + 86400
        completion(Timeline(entries: [LaunchesEntry(date: now, launches: Self.launches())], policy: .after(tomorrow)))
    }

    private static func launches() -> [String: Int] { (try? WidgetData.launches()) ?? [:] }

    /// Shown only in the widget gallery, before the first launch.
    private static var sample: [String: Int] {
        let pattern = [1, 0, 2, 0, 0, 3, 5, 1, 1, 0, 0, 2, 4, 0, 0, 1, 0, 3, 2]
        return Dictionary(uniqueKeysWithValues: (0..<250).compactMap { day in
            Calendar.current.date(byAdding: .day, value: -day, to: .now)
                .map { (WidgetData.day($0), pattern[(day * day / 5 + day) % pattern.count]) }
        })
    }
}

struct LaunchesView: View {
    @Environment(\.widgetFamily) private var family
    var entry: LaunchesEntry

    var body: some View {
        GeometryReader { geometry in
            let layout = LaunchCalendar(size: geometry.size, bands: family == .systemLarge ? 2 : 1,
                                        showsMonths: family != .systemSmall, today: entry.date)
            let counts = layout.days.map { entry.launches[WidgetData.day($0)] ?? 0 }
            let days = counts.count { $0 > 0 }, launches = counts.reduce(0, +)
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(days == 1 ? "1 day" : "\(days) days")
                        .font(.headline)
                    Spacer(minLength: 4)
                    if family != .systemSmall {
                        Text(launches == 1 ? "1 launch" : "\(launches) launches")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .frame(height: LaunchCalendar.headerHeight, alignment: .top)
                ForEach(0..<layout.bands, id: \.self) { band in
                    if band > 0 { Spacer(minLength: 0) }
                    LaunchBand(layout: layout, weeks: layout.weeks(in: band), launches: entry.launches)
                }
            }
            .accessibilityElement()
            .accessibilityLabel("VRChat launches")
            .accessibilityValue("""
                In the last \(layout.weekCount) weeks, you played on \(days == 1 ? "1 day" : "\(days) days") \
                and started VRChat \(launches == 1 ? "once" : "\(launches) times").
                """)
        }
        .containerBackground(.background, for: .widget)
    }
}

/// Weeks as columns, as many as fit, ending with the current one.
struct LaunchCalendar {
    static let headerHeight: CGFloat = 24
    static let monthHeight: CGFloat = 14
    static let bandSpacing: CGFloat = 10
    /// The space between two days, as a part of `pitch`.
    static let gap: CGFloat = 0.18

    var bands: Int
    var showsMonths: Bool
    /// The distance from one day to the next.
    var pitch: CGFloat
    var columns: Int
    /// Each week's first day, oldest first.
    private var starts: [Date] = []
    private var today: Date

    init(size: CGSize, bands: Int, showsMonths: Bool, today: Date) {
        self.bands = bands
        self.showsMonths = showsMonths
        self.today = today
        let height = (size.height - Self.headerHeight - CGFloat(bands - 1) * Self.bandSpacing) / CGFloat(bands)
            - (showsMonths ? Self.monthHeight : 0)
        let fitting = max(1, height / 7)
        // Whole weeks from edge to edge. The last has no space after it.
        columns = max(1, Int((size.width / fitting + Self.gap).rounded(.up)))
        pitch = min(fitting, size.width / (CGFloat(columns) - Self.gap))
        let calendar = Calendar.current
        guard let week = calendar.dateInterval(of: .weekOfYear, for: today)?.start else { return }
        starts = (0..<columns * bands).reversed().compactMap { calendar.date(byAdding: .weekOfYear, value: -$0, to: week) }
    }

    var weekCount: Int { starts.count }
    var days: [Date] { starts.flatMap(days(from:)) }

    func weeks(in band: Int) -> [Date] { Array(starts.dropFirst(band * columns).prefix(columns)) }

    /// The days of a week up to today.
    func days(from start: Date) -> [Date] {
        (0..<7).compactMap { Calendar.current.date(byAdding: .day, value: $0, to: start) }.filter { $0 <= today }
    }

    /// The month above a week: the first of a band, and each that has a month's first day.
    func month(above index: Int, of weeks: [Date]) -> String? {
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

struct LaunchBand: View {
    var layout: LaunchCalendar
    var weeks: [Date]
    var launches: [String: Int]

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(weeks.enumerated()), id: \.offset) { index, start in
                VStack(spacing: 0) {
                    if layout.showsMonths {
                        Color.clear
                            .frame(height: LaunchCalendar.monthHeight)
                            .overlay(alignment: .topLeading) {
                                if let month = layout.month(above: index, of: weeks) {
                                    Text(month)
                                        .font(.system(size: 9))
                                        .foregroundStyle(.secondary)
                                        .fixedSize()
                                }
                            }
                    }
                    ForEach(layout.days(from: start), id: \.self) { day in
                        DayCell(launches: launches[WidgetData.day(day)] ?? 0, size: layout.pitch * (1 - LaunchCalendar.gap))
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
    var launches: Int
    var size: CGFloat

    /// One hue, further from the background with more launches: 1, 2, 3 and 4 or more.
    private static let light: [UInt32] = [0x84b9f3, 0x338ced, 0x1b64be, 0x0e3d7e]
    private static let dark: [UInt32] = [0x1757ac, 0x257de0, 0x6aabf1, 0xb6d5f8]
    /// Where macOS replaces the colors, only opacity remains.
    private static let opacities = [0.35, 0.55, 0.78, 1]

    private var level: Int { min(launches, 4) - 1 }

    private var style: Color {
        guard launches > 0 else { return .primary.opacity(0.09) }
        guard renderingMode == .fullColor else { return .primary.opacity(Self.opacities[level]) }
        let hex = (colorScheme == .dark ? Self.dark : Self.light)[level]
        return Color(red: Double(hex >> 16) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255)
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(style)
            .frame(width: size, height: size)
            .widgetAccentable(launches > 0)
    }
}
