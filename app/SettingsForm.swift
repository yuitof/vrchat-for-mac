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

/// A disk to create.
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

    /// A new disk that the launcher is creating, or why it could not.
    struct DiskAddition: Equatable {
        enum State: Equatable {
            case running(step: String)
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
    /// The settings a new installation has on this Mac, for the saved disk.
    var defaults: VMConfiguration
    var defaultCameraQuality: String
    /// The settings the running virtual machine started with.
    var active: VMConfiguration?
    var diskExpansionFailed: Bool
    var screenshotsUnavailable: Bool

    /// The Mac's chip and memory.
    var mac: String { "\(hardware) · \(host.memoryGiB) GB" }

    /// The disk that is being created.
    var comingDisk: DiskAddition? { diskAddition?.isRunning == true ? diskAddition : nil }

    func disk(_ name: String) -> GuestDisk? { disks.first { $0.name == name } }

    /// Not the only disk, and not the one that the virtual machine runs with.
    func canDelete(_ name: String) -> Bool {
        disks.contains { $0.name != name && $0.sizeGiB > 0 } && disk(name).map { $0.sizeGiB > 0 } == true
            && active?.instance != name
    }

    /// The capacity the form shows for the disk NAME. Without one, it is this Mac's default, so that the field is never
    /// empty at first.
    func capacityText(of name: String) -> String {
        guard let capacity = disk(name)?.capacityGiB, capacity > 0 else { return recommendedCapacityText(of: name) }
        return String(capacity)
    }

    /// The capacity Reset fills in for the disk NAME.
    func recommendedCapacityText(of name: String) -> String { Self.text(disk(name)?.recommendedCapacityGiB) }

    private static func text(_ capacity: Int?) -> String { capacity.map { $0 > 0 ? String($0) : "" } ?? "" }

    /// The defaults for the same disk, without its capacity, which the form edits as text.
    func restoringDefaults(in configuration: VMConfiguration) -> VMConfiguration {
        var restored = defaults
        restored.instance = configuration.instance
        restored.diskCapacityGiB = configuration.diskCapacityGiB
        return restored
    }
}

/// What the form asks of the launcher. Messages are nil on success.
@MainActor
protocol SettingsActions: AnyObject {
    func settingsError(_ configuration: VMConfiguration) async -> String?
    func confirmSettingsApply() async -> Bool
    func apply(_ configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings) async -> String?
    /// The folder the user chose, or nil to keep the current one.
    func chooseScreenshotsFolder(from current: String) async -> String?
    /// Starts to create a disk. The snapshot says how it is getting on.
    func addGuestDisk(_ disk: NewGuestDisk) async -> String?
    func cancelGuestDisk() async
    /// Whether the disk that is being created becomes the disk to use.
    func chooseComingDisk(_ isChosen: Bool) async
    func showGuestDiskLog() async
    /// Moves a disk to the Trash if the user confirms it.
    func deleteGuestDisk(_ name: String) async -> String?
}

/// Asked before saving settings that the running session does not use yet.
enum SettingsConfirmation {
    static let message = """
        Changes to the guest disk, virtual machine or screenshot folder take effect the next time you open VRChat.
        """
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
            guard configuration.instance != oldValue.instance else { return }
            // Each disk has its own capacity.
            takeSavedCapacity()
            capacityText = savedCapacityText
        }
    }
    /// Of the disk to use.
    @Published var capacityText: String { didSet { if capacityText != oldValue { error = nil } } }
    /// Set while the sheet for a new disk is open.
    @Published var newDisk: NewDisk?
    @Published var cameraQuality: String { didSet { error = nil } }
    @Published var audio: AudioSettings { didSet { error = nil } }
    @Published private(set) var error: String?
    @Published private(set) var applying = false
    private let actions: any SettingsActions

    struct NewDisk: Equatable {
        static let maximumNameLength = 32

        var name: String
        var capacityGiB: Int
        /// Why the launcher could not start to create it.
        var error: String?
    }

    init(snapshot: SettingsSnapshot, actions: any SettingsActions) {
        self.snapshot = snapshot
        self.actions = actions
        configuration = snapshot.saved
        capacityText = snapshot.capacityText(of: snapshot.saved.instance)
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

    /// What Apply saves. The sound and the camera are saved at once (saveLive).
    var hasChanges: Bool { configuration != snapshot.saved || capacityEdited }

    /// The disk that is being created, while it is the one to use. It cannot be changed before it is ready.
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

    var showsDefaults: Bool {
        configuration == snapshot.restoringDefaults(in: configuration)
            && (comingDisk != nil || capacityText == snapshot.recommendedCapacityText(of: configuration.instance))
            && cameraQuality == snapshot.defaultCameraQuality && audio == defaultAudio
    }

    /// Fill the form with this Mac's defaults, which Apply saves. The disk stays, because another one has another
    /// Steam sign-in.
    func restoreDefaults() {
        configuration = snapshot.restoringDefaults(in: configuration)
        // The form does not show the other disk's capacity then.
        if comingDisk == nil { capacityText = snapshot.recommendedCapacityText(of: configuration.instance) }
        cameraQuality = snapshot.defaultCameraQuality
        audio = defaultAudio
    }

    /// The volume and the fixed gain are not shown, so they stay.
    private var defaultAudio: AudioSettings {
        let standard = AudioSettings()
        var audio = audio
        audio.echoSuppression = standard.echoSuppression
        audio.isolation = standard.isolation
        audio.automaticGain = standard.automaticGain
        return audio
    }

    /// Shows settings saved elsewhere and keeps what the user has edited here.
    func follow(_ new: SettingsSnapshot) {
        let old = snapshot, keepsCapacity = capacityEdited
        guard new != old else { return }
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
        if cameraQuality == old.cameraQuality { cameraQuality = new.cameraQuality }
        if audio == old.audio { audio = new.audio }
    }

    private var capacity: Int? { Int(capacityText.trimmingCharacters(in: .whitespacesAndNewlines)) }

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

    var canCreateDisk: Bool { newDisk?.name.isEmpty == false && newDiskNameWarning == nil && !applying }

    /// The sheet closes once the launcher has started to create the disk.
    func createDisk() async {
        guard canCreateDisk, let disk = newDisk else { return }
        applying = true
        defer { applying = false }
        let message = await actions.addGuestDisk(.init(name: disk.name, capacityGiB: disk.capacityGiB))
        if message == nil { newDisk = nil } else { newDisk?.error = message }
    }

    func cancelComingDisk() { Task { await actions.cancelGuestDisk() } }

    func deleteDisk(_ name: String) async { error = await actions.deleteGuestDisk(name) }

    /// The configuration with the edited capacity, if the launcher accepts it.
    private func checkedConfiguration() async -> VMConfiguration? {
        var checked = configuration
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
        if capacityEdited { capacityText = String(checked.diskCapacityGiB) }
        return true
    }

    /// Saves the sound and the camera, which change while VRChat runs, and leaves the other changes for Apply.
    func saveLive() async {
        guard cameraQuality != snapshot.cameraQuality || audio != snapshot.audio else { return }
        if let message = await actions.apply(snapshot.saved, cameraQuality: cameraQuality, audio: audio) {
            cameraQuality = snapshot.cameraQuality
            audio = snapshot.audio
            error = message
        }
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

    func showGuestDiskLog() { Task { await actions.showGuestDiskLog() } }

    /// The virtual machine runs with another disk than the saved one, or with another capacity.
    var guestDiskChangePending: Bool {
        if comingDisk != nil { return snapshot.active != nil }
        return pending(\.instance) || (!capacityEdited && pending(\.diskCapacityGiB))
    }

    /// The virtual machine runs with other settings than the saved ones.
    var virtualMachineChangesPending: Bool {
        pending(\.cpus) || pending(\.vcpuQoSEnabled) || pending(\.memoryGiB)
    }

    var screenshotChangesPending: Bool { pending(\.screenshotsFolder) }

    private func pending<Value: Equatable>(_ keyPath: KeyPath<VMConfiguration, Value>) -> Bool {
        guard let active = snapshot.active else { return false }
        let saved = snapshot.saved[keyPath: keyPath]
        return active[keyPath: keyPath] != saved && configuration[keyPath: keyPath] == saved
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

    /// The disk that is being created has its capacity already.
    private var capacityText: Binding<String> {
        draft.comingDisk.map { .constant(String($0.capacityGiB)) } ?? $draft.capacityText
    }

    var body: some View {
        if showsChoice {
            LabeledContent {
                MenuPicker(title: "Disk to use", choices: disks,
                           add: draft.snapshot.comingDisk == nil ? .init(name: "New Disk…", perform: draft.nameNewDisk) : nil,
                           remove: .init(isPossible: draft.snapshot.canDelete(draft.chosenDisk)) { name in
                               Task { await draft.deleteDisk(name) }
                           },
                           selection: $draft.chosenDisk)
            } label: {
                Text("Disk to use")
                    .help("A folder in ~/Library/Application Support/VRChat for Mac/Instances with system.img and its SSH key.")
            }
        }
        LabeledContent {
            NumberField(title: "Maximum data capacity in GiB", unit: "GiB", text: capacityText)
                .disabled(draft.comingDisk != nil)
        } label: {
            Text("Maximum data capacity").help(capacityHelp)
        }
        if draft.snapshot.diskExpansionFailed {
            Text("Linux could not apply the maximum data capacity. VRChat will retry at the next launch.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if let addition = draft.snapshot.diskAddition { DiskAdditionRow(draft: draft, addition: addition) }
    }
}

/// How the new disk is getting on, or why there is none.
private struct DiskAdditionRow: View {
    @ObservedObject var draft: SettingsDraft
    let addition: SettingsSnapshot.DiskAddition

    var body: some View {
        switch addition.state {
        case .running(let step):
            LabeledContent {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Button("Cancel", action: draft.cancelComingDisk)
                }
            } label: {
                Text("Creating “\(addition.name)”")
                Text("\(step)…")
            }
        case .failed(let reason):
            LabeledContent {
                Button("Show Log", action: draft.showGuestDiskLog)
            } label: {
                Text("Could not create “\(addition.name)”")
                Text(reason)
            }
        }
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
                Text("With its own Steam sign-in and VRChat. Downloads about 260 MB.")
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
                Button("Create") { Task { await draft.createDisk() } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canCreateDisk)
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
            MemoryField(memoryGiB: $draft.configuration.memoryGiB)
        } label: {
            Text("Guest memory").help(memoryHelp)
        }
    }
}

/// A number to type, at the end of its row.
private struct NumberField: View {
    let title: LocalizedStringKey
    let unit: String
    @Binding var text: String

    var body: some View {
        HStack {
            TextField(title, text: $text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
            Text(unit)
        }
    }
}

/// The guest's memory, to type like the disk's capacity. The launcher checks it.
private struct MemoryField: View {
    /// 0 while the field has no number.
    @Binding var memoryGiB: Int
    @State private var text = ""

    private var typed: Int { Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }

    var body: some View {
        NumberField(title: "Guest memory in GB", unit: "GB", text: $text)
            .onChange(of: text) { memoryGiB = typed }
            .onChange(of: memoryGiB, initial: true) { if typed != memoryGiB { text = String(memoryGiB) } }
    }
}

private struct ScreenshotRows: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        LabeledContent("Save to") {
            HStack {
                Text((draft.configuration.screenshotsFolder as NSString).abbreviatingWithTildeInPath)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(draft.configuration.screenshotsFolder)
                Button("Choose…") { Task { await draft.chooseScreenshotsFolder() } }
            }
        }
        if draft.snapshot.screenshotsUnavailable {
            Text("Screenshots will be saved inside the VM.")
                .font(.footnote)
                .foregroundStyle(.secondary)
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
            if let add { Text(add.name).tag(Self.addItem) }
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
    let openPictures: () -> Void
    /// Asks first.
    let uninstall: () -> Void
    @StateObject private var draft: SettingsDraft

    init(snapshot: SettingsSnapshot, actions: any SettingsActions,
         openPictures: @escaping () -> Void, uninstall: @escaping () -> Void, launch: Launch?) {
        self.snapshot = snapshot
        self.openPictures = openPictures
        self.uninstall = uninstall
        self.launch = launch
        _draft = StateObject(wrappedValue: SettingsDraft(snapshot: snapshot, actions: actions))
    }

    /// The form scrolls under the header and the Liquid Glass buttons, and is blurred there (ADR-0057).
    var body: some View {
        form
            .safeAreaBar(edge: .top) { header.padding(.top, 4).padding(.bottom, 18) }
            .safeAreaBar(edge: .bottom) { footer }
            // The header is beside the window's buttons.
            .ignoresSafeArea(.container, edges: .top)
            .onChange(of: snapshot) { _, new in draft.follow(new) }
            .sheet(isPresented: Binding { draft.newDisk != nil } set: { if !$0 { draft.newDisk = nil } }) {
                NewDiskSheet(draft: draft)
            }
    }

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
            } footer: {
                nextLaunchNote(visible: draft.guestDiskChangePending)
            }
            Section {
                VirtualMachineRows(draft: draft, showsQoS: launch == nil)
            } header: {
                Text("Virtual machine")
            } footer: {
                nextLaunchNote(visible: draft.virtualMachineChangesPending)
            }
            Section {
                ScreenshotRows(draft: draft)
                if launch == nil {
                    LabeledContent("Pictures from VRChat") { Button("Open VRChat Pictures", action: openPictures) }
                }
            } header: {
                Text("Screenshots")
            } footer: {
                nextLaunchNote(visible: draft.screenshotChangesPending)
            }
            if launch == nil {
                Section { LabeledContent("VRChat for Mac") { Button("Uninstall…", action: uninstall) } }
            }
        }
        .formStyle(.grouped)
        // The window of the first launch has the size of its settings.
        .scrollDisabled(launch != nil)
    }

    /// They change VRChat while it runs, at once.
    @ViewBuilder
    private var liveSections: some View {
        Section("Microphone") {
            ForEach(MicrophoneEffect.allCases) { effect in
                Toggle(effect.title, isOn: $draft.audio[dynamicMember: effect.setting]).help(effect.help)
            }
        }
        .onChange(of: draft.audio) { Task { await draft.saveLive() } }
        Section("Camera") {
            LabeledContent("Quality") {
                MenuPicker(title: "Camera quality", choices: CameraQuality.choices, selection: $draft.cameraQuality)
            }
        }
        .onChange(of: draft.cameraQuality) { Task { await draft.saveLive() } }
    }

    @ViewBuilder
    private var footer: some View {
        if let launch {
            launchFooter(launch)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                errorText
                HStack {
                    Button("Reset") { draft.restoreDefaults() }
                        .modifier(GlassButton())
                        .disabled(draft.showsDefaults)
                        .help("Use this Mac’s recommended settings. Apply saves those for the guest disk, virtual machine and screenshots.")
                    Spacer()
                    Button { Task { _ = await draft.apply() } } label: { DefaultLabel("Apply") }
                        .modifier(GlassButton(isDefault: true))
                        .disabled(!draft.hasChanges || draft.applying)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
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
