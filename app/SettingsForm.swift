// SPDX-License-Identifier: MIT
//
// What the Settings window shows and edits (ADR-0069). It works on a snapshot and asks the launcher
// to check and save changes.

import SwiftUI

struct VMConfiguration: Codable, Equatable {
    /// The guest disk: a folder in Application Support/VRChat for Mac/Instances with system.img and ssh/.
    var instance: String
    var cpus: Int
    var vcpuQoSEnabled: Bool
    var memoryGiB: Int
    var screenshotsFolder: String
    /// What the files on the guest disk can take, or 0 for the disk's own size. Each disk has its own.
    var diskCapacityGiB: Int
}

/// A disk to download.
struct NewGuestDisk: Equatable {
    var name: String
    var capacityGiB: Int
}

/// What Settings shows: the saved settings, those of the running session and what this Mac allows.
struct SettingsSnapshot: Equatable {
    struct GuestDisk: Equatable {
        static let minimumCapacityGiB = 16
        /// Of a new disk, if the Mac has the space.
        static let defaultCapacityGiB = 64

        var name: String
        /// The capacity that was chosen for it, or 0.
        var savedCapacityGiB: Int
        /// What its files can take while no capacity is saved.
        var sizeGiB: Int
        /// What its files take, with some room.
        var neededCapacityGiB: Int
        /// What its files and the Mac's free space are together.
        var availableCapacityGiB: Int
        /// The size of the volume that holds the disk.
        var maximumCapacityGiB: Int

        /// The same names scripts/guest-disk.sh accepts in VFM_INSTANCE.
        static func isValidName(_ name: String) -> Bool {
            !name.isEmpty && name.allSatisfy { ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "-" }
        }

        /// 0 when it is unknown.
        var capacityGiB: Int { savedCapacityGiB > 0 ? savedCapacityGiB : sizeGiB }

        /// 64 GiB, doubled until the files have room, then less in steps of 16 GiB until it fits on the Mac.
        static func recommendedCapacityGiB(needed: Int, available: Int) -> Int {
            var capacity = defaultCapacityGiB
            while capacity < needed + 4 { capacity *= 2 }
            while capacity > available, capacity > 16 { capacity -= 16 }
            return max(capacity, needed)
        }

        var recommendedCapacityGiB: Int {
            Self.recommendedCapacityGiB(needed: neededCapacityGiB, available: availableCapacityGiB)
        }

        private static let sizes = [16, 32, 48, 64, 128, 256, 512, 1024, 2048, 4096]

        /// What a new disk can have: the common sizes that fit on the Mac, and the recommended one.
        var choices: [Int] {
            let fitting = Self.sizes.filter { $0 <= availableCapacityGiB }
            return fitting.contains(recommendedCapacityGiB) ? fitting : (fitting + [recommendedCapacityGiB]).sorted()
        }

        /// CAPACITY, or what to use instead of it and why: the largest common size that fits on the Mac, or
        /// what the files need.
        func fitting(_ capacity: Int) -> (capacity: Int, warning: String?) {
            if capacity > max(availableCapacityGiB, neededCapacityGiB) {
                let size = Self.sizes.last { $0 <= availableCapacityGiB } ?? Self.minimumCapacityGiB
                return (max(size, neededCapacityGiB), "Only \(availableCapacityGiB) GiB fits on this Mac")
            }
            if capacity < Self.minimumCapacityGiB, neededCapacityGiB == Self.minimumCapacityGiB {
                return (neededCapacityGiB, "The minimum is \(neededCapacityGiB) GiB")
            }
            return capacity < neededCapacityGiB
                ? (neededCapacityGiB, "This disk’s files need \(neededCapacityGiB) GiB") : (capacity, nil)
        }
    }

    /// A new disk that the launcher is downloading, or why it could not.
    struct DiskAddition: Equatable {
        enum State: Equatable {
            /// FRACTION is how much is downloaded. It is nil before and after the download itself.
            case running(fraction: Double?)
            case failed(reason: String)
        }

        var name: String
        var capacityGiB: Int
        /// It becomes the disk to use when it is ready, unless the user chooses another one before.
        var isChosen = true
        var state: State

        var isRunning: Bool { if case .running = state { true } else { false } }
    }

    var buildVersion: String
    var hardware: String
    var host: HostResources
    var disks: [GuestDisk]
    /// The limits of a new disk.
    var newDisk: GuestDisk
    /// Nil once the new disk is ready.
    var diskAddition: DiskAddition?
    var saved: VMConfiguration
    var cameraQuality: String
    var audio: AudioSettings
    /// The settings the running virtual machine started with.
    var active: VMConfiguration?
    /// VRChat runs, so it can quit and open again with the saved settings.
    var canReopen: Bool
    var diskExpansionFailed: Bool
    var screenshotsUnavailable: Bool

    /// The Mac's chip and memory.
    var mac: String { "\(hardware) · \(host.memoryGiB) GB" }

    /// The disk that is being downloaded.
    var comingDisk: DiskAddition? { diskAddition?.isRunning == true ? diskAddition : nil }

    /// The settings, as the form names them, that VRChat runs with older ones of. The microphone and the camera change at once.
    var waitingForReopening: [String] {
        guard let active else { return [] }
        var names: [String] = []
        if active.instance != saved.instance {
            // Each disk has its own capacity.
            names.append("Disk to use")
        } else if active.diskCapacityGiB != saved.diskCapacityGiB {
            names.append("Maximum data capacity")
        }
        if active.cpus != saved.cpus { names.append("CPU cores") }
        if active.vcpuQoSEnabled != saved.vcpuQoSEnabled { names.append("vCPU QoS") }
        if active.memoryGiB != saved.memoryGiB { names.append("Guest memory") }
        if active.screenshotsFolder != saved.screenshotsFolder { names.append("Screenshots") }
        return names
    }

    func disk(_ name: String) -> GuestDisk? { disks.first { $0.name == name } }

    /// Not the only disk, and not the one that the virtual machine runs with.
    func canDelete(_ name: String) -> Bool {
        disks.contains { $0.name != name && $0.sizeGiB > 0 } && disk(name).map { $0.sizeGiB > 0 } == true
            && active?.instance != name
    }

    /// The capacity the form shows for the disk NAME. Without one, it is this Mac's default, so that the field is never
    /// empty at first.
    func capacityText(of name: String) -> String {
        guard let disk = disk(name) else { return "" }
        let capacity = disk.capacityGiB > 0 ? disk.capacityGiB : disk.recommendedCapacityGiB
        return capacity > 0 ? String(capacity) : ""
    }
}

/// What the form asks of the launcher. Messages are nil on success.
@MainActor
protocol SettingsActions: AnyObject {
    func settingsError(_ configuration: VMConfiguration) async -> String?
    func apply(_ configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings) async -> String?
    /// The folder the user chose, or nil to keep the current one.
    func chooseScreenshotsFolder(from current: String) async -> String?
    /// Starts to download a disk. The snapshot says how it is getting on.
    func addGuestDisk(_ disk: NewGuestDisk) async -> String?
    func cancelGuestDisk() async
    /// The user has read why the disk could not be downloaded.
    func dismissGuestDiskFailure() async
    /// Whether the disk that is being downloaded becomes the disk to use.
    func chooseComingDisk(_ isChosen: Bool) async
    func showGuestDiskLog() async
    func quitAndReopen() async
    /// Moves a disk to the Trash if the user confirms it.
    func deleteGuestDisk(_ name: String) async -> String?
}

/// The settings in the form. In the Settings window each change is saved at once (ADR-0072), and before the first launch
/// with Launch VRChat.
@MainActor
final class SettingsDraft: ObservableObject {
    @Published private(set) var snapshot: SettingsSnapshot
    @Published var configuration: VMConfiguration {
        didSet {
            error = nil
            guard configuration.instance != oldValue.instance else { return }
            // Each disk has its own capacity.
            takeSavedCapacity()
            capacityText = savedCapacityText
        }
    }
    /// Of the disk to use.
    @Published var capacityText: String { didSet { if capacityText != oldValue { error = nil } } }
    @Published var memoryText: String { didSet { if memoryText != oldValue { error = nil } } }
    /// Set while the sheet for a new disk is open.
    @Published var newDisk: NewDisk?
    @Published var cameraQuality: String { didSet { error = nil } }
    @Published var audio: AudioSettings { didSet { error = nil } }
    @Published private(set) var error: String?
    @Published private(set) var applying = false
    private let actions: any SettingsActions
    private let savesAtOnce: Bool

    struct NewDisk: Equatable {
        static let maximumNameLength = 32

        var name: String
        var capacityGiB: Int
        /// Why the launcher could not start to download it.
        var error: String?
    }

    init(snapshot: SettingsSnapshot, actions: any SettingsActions, savesAtOnce: Bool) {
        self.snapshot = snapshot
        self.actions = actions
        self.savesAtOnce = savesAtOnce
        configuration = snapshot.saved
        capacityText = snapshot.capacityText(of: snapshot.saved.instance)
        memoryText = String(snapshot.saved.memoryGiB)
        cameraQuality = snapshot.cameraQuality
        audio = snapshot.audio
    }

    /// Of the disk that is chosen here.
    private var savedCapacityText: String { snapshot.capacityText(of: configuration.instance) }

    var capacityEdited: Bool { capacityText != savedCapacityText }

    /// The edited one is only in capacityText.
    private func takeSavedCapacity() {
        let saved = snapshot.disk(configuration.instance)?.savedCapacityGiB ?? 0
        if configuration.diskCapacityGiB != saved { configuration.diskCapacityGiB = saved }
    }

    private var memoryEdited: Bool { memoryText != String(configuration.memoryGiB) }

    /// The disk that is being downloaded, while it is the one to use. It cannot be changed before it is ready.
    var comingDisk: SettingsSnapshot.DiskAddition? {
        snapshot.comingDisk.flatMap { $0.isChosen ? $0 : nil }
    }

    /// The disk to use in the form. The configuration has only disks that are ready.
    var chosenDisk: String {
        get { comingDisk?.name ?? configuration.instance }
        set {
            if let coming = snapshot.comingDisk, coming.isChosen != (newValue == coming.name) {
                snapshot.diskAddition?.isChosen.toggle()
                Task { await actions.chooseComingDisk(newValue == coming.name) }
            }
            if newValue != snapshot.comingDisk?.name { configuration.instance = newValue }
        }
    }

    /// Shows settings saved elsewhere and keeps what the user has edited here.
    func follow(_ new: SettingsSnapshot) {
        let old = snapshot, keepsCapacity = capacityEdited, keepsMemory = memoryEdited
        guard new != old else { return }
        // Only an edit makes a message out of date, and it would be gone as soon as the corrected number is saved.
        let message = error
        defer { error = message }
        snapshot = new
        var last = old.saved
        // The edited one is only in capacityText.
        last.diskCapacityGiB = configuration.diskCapacityGiB
        if configuration == last { configuration = new.saved }
        // The new disk is ready, and the launcher has chosen it.
        if let coming = old.comingDisk, new.comingDisk == nil, new.saved.instance == coming.name {
            configuration.instance = coming.name
        }
        // The chosen disk was deleted.
        if new.disk(configuration.instance) == nil { configuration.instance = new.saved.instance }
        takeSavedCapacity()
        if !keepsCapacity { capacityText = savedCapacityText }
        if !keepsMemory { memoryText = String(configuration.memoryGiB) }
        if cameraQuality == old.cameraQuality { cameraQuality = new.cameraQuality }
        if audio == old.audio { audio = new.audio }
    }

    private static func number(_ text: String) -> Int? { Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) }

    private var capacity: Int? { Self.number(capacityText) }

    /// The capacity that is possible in place of the edited one, and why.
    private var correctedCapacity: (capacity: Int, warning: String)? {
        guard capacityEdited, let capacity, let disk = snapshot.disk(configuration.instance), disk.sizeGiB > 0,
              case let (possible, warning?) = disk.fitting(capacity) else { return nil }
        return (possible, warning)
    }

    /// Opens the sheet for a new disk, with a name that is free.
    func nameNewDisk() {
        let number = (2...).first { snapshot.disk("disk-\($0)") == nil } ?? 2
        newDisk = .init(name: "disk-\(number)", capacityGiB: snapshot.newDisk.recommendedCapacityGiB)
    }

    /// What is wrong with the new disk's name.
    var newDiskNameWarning: String? {
        guard let name = newDisk?.name, !name.isEmpty else { return nil }
        if !SettingsSnapshot.GuestDisk.isValidName(name) { return "Use only the letters a to z, digits and hyphens." }
        return snapshot.disk(name) == nil ? nil : "There is already a disk with this name."
    }

    var canDownloadDisk: Bool { newDisk?.name.isEmpty == false && newDiskNameWarning == nil && !applying }

    /// The sheet closes once the launcher has started to download the disk.
    func downloadDisk() async {
        guard canDownloadDisk, let disk = newDisk else { return }
        applying = true
        defer { applying = false }
        let message = await actions.addGuestDisk(.init(name: disk.name, capacityGiB: disk.capacityGiB))
        if message == nil { newDisk = nil } else { newDisk?.error = message }
    }

    func cancelComingDisk() { Task { await actions.cancelGuestDisk() } }

    /// Why the new disk could not be downloaded, until the user has read it.
    var diskFailure: (name: String, reason: String)? {
        guard let addition = snapshot.diskAddition, case .failed(let reason) = addition.state else { return nil }
        return (addition.name, reason)
    }

    func dismissDiskFailure() {
        guard diskFailure != nil else { return }
        snapshot.diskAddition = nil
        Task { await actions.dismissGuestDiskFailure() }
    }

    func deleteDisk(_ name: String) async { error = await actions.deleteGuestDisk(name) }

    /// The configuration with the typed numbers, if the launcher accepts it.
    private func checkedConfiguration() async -> VMConfiguration? {
        var checked = configuration
        // The launcher says what is possible.
        checked.memoryGiB = Self.number(memoryText) ?? 0
        if capacityEdited {
            if let corrected = correctedCapacity {
                capacityText = String(corrected.capacity)
                error = "\(corrected.warning). The maximum data capacity is now \(capacityText) GiB."
                return nil
            }
            guard let capacity else {
                error = "Enter the maximum data capacity as a whole number in GiB."
                return nil
            }
            checked.diskCapacityGiB = capacity
        }
        error = await actions.settingsError(checked)
        return error == nil ? checked : nil
    }

    /// Saves what differs from the saved settings, except for a number that is still being typed.
    func save() async {
        guard savesAtOnce, configuration != snapshot.saved || cameraQuality != snapshot.cameraQuality
            || audio != snapshot.audio else { return }
        if let message = await actions.apply(configuration, cameraQuality: cameraQuality, audio: audio) {
            configuration = snapshot.saved
            capacityText = savedCapacityText
            memoryText = String(configuration.memoryGiB)
            cameraQuality = snapshot.cameraQuality
            audio = snapshot.audio
            error = message
        }
    }

    /// Takes the typed numbers into the configuration, which is then saved: with Return, when the user leaves the field and when the window closes. One that is not
    /// possible becomes the nearest that is, or the saved one, and the form says why.
    func takeNumbers() {
        guard savesAtOnce else { return }
        var message: String?
        if memoryEdited {
            let range = snapshot.host.memoryRange
            if let typed = Self.number(memoryText) {
                let memory = range.clamp(typed)
                if memory != typed { message = "Guest memory can be from \(range.lowerBound) to \(range.upperBound) GB." }
                configuration.memoryGiB = memory
            } else {
                message = "Enter the guest memory as a whole number in GB."
            }
            memoryText = String(configuration.memoryGiB)
        }
        if capacityEdited {
            if let corrected = correctedCapacity {
                capacityText = String(corrected.capacity)
                message = "\(corrected.warning). The maximum data capacity is now \(capacityText) GiB."
            } else if capacity == nil {
                capacityText = savedCapacityText
                message = "Enter the maximum data capacity as a whole number in GiB."
            }
            if capacityEdited, let capacity { configuration.diskCapacityGiB = capacity }
        }
        if let message { error = message }
    }

    /// Before the first launch, the button saves the settings.
    func launch(_ launch: SettingsForm.Launch) async {
        guard let checked = await checkedConfiguration() else { return }
        error = launch(checked, cameraQuality, audio)
    }

    func chooseScreenshotsFolder() async {
        if let folder = await actions.chooseScreenshotsFolder(from: configuration.screenshotsFolder) {
            configuration.screenshotsFolder = folder
        }
    }

    func showGuestDiskLog() { Task { await actions.showGuestDiskLog() } }

    func quitAndReopen() {
        // About a number that was corrected and saved before.
        error = nil
        takeNumbers()
        // A number that was not possible needs a look first.
        guard error == nil else { return }
        Task {
            await save()
            if error == nil { await actions.quitAndReopen() }
        }
    }
}

// MARK: - Rows

/// Which disk to use and its capacity.
private struct GuestDiskRows: View {
    @ObservedObject var draft: SettingsDraft
    let showsChoice: Bool

    private var disks: [MenuPicker.Choice] {
        let disks: [MenuPicker.Choice] = draft.snapshot.disks.map { disk in
            .init(id: disk.name, name: disk.name, detail: disk.capacityGiB > 0 ? "\(disk.capacityGiB) GiB" : nil)
        }
        // The installer may have put it in its place a moment before the launcher knows.
        guard let coming = draft.snapshot.comingDisk else { return disks }
        return disks.filter { $0.id != coming.name }
            + [.init(id: coming.name, name: coming.name, detail: "\(coming.capacityGiB) GiB")]
    }

    private var capacityHelp: String {
        let disk = draft.snapshot.disk(draft.configuration.instance)
        let limits = disk.map { " It can be from \($0.neededCapacityGiB) GiB to what fits on this Mac, now \($0.availableCapacityGiB) GiB." } ?? ""
        return "How much the files on this disk can take. Each disk has its own capacity. They use space on this Mac only as they are written.\(limits)"
    }

    /// The disk that is being downloaded has its capacity already.
    private var capacityText: Binding<String> {
        draft.comingDisk.map { .constant(String($0.capacityGiB)) } ?? $draft.capacityText
    }

    var body: some View {
        if showsChoice {
            LabeledContent {
                HStack(spacing: 2) {
                    // The new disk's progress is in the row that has the disk, and adds none (ADR-0073, ADR-0075).
                    if let coming = draft.snapshot.comingDisk { StopButton(disk: coming, stop: draft.cancelComingDisk) }
                    MenuPicker(title: "Disk to use", choices: disks,
                               // One disk is downloaded at a time.
                               add: .init(name: "New Disk…", isPossible: draft.snapshot.comingDisk == nil, perform: draft.nameNewDisk),
                               remove: .init(isPossible: draft.snapshot.canDelete(draft.chosenDisk)) { name in
                                   Task { await draft.deleteDisk(name) }
                               },
                               selection: $draft.chosenDisk)
                }
            } label: {
                Text("Disk to use")
                    .help("A folder in ~/Library/Application Support/VRChat for Mac/Instances with system.img and its SSH key.")
            }
        }
        LabeledContent {
            HStack(alignment: .firstTextBaseline) {
                if draft.snapshot.diskExpansionFailed, draft.comingDisk == nil {
                    RowNote("Not applied yet")
                        .help("Linux could not apply the maximum data capacity. VRChat will retry at the next launch.")
                }
                NumberField(title: "Maximum data capacity in GiB", unit: "GiB", text: capacityText, commit: draft.takeNumbers)
                    .disabled(draft.comingDisk != nil)
            }
        } label: {
            Text("Maximum data capacity").help(capacityHelp)
        }
    }
}

/// Stops a new disk. Around it, a ring shows how much is downloaded, and turns while that is not known. It is not a pause
/// button like the App Store's, because the download cannot go on later (ADR-0075).
private struct StopButton: View {
    let disk: SettingsSnapshot.DiskAddition
    let stop: () -> Void
    @State private var isTurning = false

    private var fraction: Double? { if case .running(let fraction) = disk.state { fraction } else { nil } }

    private var status: String {
        guard let fraction else { return "Preparing “\(disk.name)”…" }
        return "Downloading “\(disk.name)”: \(fraction.formatted(.percent.precision(.fractionLength(0))))"
    }

    var body: some View {
        Button(action: stop) {
            ZStack {
                if let fraction {
                    Circle().stroke(.quaternary, lineWidth: 2.5)
                    Circle()
                        .trim(from: 0, to: fraction)
                        .stroke(.tint, style: .init(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.3), value: fraction)
                } else {
                    Circle()
                        .trim(from: 0, to: 0.85)
                        .stroke(.tertiary, style: .init(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(isTurning ? 360 : 0))
                        .animation(.linear(duration: 1).repeatForever(autoreverses: false), value: isTurning)
                        .onAppear { isTurning = true }
                        .onDisappear { isTurning = false }
                }
                RoundedRectangle(cornerRadius: 1.5).fill(.tint).frame(width: 6, height: 6)
            }
            .frame(width: 17, height: 17)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(status)\nClick to stop.")
        .accessibilityLabel("Stop downloading “\(disk.name)”")
        .accessibilityValue(status)
    }
}

/// Asks for a new disk's name and capacity, like the sheets of Disk Utility (ADR-0069).
private struct NewDiskSheet: View {
    @ObservedObject var draft: SettingsDraft
    @FocusState private var isNaming: Bool

    /// SwiftUI also reads and sets these while the sheet closes.
    private var name: Binding<String> {
        Binding { draft.newDisk?.name ?? "" } set: { typed in
            draft.newDisk?.name = typed
            draft.newDisk?.error = nil
        }
    }

    private var capacity: Binding<Int> {
        Binding { draft.newDisk?.capacityGiB ?? 0 } set: { draft.newDisk?.capacityGiB = $0 }
    }

    /// Folder names have no capital letters, spaces or underscores.
    private func folderName(_ typed: String) -> String {
        String(typed.lowercased().map { $0 == " " || $0 == "_" ? "-" : $0 }.prefix(SettingsDraft.NewDisk.maximumNameLength))
    }

    private var problem: String? { draft.newDiskNameWarning ?? draft.newDisk?.error }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("New Guest Disk").font(.headline).accessibilityAddTraits(.isHeader)
                Text("Downloads Linux, about 260 MB. The disk has its own Steam sign-in and VRChat.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding([.horizontal, .top], 20)
            Form {
                Section {
                    TextField("Name", text: name)
                        .focused($isNaming)
                        // Not in the binding: the field would go on showing what was typed.
                        .onChange(of: name.wrappedValue) { _, typed in
                            if draft.newDisk != nil, folderName(typed) != typed { draft.newDisk?.name = folderName(typed) }
                        }
                    Picker("Maximum data capacity", selection: capacity) {
                        ForEach(draft.snapshot.newDisk.choices, id: \.self) { size in
                            Text(size == draft.snapshot.newDisk.recommendedCapacityGiB ? "\(size) GiB (recommended)" : "\(size) GiB")
                                .tag(size)
                        }
                    }
                } footer: {
                    // Always there, so that the sheet keeps its size.
                    Text(problem ?? " ")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityHidden(problem == nil)
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { draft.newDisk = nil }.keyboardShortcut(.cancelAction)
                Button("Download") { Task { await draft.downloadDisk() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canDownloadDisk)
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(width: 420)
        .onAppear { isNaming = true }
        .background(EditShortcuts())
        // The launcher quits when the game closes, also with this open.
        .presentationPreventsAppTermination(false)
    }
}

extension NSApplication {
    /// The Edit menu's shortcuts. When Settings is opened from the game, it belongs to an accessory app with no
    /// visible menu bar.
    func performEditShortcut(with event: NSEvent) -> Bool {
        activationPolicy() == .accessory && mainMenu?.item(withTitle: "Edit")?.submenu?.performKeyEquivalent(with: event) == true
    }
}

/// A sheet is a window of its own, which SwiftUI makes.
private struct EditShortcuts: NSViewRepresentable {
    private final class Shortcuts: NSView {
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            NSApp.performEditShortcut(with: event) || super.performKeyEquivalent(with: event)
        }
    }

    func makeNSView(context: Context) -> NSView { Shortcuts() }
    func updateNSView(_ view: NSView, context: Context) {}
}

private struct VirtualMachineRows: View {
    @ObservedObject var draft: SettingsDraft
    let showsQoS: Bool

    private var host: HostResources { draft.snapshot.host }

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

    private func name(ofCPUs count: Int) -> String {
        if count == host.defaultCPUs { return "\(count) (recommended)" }
        return count == host.logicalCores ? "\(count) (all)" : String(count)
    }

    var body: some View {
        // A short list, so there is no value that has to be shown beside a stepper (ADR-0058).
        LabeledContent {
            Picker("CPU cores", selection: $draft.configuration.cpus) {
                ForEach(Array(host.cpuRange), id: \.self) { Text(name(ofCPUs: $0)).tag($0) }
            }
            .labelsHidden()
        } label: {
            Text("CPU cores").help(cpuHelp)
        }
        if showsQoS {
            Toggle("vCPU QoS", isOn: $draft.configuration.vcpuQoSEnabled)
                .help("Prefer performance cores for the virtual machine’s CPU threads.")
        }
        LabeledContent {
            HStack(alignment: .firstTextBaseline) {
                // The menu above names its recommended choice, and a field cannot.
                if draft.memoryText != String(host.defaultMemoryGiB) { RowNote("Recommended: \(host.defaultMemoryGiB) GB") }
                NumberField(title: "Guest memory in GB", unit: "GB", text: $draft.memoryText, commit: draft.takeNumbers)
            }
        } label: {
            Text("Guest memory").help(memoryHelp)
        }
    }
}

/// Something to know about a setting, before its control. In the same line, because no row may change its height (ADR-0075).
private struct RowNote: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View { Text(text).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
}

/// A number to type, at the end of its row.
private struct NumberField: View {
    let title: LocalizedStringKey
    let unit: String
    @Binding var text: String
    /// With Return, and when the user leaves the field.
    let commit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack {
            TextField(title, text: $text)
                .labelsHidden()
                .focused($isFocused)
                .onSubmit(commit)
                .onChange(of: isFocused) { if !isFocused { commit() } }
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
            Text(unit)
        }
    }
}

private struct ScreenshotRows: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        LabeledContent("Save to") {
            HStack(alignment: .firstTextBaseline) {
                if draft.snapshot.screenshotsUnavailable {
                    RowNote("Inside the VM for now")
                        .help("The virtual machine could not open \(draft.configuration.screenshotsFolder).")
                } else {
                    Text((draft.configuration.screenshotsFolder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(draft.configuration.screenshotsFolder)
                }
                Button("Choose…") { Task { await draft.chooseScreenshotsFolder() } }
            }
        }
    }
}

private enum CameraQuality {
    static let choices: [MenuPicker.Choice] = [
        .init(id: "low", name: "Low", detail: "240 × 180, 10 fps"),
        .init(id: "balanced", name: "Balanced", detail: "320 × 240, 15 fps"),
        .init(id: "high", name: "High", detail: "400 × 300, 15 fps"),
    ]
}

/// A menu of a few named choices. Below them, it has what else can be done with them, like the Mac's menus of printers
/// and print presets (ADR-0058).
private struct MenuPicker: View {
    struct Choice: Identifiable {
        let id: String
        let name: String
        var detail: String?
    }

    struct Addition {
        let name: String
        let isPossible: Bool
        let perform: () -> Void
    }

    struct Removal {
        /// Of the selected choice.
        let isPossible: Bool
        let perform: (String) -> Void
    }

    let title: LocalizedStringKey
    let choices: [Choice]
    var add: Addition?
    var remove: Removal?
    @Binding var selection: String

    var body: some View {
        Picker(title, selection: menuItem) {
            ForEach(choices) { choice in
                Text(choice.detail.map { "\(choice.name) (\($0))" } ?? choice.name).tag(choice.id)
            }
            if add != nil || remove != nil { Divider() }
            if let add { Text(add.name).tag(Self.addItem).selectionDisabled(!add.isPossible) }
            if let remove {
                Text("Delete “\(selection)”…").tag(Self.removeItem).selectionDisabled(!remove.isPossible)
            }
        }
        .labelsHidden()
    }

    // No choice has these names.
    private static let addItem = "\0add", removeItem = "\0remove"

    private var menuItem: Binding<String> {
        Binding { selection } set: { item in
            switch item {
            case Self.addItem: add?.perform()
            case Self.removeItem: remove?.perform(selection)
            default: selection = item
            }
        }
    }
}

// MARK: - The Settings window

/// All settings (ADR-0069). Before the first launch, only what VRChat may need to start (ADR-0058).
struct SettingsForm: View {
    /// Saves the settings and starts VRChat. Returns why it could not.
    typealias Launch = (VMConfiguration, _ cameraQuality: String, _ audio: AudioSettings) -> String?

    let snapshot: SettingsSnapshot
    /// Set only before the first launch.
    let launch: Launch?
    @StateObject private var draft: SettingsDraft
    @State private var scrollPosition = ScrollPosition()
    /// What the bar at the bottom said before the form last moved.
    @State private var lastBarTexts: [String] = []

    init(snapshot: SettingsSnapshot, actions: any SettingsActions, launch: Launch?) {
        self.snapshot = snapshot
        self.launch = launch
        _draft = StateObject(wrappedValue: SettingsDraft(snapshot: snapshot, actions: actions, savesAtOnce: launch == nil))
    }

    /// The form scrolls under the header and the Liquid Glass buttons, and is blurred there (ADR-0057).
    var body: some View {
        form
            .safeAreaBar(edge: .top) { header.padding(.top, 4).padding(.bottom, 18) }
            .safeAreaBar(edge: .bottom) { footer }
            .onChange(of: draft.configuration) { save() }
            .onChange(of: draft.audio) { save() }
            .onChange(of: draft.cameraQuality) { save() }
            // What was typed last. The field keeps the focus as the window closes.
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { _ in
                draft.takeNumbers()
                save()
            }
            // The header is beside the window's buttons.
            .ignoresSafeArea(.container, edges: .top)
            .onChange(of: snapshot) { _, new in draft.follow(new) }
            .alert("“\(draft.diskFailure?.name ?? "")” couldn’t be downloaded",
                   isPresented: Binding { draft.diskFailure != nil && draft.newDisk == nil } set: { if !$0 { draft.dismissDiskFailure() } }) {
                Button("OK") {}
                Button("Show Log", action: draft.showGuestDiskLog)
            } message: {
                Text(draft.diskFailure?.reason ?? "")
            }
            .sheet(isPresented: Binding { draft.newDisk != nil } set: { if !$0 { draft.newDisk = nil } }) {
                NewDiskSheet(draft: draft)
            }
    }

    private func save() { Task { await draft.save() } }

    private var header: some View {
        VStack(spacing: 2) {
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
            if launch != nil {
                // Under the title and not in a row, like the text in Apple's Setup Assistant (ADR-0058).
                Text("You can change these settings later in VRChat > Settings.")
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 2)
    }

    private var form: some View {
        Form {
            if launch == nil { liveSections }
            Section {
                // The first launch uses the default disk.
                GuestDiskRows(draft: draft, showsChoice: launch == nil)
            } header: {
                Text("Guest disk")
            }
            Section {
                VirtualMachineRows(draft: draft, showsQoS: launch == nil)
            } header: {
                Text("Virtual machine")
            }
            Section {
                ScreenshotRows(draft: draft)
            } header: {
                Text("Screenshots")
            }
        }
        .formStyle(.grouped)
        .scrollPosition($scrollPosition)
        .onScrollGeometryChange(for: Bool.self) { $0.visibleRect.maxY >= $0.contentSize.height - 1 } action: { wasAtEnd, isAtEnd in
            // The bar has appeared or grown, and covers the last rows. They were visible a moment ago.
            if wasAtEnd, !isAtEnd, barTexts != lastBarTexts, launch == nil {
                withAnimation { scrollPosition.scrollTo(edge: .bottom) }
            }
        }
        // After the form has moved.
        .onChange(of: barTexts) { _, new in Task { lastBarTexts = new } }
        // The window of the first launch has the size of its settings.
        .scrollDisabled(launch != nil)
    }

    private var barTexts: [String] { [draft.error].compactMap(\.self) + snapshot.waitingForReopening }

    /// They change VRChat while it runs, at once.
    @ViewBuilder
    private var liveSections: some View {
        Section("Microphone") {
            ForEach(MicrophoneEffect.allCases) { effect in
                Toggle(effect.title, isOn: $draft.audio[dynamicMember: effect.setting]).help(effect.help)
            }
        }
        Section("Camera") {
            LabeledContent("Quality") {
                MenuPicker(title: "Camera quality", choices: CameraQuality.choices, selection: $draft.cameraQuality)
            }
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let launch {
            launchFooter(launch)
        } else if draft.error != nil || !snapshot.waitingForReopening.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                errorText
                if !snapshot.waitingForReopening.isEmpty { reopening }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // The text is under the sections' titles, and the button under the edge of their rows.
            .padding(.leading, 30)
            .padding(.trailing, 20)
            .padding(.top, 12)
            .padding(.bottom, 16)
        }
    }

    /// The words are macOS's for a new permission, and those of Feedback Assistant. The button has the shape and size of an
    /// alert's, in gray, because the changes are saved already (ADR-0075).
    private var reopening: some View {
        let settings = snapshot.waitingForReopening
        let changes = settings.count == 1 ? "this change" : "these changes"
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(snapshot.canReopen ? "Quit VRChat for \(changes) to take effect."
                    : "\(changes.prefix(1).uppercased())\(changes.dropFirst()) will take effect next time you open VRChat.")
                Text(settings.formatted(.list(type: .and)))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if snapshot.canReopen {
                Button("Quit & Reopen", action: draft.quitAndReopen)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.large)
                    .fixedSize()
            }
        }
    }

    /// One large, centered button, like in the welcome windows of Apple's apps (ADR-0058). The window's close button quits.
    private func launchFooter(_ launch: @escaping Launch) -> some View {
        VStack(spacing: 10) {
            errorText.multilineTextAlignment(.center)
            Button { Task { await draft.launch(launch) } } label: {
                DefaultLabel("Launch VRChat").frame(maxWidth: .infinity)
            }
            .modifier(GlassButton(isDefault: true))
            .controlSize(.large)
            .frame(width: 200)
            .keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 30)
    }

    @ViewBuilder
    private var errorText: some View {
        if let error = draft.error {
            Text(error)
                .font(.footnote)
                .foregroundStyle(.red)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

/// A button of the launcher's windows: Liquid Glass, in the accent color for the default one.
struct GlassButton: ViewModifier {
    var isDefault = false

    func body(content: Content) -> some View {
        Group {
            if isDefault { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
    }
}

/// The label of a default GlassButton. The system's own is light blue on the accent color, and only a color
/// on the label itself changes it. In an inactive window or disabled, the button is gray and keeps the system's.
struct DefaultLabel: View {
    let title: LocalizedStringKey
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.appearsActive) private var appearsActive

    init(_ title: LocalizedStringKey) { self.title = title }

    var body: some View {
        if isEnabled, appearsActive {
            Text(title).foregroundStyle(.white)
        } else {
            Text(title)
        }
    }
}
