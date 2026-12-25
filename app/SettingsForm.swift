// SPDX-License-Identifier: MIT
//
// What Settings shows and edits. The launcher's Settings window lays it out as a Mac form (here),
// and the game window's sidebar as Liquid Glass (GameSidebar.swift). The sidebar runs in the
// executor's process, so both work on a snapshot and ask the launcher to check and save changes.

import SwiftUI

struct VMConfiguration: Codable, Equatable {
    /// A folder in Application Support/VRChat for Mac/Instances with system.img and ssh/.
    var instance: String
    var cpus: Int
    var vcpuQoSEnabled: Bool
    var memoryGiB: Int
    var screenshotsFolder: String
    var diskCapacityGiB: Int
}

/// What Settings shows: the saved settings, those of the running session and what this Mac allows.
struct SettingsSnapshot: Codable, Equatable {
    struct GuestDisk: Codable, Equatable {
        static let minimumCapacityGiB = 16
        /// Of a new disk, if the Mac has the space.
        static let defaultCapacityGiB = 64

        var name: String
        /// What its files can take while no capacity is saved.
        var capacityGiB: Int
        /// What its files take, with some room.
        var neededCapacityGiB: Int
        /// What its files and the Mac's free space are together.
        var availableCapacityGiB: Int
        /// The size of the volume that holds the disk.
        var maximumCapacityGiB: Int

        /// The sizes that Settings marks: the last one is the whole volume.
        var marks: [Int] { [16, 32, 48, 64, 128, 256].filter { $0 < maximumCapacityGiB } + [maximumCapacityGiB] }

        /// CAPACITY, or what to use instead of it and why: the largest mark that fits on the Mac, or
        /// what the files need.
        func fitting(_ capacity: Int) -> (capacity: Int, warning: String?) {
            if capacity > max(availableCapacityGiB, neededCapacityGiB) {
                let mark = marks.last { $0 <= availableCapacityGiB } ?? Self.minimumCapacityGiB
                return (max(mark, neededCapacityGiB), "Only \(availableCapacityGiB) GiB fits on this Mac")
            }
            if capacity < Self.minimumCapacityGiB, neededCapacityGiB == Self.minimumCapacityGiB {
                return (neededCapacityGiB, "The minimum is \(neededCapacityGiB) GiB")
            }
            return capacity < neededCapacityGiB
                ? (neededCapacityGiB, "The files need \(neededCapacityGiB) GiB") : (capacity, nil)
        }
    }

    /// A new disk that the launcher is creating, or how that ended.
    struct DiskAddition: Codable, Equatable {
        enum State: Codable, Equatable {
            case running(step: String)
            case added
            case failed(reason: String)
        }

        var name: String
        var state: State

        var isRunning: Bool { if case .running = state { true } else { false } }
    }

    var buildVersion: String
    var hardware: String
    var host: HostResources
    var disks: [GuestDisk]
    /// Nil also once the new disk is chosen.
    var diskAddition: DiskAddition?
    var saved: VMConfiguration
    var cameraQuality: String
    var audio: AudioSettings
    /// The settings a new installation has on this Mac.
    var defaults: VMConfiguration
    var defaultCameraQuality: String
    /// The settings the running virtual machine started with.
    var active: VMConfiguration?
    var diskExpansionFailed: Bool
    /// The folders that the sidebar offers for screenshots.
    var screenshotsFolders: [String]
    var screenshotsUnavailable: Bool

    /// The Mac's chip and memory.
    var mac: String { "\(hardware) · \(host.memoryGiB) GB" }

    var addedDisk: String? { diskAddition?.state == .added ? diskAddition?.name : nil }

    func disk(_ name: String) -> GuestDisk? { disks.first { $0.name == name } }

    /// The capacity the form shows for CONFIGURATION, or an empty string when it is unknown.
    func capacityText(for configuration: VMConfiguration) -> String {
        let capacity = configuration.diskCapacityGiB > 0 ? configuration.diskCapacityGiB
            : disk(configuration.instance)?.capacityGiB ?? 0
        return capacity == 0 ? "" : String(capacity)
    }

    /// The defaults without the capacity, which the form edits as text.
    func restoringDefaults(in configuration: VMConfiguration) -> VMConfiguration {
        var restored = defaults
        restored.diskCapacityGiB = configuration.diskCapacityGiB
        return restored
    }

    /// The capacity Reset fills in, for the disk it chooses.
    var defaultCapacityText: String { capacityText(for: defaults) }
}

/// What the form asks of the launcher. Messages are nil on success.
@MainActor
protocol SettingsActions: AnyObject {
    func settingsError(_ configuration: VMConfiguration) async -> String?
    func confirmSettingsApply() async -> Bool
    func apply(_ configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings) async -> String?
    /// The folder the user chose, or nil to keep the current one.
    func chooseScreenshotsFolder(from current: String) async -> String?
    /// Asks the user for a new disk's name and system. Returns when its dialog closes.
    func addGuestDisk() async
    func cancelGuestDisk() async
    func showGuestDiskLog() async
}

/// Asked before saving settings that the running session does not use yet.
enum SettingsConfirmation {
    static let message = "Changes to the virtual machine or screenshot folder take effect the next time you open VRChat."
    static let permit = "Permit"
    static let keepEditing = "Keep Editing"
}

/// The settings being edited, before they are saved.
@MainActor
final class SettingsDraft: ObservableObject {
    @Published private(set) var snapshot: SettingsSnapshot
    @Published var configuration: VMConfiguration {
        didSet {
            error = nil
            if configuration.memoryGiB != oldValue.memoryGiB { memoryCorrection = nil }
        }
    }
    /// Why the memory is not the one that was typed.
    @Published var memoryCorrection: String?
    @Published var capacityText: String {
        didSet {
            guard capacityText != oldValue else { return }
            error = nil
            capacityCorrection = nil
        }
    }
    /// Why the capacity is not the one that was chosen.
    @Published var capacityCorrection: String?
    @Published var cameraQuality: String { didSet { error = nil } }
    @Published var audio: AudioSettings { didSet { error = nil } }
    @Published private(set) var error: String?
    @Published private(set) var applying = false
    private let actions: any SettingsActions

    init(snapshot: SettingsSnapshot, actions: any SettingsActions) {
        self.snapshot = snapshot
        self.actions = actions
        configuration = snapshot.saved
        capacityText = snapshot.capacityText(for: snapshot.saved)
        cameraQuality = snapshot.cameraQuality
        audio = snapshot.audio
    }

    private var savedCapacityText: String { snapshot.capacityText(for: snapshot.saved) }

    var capacityEdited: Bool { capacityText != savedCapacityText }

    var hasChanges: Bool {
        configuration != snapshot.saved || capacityEdited || cameraQuality != snapshot.cameraQuality
            || audio != snapshot.audio
    }

    var showsDefaults: Bool {
        configuration == snapshot.restoringDefaults(in: configuration) && capacityText == snapshot.defaultCapacityText
            && cameraQuality == snapshot.defaultCameraQuality && audio == AudioSettings()
    }

    /// Fill the form with this Mac's defaults; Apply saves them and Cancel discards them.
    func restoreDefaults() {
        configuration = snapshot.restoringDefaults(in: configuration)
        capacityText = snapshot.defaultCapacityText
        cameraQuality = snapshot.defaultCameraQuality
        audio = AudioSettings()
    }

    func discardChanges() {
        configuration = snapshot.saved
        capacityText = savedCapacityText
        cameraQuality = snapshot.cameraQuality
        audio = snapshot.audio
    }

    typealias Settings = (configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings)

    /// Shows settings saved elsewhere and keeps what the user has edited here. SENT is what was saved from
    /// here just now: what differs from that was edited since, also if it is again as it was before.
    func follow(_ new: SettingsSnapshot, sent: Settings? = nil) {
        let old = snapshot
        guard new != old else { return }
        snapshot = new
        let last = sent ?? (old.saved, old.cameraQuality, old.audio)
        if configuration == last.configuration { configuration = new.saved }
        if capacityText == old.capacityText(for: last.configuration) {
            capacityText = new.capacityText(for: new.saved)
        }
        if cameraQuality == last.cameraQuality { cameraQuality = new.cameraQuality }
        if audio == last.audio { audio = new.audio }
    }

    /// Takes GIB of guest memory, or the closest size that is possible. Returns whether GIB was.
    @discardableResult
    func chooseMemory(_ gib: Int) -> Bool {
        let range = snapshot.host.memoryRange
        configuration.memoryGiB = range.clamp(gib)
        memoryCorrection = range.contains(gib) ? nil
            : gib < range.lowerBound ? "The minimum is \(range.lowerBound) GB" : "This Mac has \(range.upperBound) GB"
        return memoryCorrection == nil
    }

    private static let capacityError = "Enter the maximum data capacity as a whole number in GiB."

    private var capacity: Int? { Int(capacityText.trimmingCharacters(in: .whitespacesAndNewlines)) }

    /// The disk, if its capacity can be changed.
    var resizableDisk: SettingsSnapshot.GuestDisk? {
        guard let disk = snapshot.disk(configuration.instance), disk.capacityGiB > 0,
              disk.maximumCapacityGiB > SettingsSnapshot.GuestDisk.minimumCapacityGiB else { return nil }
        return disk
    }

    /// What is wrong with the capacity while it is being chosen.
    var capacityWarning: String? {
        guard capacityEdited, let capacity else { return nil }
        return resizableDisk?.fitting(capacity).warning
    }

    /// Replaces a capacity that is not possible with the closest one that is. Returns whether it did.
    @discardableResult
    func correctCapacity() -> Bool {
        guard capacityEdited, let capacity, let (possible, warning) = resizableDisk?.fitting(capacity),
              let warning else { return false }
        capacityText = String(possible)
        capacityCorrection = warning
        return true
    }

    /// The configuration with the edited capacity, if the launcher accepts it.
    private func checkedConfiguration() async -> VMConfiguration? {
        var checked = configuration
        if capacityEdited {
            if correctCapacity(), let capacityCorrection {
                error = "\(capacityCorrection). The maximum data capacity is now \(capacityText) GiB."
                return nil
            }
            guard let capacity else {
                error = Self.capacityError
                return nil
            }
            checked.diskCapacityGiB = capacity
        }
        error = await actions.settingsError(checked)
        return error == nil ? checked : nil
    }

    /// Saves the changes after asking. Returns whether they were saved.
    func apply() async -> Bool {
        guard !applying else { return false }
        applying = true
        defer { applying = false }
        let quality = cameraQuality, sound = audio
        guard let checked = await checkedConfiguration() else { return false }
        if checked != snapshot.saved, await !actions.confirmSettingsApply() { return false }
        if let message = await actions.apply(checked, cameraQuality: quality, audio: sound) {
            error = message
            return false
        }
        configuration = checked
        capacityText = snapshot.capacityText(for: checked)
        return true
    }

    /// Saves the changes without asking, as the sidebar does while they are made. The capacity is
    /// saved only when it is chosen, not while the slider passes it. Returns whether all is saved.
    func save(withCapacity: Bool) async -> Bool {
        let savesCapacity = withCapacity && capacityEdited
        let typed = capacityText, quality = cameraQuality, sound = audio
        var edited = configuration
        var message: String?
        if savesCapacity {
            if let capacity { edited.diskCapacityGiB = capacity } else { message = Self.capacityError }
        }
        if message == nil {
            guard edited != snapshot.saved || quality != snapshot.cameraQuality || sound != snapshot.audio else {
                return true
            }
            message = await actions.apply(edited, cameraQuality: quality, audio: sound)
        }
        if let message {
            if savesCapacity {
                // The rest can still be saved.
                if capacityText == typed { capacityText = savedCapacityText }
                _ = await save(withCapacity: false)
            }
            error = message
            return false
        }
        // What was edited during the save stays, and is saved next.
        configuration.diskCapacityGiB = snapshot.saved.diskCapacityGiB
        if savesCapacity, capacityText == typed { capacityText = savedCapacityText }
        return true
    }

    /// Nothing is running before the first launch, so the settings apply without confirmation.
    func launch(_ launch: SettingsForm.Launch) async {
        guard let checked = await checkedConfiguration() else { return }
        error = launch(checked, cameraQuality, audio)
    }

    func chooseScreenshotsFolder() async {
        if let folder = await actions.chooseScreenshotsFolder(from: configuration.screenshotsFolder) {
            configuration.screenshotsFolder = folder
        }
    }

    func addGuestDisk() { Task { await actions.addGuestDisk() } }
    func cancelGuestDisk() { Task { await actions.cancelGuestDisk() } }
    func showGuestDiskLog() { Task { await actions.showGuestDiskLog() } }

    /// The virtual machine runs with other settings than the saved ones.
    var virtualMachineChangesPending: Bool {
        pending(\.instance) || pending(\.cpus) || pending(\.vcpuQoSEnabled) || pending(\.memoryGiB)
            || (!capacityEdited && pending(\.diskCapacityGiB))
    }

    var screenshotChangesPending: Bool { pending(\.screenshotsFolder) }

    private func pending<Value: Equatable>(_ keyPath: KeyPath<VMConfiguration, Value>) -> Bool {
        guard let active = snapshot.active else { return false }
        let saved = snapshot.saved[keyPath: keyPath]
        return active[keyPath: keyPath] != saved && configuration[keyPath: keyPath] == saved
    }
}

// MARK: - Rows shared by the window and the sidebar

struct VirtualMachineRows: View {
    @ObservedObject var draft: SettingsDraft
    @Environment(\.usesGlassControls) private var usesGlassControls

    private var host: HostResources { draft.snapshot.host }
    private var isAddingDisk: Bool { draft.snapshot.diskAddition?.isRunning == true }

    @Environment(\.capacityControl) private var capacityControl
    @Environment(\.memoryControl) private var memoryControl

    private var capacityHelp: String {
        let limits = draft.resizableDisk.map { " It can be from \(SettingsSnapshot.GuestDisk.minimumCapacityGiB) GiB to what fits on this Mac, now \($0.availableCapacityGiB) GiB." } ?? ""
        return "How much the files on the disk can take. They use space on this Mac only as they are written.\(limits)"
    }

    private var memoryHelp: String {
        "The most that the virtual machine can take. macOS keeps what it does not use. Recommended: \(host.defaultMemoryGiB) GB, so that a busy world leaves enough for macOS and the game’s graphics."
    }

    private var cpuHelp: String {
        let efficiency = host.logicalCores - host.performanceCores
        let cores = efficiency > 0
            ? "This Mac has \(host.performanceCores) performance and \(efficiency) efficiency cores."
            : "This Mac has \(host.logicalCores) cores."
        return "\(cores) Recommended: \(host.defaultCPUs), leaving performance cores for macOS and graphics."
    }

    var body: some View {
        LabeledContent {
            HStack {
                ChoicePicker(title: "Guest disk", choices: draft.snapshot.disks.map { .init(id: $0.name, name: $0.name) },
                             symbol: "internaldrive",
                             add: isAddingDisk ? nil : .init(name: "Add Disk…", perform: draft.addGuestDisk),
                             selection: $draft.configuration.instance)
                if !usesGlassControls {
                    Button("Add…", action: draft.addGuestDisk)
                        .disabled(isAddingDisk)
                        .help("Add a disk with its own Steam sign-in and VRChat installation.")
                }
            }
        } label: {
            Text("Guest disk")
                .help("A folder in ~/Library/Application Support/VRChat for Mac/Instances with system.img and its SSH key.")
        }
        if let addition = draft.snapshot.diskAddition { DiskAdditionRow(draft: draft, addition: addition) }
        LabeledContent {
            CountStepper(title: "CPU cores", value: $draft.configuration.cpus, range: host.cpuRange)
        } label: {
            Text("CPU cores: \(draft.configuration.cpus) of \(host.logicalCores)")
                .modifier(RollingNumber(value: draft.configuration.cpus))
                .help(cpuHelp)
        }
        SwitchRow(title: "vCPU QoS", help: "Prefer performance cores for the virtual machine’s CPU threads.",
                  isOn: $draft.configuration.vcpuQoSEnabled)
        if let memoryControl {
            memoryControl(draft).help(memoryHelp)
        } else {
            LabeledContent {
                MemoryField(memoryGiB: $draft.configuration.memoryGiB, host: host)
            } label: {
                Text("Guest memory").help(memoryHelp)
            }
        }
        if let capacityControl {
            capacityControl(draft).help(capacityHelp)
        } else {
            LabeledContent {
                HStack {
                    TextField("Maximum data capacity in GiB", text: $draft.capacityText)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                    Text("GiB")
                }
            } label: {
                Text("Maximum data capacity")
                    .help(capacityHelp)
            }
        }
        if draft.snapshot.diskExpansionFailed {
            Text("Linux could not apply the maximum data capacity. VRChat will retry at the next launch.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

/// The guest's memory in the window, to type or to step through its marks. The launcher checks it.
private struct MemoryField: View {
    /// 0 while the field has no number.
    @Binding var memoryGiB: Int
    let host: HostResources
    @State private var text = ""

    private var typed: Int { Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }

    var body: some View {
        HStack {
            TextField("Guest memory in GB", text: $text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
            Text("of \(host.memoryGiB) GB")
            Stepper("Guest memory",
                    onIncrement: host.memoryMarks.first { $0 > memoryGiB }.map { more in { memoryGiB = more } },
                    onDecrement: host.memoryMarks.last { $0 < memoryGiB }.map { less in { memoryGiB = less } })
                .labelsHidden()
        }
        .onChange(of: text) { memoryGiB = typed }
        .onChange(of: memoryGiB, initial: true) { if typed != memoryGiB { text = String(memoryGiB) } }
    }
}

/// How the new disk is getting on, until it is chosen and saved.
private struct DiskAdditionRow: View {
    @ObservedObject var draft: SettingsDraft
    let addition: SettingsSnapshot.DiskAddition
    @Environment(\.usesGlassControls) private var usesGlassControls

    var body: some View {
        // The sidebar's rows have no space around text of more than two lines.
        row.padding(.vertical, usesGlassControls ? 6 : 0)
    }

    @ViewBuilder
    private var row: some View {
        switch addition.state {
        case .running(let step):
            LabeledContent {
                HStack {
                    ProgressView().controlSize(.small)
                    Button("Cancel", action: draft.cancelGuestDisk)
                }
            } label: {
                Text("Adding “\(addition.name)”")
                Text("\(step)…").accessibilityAddTraits(.updatesFrequently)
            }
        case .added:
            LabeledContent {
                if draft.configuration.instance != addition.name {
                    Button("Use It") { draft.configuration.instance = addition.name }
                }
            } label: {
                Text("“\(addition.name)” is ready")
            }
        case .failed(let reason):
            LabeledContent {
                Button("Show Log", action: draft.showGuestDiskLog)
            } label: {
                Text("Could not add “\(addition.name)”")
                Text(reason)
            }
        }
    }
}

struct ScreenshotRows: View {
    @ObservedObject var draft: SettingsDraft
    @Environment(\.usesGlassControls) private var usesGlassControls

    private var folders: [ChoicePicker.Choice] {
        let listed = draft.snapshot.screenshotsFolders, current = draft.configuration.screenshotsFolder
        return (listed.contains(current) ? listed : listed + [current])
            .map { .init(id: $0, name: ($0 as NSString).abbreviatingWithTildeInPath) }
    }

    var body: some View {
        LabeledContent("Save to") {
            if usesGlassControls {
                ChoicePicker(title: "Save to", choices: folders, symbol: "folder",
                             add: .init(name: "Add Location…") { Task { await draft.chooseScreenshotsFolder() } },
                             selection: $draft.configuration.screenshotsFolder)
            } else {
                HStack {
                    Text((draft.configuration.screenshotsFolder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(draft.configuration.screenshotsFolder)
                    Button("Choose…") { Task { await draft.chooseScreenshotsFolder() } }
                }
            }
        }
        if draft.snapshot.screenshotsUnavailable {
            Text("Screenshots will be saved inside the VM.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}

struct SoundRows: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        LevelSlider(title: "Game volume",
                    help: "Makes the game louder or quieter on this Mac. The Mac’s output volume and other apps stay as they are.",
                    value: $draft.audio.volume, marks: LevelSlider.gainMarks, isGain: true)
    }
}

struct MicrophoneRows: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        SwitchRow(title: "Voice isolation",
                  help: "Removes background noise such as fans and typing, and makes distant voices quieter. Your voice reaches the game about 0.06 seconds later.",
                  isOn: $draft.audio.isolation)
        SwitchRow(title: "Noise gate", help: "Silences the microphone until you speak.", isOn: $draft.audio.gate)
        LevelSlider(title: "Gate level",
                    help: "Quieter sound is silenced. Raise it until people around you are no longer heard. Lower it if your own words are cut off.",
                    value: $draft.audio.gateLevel, marks: LevelSlider.gateMarks)
            .disabled(!draft.audio.gate)
        LevelSlider(title: "Gain",
                    help: "Makes your voice louder or quieter in the game only. The Mac’s input volume and other apps stay as they are.",
                    value: $draft.audio.gain, marks: LevelSlider.gainMarks, isGain: true)
    }
}

struct WebcamRows: View {
    private static let qualities: [ChoicePicker.Choice] = [
        .init(id: "low", name: "Low", detail: "240 × 180, 10 fps"),
        .init(id: "balanced", name: "Balanced", detail: "320 × 240, 15 fps"),
        .init(id: "high", name: "High", detail: "400 × 300, 15 fps"),
    ]

    @ObservedObject var draft: SettingsDraft
    @Environment(\.usesGlassControls) private var usesGlassControls

    var body: some View {
        LabeledContent {
            ChoicePicker(title: "Camera quality", choices: Self.qualities, selection: $draft.cameraQuality)
        } label: {
            Text("Camera quality")
            // The sidebar's control has room only for the names.
            if usesGlassControls, let detail = Self.qualities.first(where: { $0.id == draft.cameraQuality })?.detail {
                Text(detail)
            }
        }
    }
}

/// One of a few named choices. The Settings window has a menu for it, and the sidebar draws it.
struct ChoicePicker: View {
    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        var detail: String?
    }

    struct Addition {
        let name: String
        let perform: () -> Void
    }

    let title: String
    let choices: [Choice]
    /// With a symbol, the sidebar shows only the current choice, which opens the list of them.
    var symbol: String?
    /// Below the choices in that list.
    var add: Addition?
    @Binding var selection: String
    @Environment(\.choiceControl) private var choiceControl

    var body: some View {
        if let choiceControl { choiceControl(self) } else { menu }
    }

    var menu: some View {
        Picker(title, selection: $selection) {
            ForEach(choices) { choice in
                Text(choice.detail.map { "\(choice.name) (\($0))" } ?? choice.name).tag(choice.id)
            }
        }
        .labelsHidden()
    }
}

/// A stepper for a number that its row's label shows. The sidebar draws it.
struct CountStepper: View {
    let title: LocalizedStringKey
    @Binding var value: Int
    let range: ClosedRange<Int>
    @Environment(\.countControl) private var countControl

    var body: some View {
        if let countControl { countControl(self) } else { stepper }
    }

    var stepper: some View {
        Stepper(title, value: $value, in: range).labelsHidden()
    }
}

struct SwitchRow: View {
    let title: LocalizedStringKey
    let help: LocalizedStringKey
    @Binding var isOn: Bool
    @Environment(\.usesGlassControls) private var usesGlassControls

    var body: some View {
        LabeledContent {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(usesGlassControls ? .green : nil)
        } label: {
            Text(title).help(help)
        }
    }
}

/// A row for a sound level in whole dB. The sidebar draws it.
struct LevelSlider: View {
    static let gainMarks = Array(stride(from: AudioSettings.gainRange.lowerBound,
                                        through: AudioSettings.gainRange.upperBound, by: 10))
    static let gateMarks = Array(stride(from: AudioSettings.gateRange.lowerBound,
                                        through: AudioSettings.gateRange.upperBound, by: 10))

    let title: LocalizedStringKey
    let help: LocalizedStringKey
    @Binding var value: Int
    /// From the least to the most. Only the sidebar shows them.
    let marks: [Int]
    /// A change of a level, not a level.
    var isGain = false
    @Environment(\.levelControl) private var levelControl

    var text: String { "\(isGain && value > 0 ? "+" : "")\(value) dB" }

    var body: some View {
        if let levelControl { levelControl(self).help(help) } else { row.help(help) }
    }

    private var row: some View {
        LabeledContent(title) {
            HStack {
                // Rounded here: a step would draw a tick mark for each decibel.
                Slider(value: Binding { Double(value) } set: { value = Int($0.rounded()) },
                       in: Double(marks[0])...Double(marks[marks.count - 1])) { Text(title) }
                    .labelsHidden()
                    .accessibilityValue(text)
                Text(text)
                    .monospacedDigit()
                    .frame(width: 56, alignment: .trailing)
            }
            .frame(width: 280)
        }
    }
}

/// The number in a label rolls to VALUE in the sidebar.
struct RollingNumber: ViewModifier {
    let value: Int
    @Environment(\.usesGlassControls) private var usesGlassControls
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    func body(content: Content) -> some View {
        content
            .monospacedDigit()
            .contentTransition(usesGlassControls && !reducesMotion ? .numericText(value: Double(value)) : .identity)
            .animation(usesGlassControls ? .spring(response: 0.25, dampingFraction: 0.8) : nil, value: value)
    }
}

private struct UsesGlassControlsKey: EnvironmentKey {
    static let defaultValue = false
}

private struct CountControlKey: EnvironmentKey {
    static let defaultValue: ((CountStepper) -> AnyView)? = nil
}

private struct LevelControlKey: EnvironmentKey {
    static let defaultValue: ((LevelSlider) -> AnyView)? = nil
}

private struct CapacityControlKey: EnvironmentKey {
    static let defaultValue: ((SettingsDraft) -> AnyView)? = nil
}

private struct MemoryControlKey: EnvironmentKey {
    static let defaultValue: ((SettingsDraft) -> AnyView)? = nil
}

private struct ChoiceControlKey: EnvironmentKey {
    static let defaultValue: ((ChoicePicker) -> AnyView)? = nil
}

extension EnvironmentValues {
    /// Set in the game window's sidebar.
    var usesGlassControls: Bool {
        get { self[UsesGlassControlsKey.self] }
        set { self[UsesGlassControlsKey.self] = newValue }
    }

    /// Draws a CountStepper in place of the Mac's.
    var countControl: ((CountStepper) -> AnyView)? {
        get { self[CountControlKey.self] }
        set { self[CountControlKey.self] = newValue }
    }

    /// Draws a LevelSlider's row in place of the Mac's slider.
    var levelControl: ((LevelSlider) -> AnyView)? {
        get { self[LevelControlKey.self] }
        set { self[LevelControlKey.self] = newValue }
    }

    /// Draws the row of the disk's capacity in place of a text field.
    var capacityControl: ((SettingsDraft) -> AnyView)? {
        get { self[CapacityControlKey.self] }
        set { self[CapacityControlKey.self] = newValue }
    }

    /// Draws the row of the guest's memory in place of a stepper.
    var memoryControl: ((SettingsDraft) -> AnyView)? {
        get { self[MemoryControlKey.self] }
        set { self[MemoryControlKey.self] = newValue }
    }

    /// Draws a ChoicePicker in place of its menu.
    var choiceControl: ((ChoicePicker) -> AnyView)? {
        get { self[ChoiceControlKey.self] }
        set { self[ChoiceControlKey.self] = newValue }
    }
}

// MARK: - The Settings window

struct SettingsForm: View {
    /// Saves the settings and starts VRChat. Returns why it could not.
    typealias Launch = (VMConfiguration, _ cameraQuality: String, _ audio: AudioSettings) -> String?

    let snapshot: SettingsSnapshot
    let close: () -> Void
    /// Set only before the first launch.
    let launch: Launch?
    @StateObject private var draft: SettingsDraft

    init(snapshot: SettingsSnapshot, actions: any SettingsActions, close: @escaping () -> Void, launch: Launch?) {
        self.snapshot = snapshot
        self.close = close
        self.launch = launch
        _draft = StateObject(wrappedValue: SettingsDraft(snapshot: snapshot, actions: actions))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            form
            Divider()
            footer
        }
        .onChange(of: snapshot) { old, new in
            draft.follow(new)
            // Only chosen here. Apply saves it.
            if let added = new.addedDisk, added != old.addedDisk { draft.configuration.instance = added }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("VRChat for Mac")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            // Selectable, so it can be pasted into a bug report.
            Group {
                Text("Version \(snapshot.buildVersion)")
                Text(snapshot.mac)
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 2)
    }

    private var form: some View {
        Form {
            if launch != nil {
                Section {
                    Text("Review these settings before VRChat starts for the first time. You can change them later in Settings.")
                }
            }
            Section {
                VirtualMachineRows(draft: draft)
            } header: {
                Text("Virtual machine")
            } footer: {
                nextLaunchNote(visible: draft.virtualMachineChangesPending)
            }
            Section {
                ScreenshotRows(draft: draft)
            } header: {
                Text("Screenshots")
            } footer: {
                nextLaunchNote(visible: draft.screenshotChangesPending)
            }
            Section("Sound") {
                SoundRows(draft: draft)
            }
            Section("Microphone") {
                MicrophoneRows(draft: draft)
            }
            Section("Webcam") {
                WebcamRows(draft: draft)
            }
        }
        .formStyle(.grouped)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let error = draft.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .accessibilityAddTraits(.updatesFrequently)
            }
            HStack {
                Button("Reset", action: draft.restoreDefaults)
                    .disabled(draft.showsDefaults)
                    .help("Use this Mac’s recommended settings. Apply saves them.")
                Spacer()
                if let launch {
                    Button("Quit", action: close)
                    Button("Launch VRChat") { Task { await draft.launch(launch) } }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Cancel", action: close)
                    Button("Apply") { Task { _ = await draft.apply() } }
                        .disabled(!draft.hasChanges || draft.applying)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private func nextLaunchNote(visible: Bool) -> some View {
        if launch == nil {
            Text("Applies next launch")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .opacity(visible ? 1 : 0)
                .accessibilityHidden(!visible)
        }
    }
}
