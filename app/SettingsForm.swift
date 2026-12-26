// SPDX-License-Identifier: MIT
//
// What Settings shows and edits. The launcher's Settings window lays it out as a Mac form (here),
// and the game window's sidebar as Liquid Glass (GameSidebar.swift). The sidebar runs in the
// executor's process, so both work on a snapshot and ask the launcher to check and save changes.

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
struct NewGuestDisk: Codable, Equatable {
    var name: String
    var capacityGiB: Int
}

/// What Settings shows: the saved settings, those of the running session and what this Mac allows.
struct SettingsSnapshot: Codable, Equatable {
    struct GuestDisk: Codable, Equatable {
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
                ? (neededCapacityGiB, "This disk’s files need \(neededCapacityGiB) GiB") : (capacity, nil)
        }
    }

    /// A new disk that the launcher is creating, or why it could not.
    struct DiskAddition: Codable, Equatable {
        enum State: Codable, Equatable {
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
    /// The folders that the sidebar offers for screenshots.
    var screenshotsFolders: [String]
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
            if configuration.memoryGiB != oldValue.memoryGiB { memoryCorrection = nil }
            guard configuration.instance != oldValue.instance else { return }
            // Each disk has its own capacity.
            takeSavedCapacity()
            capacityText = savedCapacityText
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
    /// Set while the user names a new disk. The form then shows its capacity, not the chosen disk's.
    @Published var newDisk: NewDisk? { didSet { error = nil } }
    @Published var cameraQuality: String { didSet { error = nil } }
    @Published var audio: AudioSettings { didSet { error = nil } }
    @Published private(set) var error: String?
    @Published private(set) var applying = false
    private let actions: any SettingsActions

    struct NewDisk: Equatable {
        static let maximumNameLength = 32

        var name = ""
        var capacityText: String { didSet { if capacityText != oldValue { capacityCorrection = nil } } }
        var capacityCorrection: String?
        /// When the capacity was corrected.
        var corrected: ContinuousClock.Instant?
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

    var hasChanges: Bool {
        configuration != snapshot.saved || capacityEdited || cameraQuality != snapshot.cameraQuality
            || audio != snapshot.audio
    }

    /// The disk that is being created, while it is the one to use. It cannot be changed before it is ready.
    var comingDisk: SettingsSnapshot.DiskAddition? {
        snapshot.comingDisk.flatMap { newDisk == nil && $0.isChosen ? $0 : nil }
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

    /// What a view shows of the settings. Reset leaves the others as they are.
    enum Scope {
        case all
        /// The sidebar has the sound's settings beside its own button.
        case withoutSound
        /// What VRChat may need before it starts: no sound, camera or vCPU QoS.
        case essential
    }

    private func defaults(for scope: Scope) -> VMConfiguration {
        var defaults = snapshot.restoringDefaults(in: configuration)
        if scope == .essential { defaults.vcpuQoSEnabled = configuration.vcpuQoSEnabled }
        return defaults
    }

    func showsDefaults(_ scope: Scope) -> Bool {
        configuration == defaults(for: scope)
            && (comingDisk != nil || capacityText == snapshot.recommendedCapacityText(of: configuration.instance))
            && (scope == .essential || cameraQuality == snapshot.defaultCameraQuality)
            && (scope != .all || audio == AudioSettings())
    }

    /// Fill the form with this Mac's defaults; Apply saves them and Cancel discards them. The disk stays,
    /// because another one has another Steam sign-in.
    func restoreDefaults(_ scope: Scope) {
        configuration = defaults(for: scope)
        // The form does not show the other disk's capacity then.
        if comingDisk == nil { capacityText = snapshot.recommendedCapacityText(of: configuration.instance) }
        if scope != .essential { cameraQuality = snapshot.defaultCameraQuality }
        if scope == .all { audio = AudioSettings() }
    }

    func discardChanges() {
        configuration = snapshot.saved
        capacityText = savedCapacityText
        cameraQuality = snapshot.cameraQuality
        audio = snapshot.audio
    }

    typealias Settings = (configuration: VMConfiguration, cameraQuality: String, audio: AudioSettings)

    /// Whether the capacity was edited since SENT was saved, or since the last snapshot.
    private func capacityEdited(since sent: VMConfiguration?) -> Bool {
        guard let sent, sent.instance == configuration.instance, sent.diskCapacityGiB > 0 else { return capacityEdited }
        return capacityText != String(sent.diskCapacityGiB)
    }

    /// Shows settings saved elsewhere and keeps what the user has edited here. SENT is what was saved from
    /// here just now: what differs from that was edited since, also if it is again as it was before.
    func follow(_ new: SettingsSnapshot, sent: Settings? = nil) {
        let old = snapshot, keepsCapacity = capacityEdited(since: sent?.configuration)
        guard new != old else { return }
        snapshot = new
        var last = sent ?? (old.saved, old.cameraQuality, old.audio)
        // The edited one is only in capacityText.
        last.configuration.diskCapacityGiB = configuration.diskCapacityGiB
        if configuration == last.configuration { configuration = new.saved }
        // The new disk is ready, and the launcher has chosen it.
        if let coming = old.comingDisk, new.comingDisk == nil, new.saved.instance == coming.name {
            configuration.instance = coming.name
        }
        // The chosen disk was deleted.
        if new.disk(configuration.instance) == nil { configuration.instance = new.saved.instance }
        takeSavedCapacity()
        if !keepsCapacity { capacityText = savedCapacityText }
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

    private static func number(_ text: String) -> Int? { Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) }

    private var capacity: Int? { Self.number(capacityText) }

    /// The disk, if its capacity can be changed.
    var resizableDisk: SettingsSnapshot.GuestDisk? {
        guard let disk = snapshot.disk(configuration.instance), disk.sizeGiB > 0,
              disk.maximumCapacityGiB > SettingsSnapshot.GuestDisk.minimumCapacityGiB else { return nil }
        return disk
    }

    // The capacity in the form is the new disk's while the user names it or it is being created, and the
    // chosen disk's otherwise.

    var shownDisk: SettingsSnapshot.GuestDisk? { newDisk == nil && comingDisk == nil ? resizableDisk : snapshot.newDisk }

    var shownCapacityText: String {
        get { newDisk?.capacityText ?? comingDisk.map { String($0.capacityGiB) } ?? capacityText }
        set { if comingDisk != nil { return } else if newDisk == nil { capacityText = newValue } else { newDisk?.capacityText = newValue } }
    }

    var shownCapacityCorrection: String? {
        get { newDisk == nil ? capacityCorrection : newDisk?.capacityCorrection }
        set { if newDisk == nil { capacityCorrection = newValue } else { newDisk?.capacityCorrection = newValue } }
    }

    private var shownFitting: (capacity: Int, warning: String?)? {
        guard comingDisk == nil, newDisk != nil || capacityEdited, let shown = Self.number(shownCapacityText) else { return nil }
        return shownDisk?.fitting(shown)
    }

    /// What is wrong with the capacity while it is being chosen.
    var capacityWarning: String? { shownFitting?.warning }

    /// Replaces a capacity that is not possible with the closest one that is. Returns whether it did.
    @discardableResult
    func correctCapacity() -> Bool {
        guard let (possible, warning) = shownFitting, let warning else { return false }
        shownCapacityText = String(possible)
        shownCapacityCorrection = warning
        newDisk?.corrected = .now
        return true
    }

    func nameNewDisk() {
        newDisk = .init(capacityText: String(snapshot.newDisk.recommendedCapacityGiB))
    }

    /// What is wrong with the new disk's name.
    var newDiskNameWarning: String? {
        guard let name = newDisk?.name, !name.isEmpty else { return nil }
        if !SettingsSnapshot.GuestDisk.isValidName(name) { return "Only a–z, 0–9 and “-”" }
        return snapshot.disk(name) == nil ? nil : "This name is taken"
    }

    var canCreateDisk: Bool {
        guard let newDisk, !newDisk.name.isEmpty, !applying else { return false }
        return newDiskNameWarning == nil && Self.number(newDisk.capacityText) != nil && capacityWarning == nil
    }

    /// The form shows the disks again once the launcher has started to create this one.
    func createDisk() async {
        guard canCreateDisk, let newDisk, let capacity = Self.number(newDisk.capacityText) else { return }
        // The click on Create also ended the typing of another capacity. The user has not seen this one yet.
        if let corrected = newDisk.corrected, corrected.duration(to: .now) < .milliseconds(500) { return }
        applying = true
        defer { applying = false }
        let message = await actions.addGuestDisk(.init(name: newDisk.name, capacityGiB: capacity))
        if message == nil { self.newDisk = nil }
        error = message
    }

    /// There is nothing to ask about a disk that is still being created.
    func deleteDisk(_ name: String) async {
        if name == snapshot.comingDisk?.name {
            await actions.cancelGuestDisk()
        } else {
            error = await actions.deleteGuestDisk(name)
        }
    }

    func canDelete(_ name: String) -> Bool { name == snapshot.comingDisk?.name || snapshot.canDelete(name) }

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
        if capacityEdited { capacityText = String(checked.diskCapacityGiB) }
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
        takeSavedCapacity()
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

// MARK: - Rows shared by the window and the sidebar

/// Which disk to use and its capacity. For a new disk, the same rows ask for its name and capacity.
struct GuestDiskRows: View {
    @ObservedObject var draft: SettingsDraft
    var showsChoice = true
    @Environment(\.usesGlassControls) private var usesGlassControls
    @Environment(\.capacityControl) private var capacityControl
    @FocusState private var isNaming: Bool
    /// The water of the new disk's name is still.
    @State private var isStill = false

    private var isAddingDisk: Bool { draft.snapshot.comingDisk != nil }

    private var disks: [ChoicePicker.Choice] {
        let disks: [ChoicePicker.Choice] = draft.snapshot.disks.map { disk in
            .init(id: disk.name, name: disk.name, detail: disk.capacityGiB > 0 ? "\(disk.capacityGiB) GiB" : nil,
                  isRemovable: draft.canDelete(disk.name))
        }
        // The installer may have put it in its place a moment before the launcher knows.
        guard let coming = draft.snapshot.comingDisk else { return disks }
        return disks.filter { $0.id != coming.name }
            + [.init(id: coming.name, name: coming.name, detail: "\(coming.capacityGiB) GiB", isRemovable: true, isComing: true)]
    }

    private var chosenDiskHelp: String {
        guard let coming = draft.comingDisk, case .running(let step) = coming.state else {
            return "A folder in ~/Library/Application Support/VRChat for Mac/Instances with system.img and its SSH key."
        }
        return "Creating “\(coming.name)”. \(step)…"
    }

    private func delete(_ name: String) { Task { await draft.deleteDisk(name) } }

    private func nameNewDisk() {
        withAnimation(usesGlassControls ? .smooth(duration: 0.25) : nil) { draft.nameNewDisk() }
    }

    private var capacityHelp: String {
        let limits = draft.shownDisk.map { " It can be from \($0.neededCapacityGiB) GiB to what fits on this Mac, now \($0.availableCapacityGiB) GiB." } ?? ""
        return "How much the files on this disk can take. Each disk has its own capacity. They use space on this Mac only as they are written.\(limits)"
    }

    private var chosenDisk: some View {
        HStack {
            ChoicePicker(title: "Disk to use", choices: disks,
                         symbol: "internaldrive",
                         add: isAddingDisk ? nil : .init(name: "New Disk…", changesField: true, perform: nameNewDisk),
                         remove: delete,
                         selection: $draft.chosenDisk)
            if !usesGlassControls, draft.comingDisk != nil {
                Spinner().foregroundStyle(.secondary).help(chosenDiskHelp)
            }
        }
    }

    private var choice: some View {
        // One row, so that it stays in its place while it changes.
        LabeledContent {
            ZStack(alignment: .trailing) {
                if draft.newDisk == nil {
                    chosenDisk.changesInWater(usesGlassControls)
                } else {
                    if usesGlassControls {
                        NameFieldPicture(draft: draft, isFocused: isNaming, showsText: !isStill).changesInWater(true)
                    }
                    NewDiskNameField(draft: draft, isFocused: $isNaming)
                        .opacity(usesGlassControls && !isStill ? 0 : 1)
                        .transition(.identity)
                        .task {
                            guard (try? await Task.sleep(for: .seconds(WaterTransition.duration))) != nil else { return }
                            isStill = true
                        }
                        .onDisappear { isStill = false }
                }
            }
        } label: {
            ZStack(alignment: .leading) {
                if draft.newDisk == nil {
                    Text("Disk to use")
                        .help(chosenDiskHelp)
                        .changesInWater(usesGlassControls)
                } else {
                    ZStack(alignment: .leading) {
                        if let warning = draft.newDiskNameWarning {
                            WarningLabel(warning).transition(.blurReplace)
                        } else {
                            Text("Disk name").transition(.blurReplace)
                        }
                    }
                    .animation(usesGlassControls ? .smooth(duration: 0.25) : nil, value: draft.newDiskNameWarning)
                    .changesInWater(usesGlassControls)
                }
            }
        }
    }

    var body: some View {
        if showsChoice { choice }
        if let capacityControl {
            capacityControl(draft).help(capacityHelp)
        } else {
            LabeledContent {
                HStack {
                    TextField("Maximum data capacity in GiB", text: $draft.shownCapacityText)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                        .disabled(draft.comingDisk != nil)
                    Text("GiB")
                }
            } label: {
                if draft.newDisk != nil, let warning = draft.capacityWarning {
                    WarningLabel(warning)
                } else {
                    Text("Maximum data capacity").help(capacityHelp)
                }
            }
        }
        if draft.newDisk == nil {
            if draft.snapshot.diskExpansionFailed {
                Text("Linux could not apply the maximum data capacity. VRChat will retry at the next launch.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let addition = draft.snapshot.diskAddition, case .failed(let reason) = addition.state {
                FailedDiskRow(draft: draft, name: addition.name, reason: reason)
            }
        }
    }
}

/// In the place of the disk to use. Return or its button creates the disk, and Escape goes back.
private struct NewDiskNameField: View {
    static let example = "second-account"
    private static let help = "Create an empty disk with its own Steam sign-in and VRChat installation. This downloads about 260 MB, and VRChat can keep running."

    @ObservedObject var draft: SettingsDraft
    @FocusState.Binding var isFocused: Bool
    @Environment(\.usesGlassControls) private var usesGlassControls

    /// SwiftUI also sets the text while it takes the field away.
    private var name: Binding<String> {
        Binding { draft.newDisk?.name ?? "" } set: { draft.newDisk?.name = $0 }
    }

    /// Folder names have no capital letters, spaces or underscores.
    private func folderName(_ typed: String) -> String {
        String(typed.lowercased().map { $0 == " " || $0 == "_" ? "-" : $0 }.prefix(SettingsDraft.NewDisk.maximumNameLength))
    }

    var body: some View {
        field
            .focused($isFocused)
            .onAppear { isFocused = true }
            // Not in the binding: the field would go on showing what was typed.
            .onChange(of: name.wrappedValue) { _, typed in
                if draft.newDisk != nil, folderName(typed) != typed { draft.newDisk?.name = folderName(typed) }
            }
    }

    private func create() { Task { await draft.createDisk() } }

    @ViewBuilder
    private var field: some View {
        let field = TextField("Disk name", text: name, prompt: Text(Self.example))
            .labelsHidden()
            .onExitCommand { withAnimation(usesGlassControls ? .smooth(duration: 0.25) : nil) { draft.newDisk = nil } }
        if usesGlassControls {
            field
                .textFieldStyle(.plain)
                .modifier(NameFieldLayout())
                .onSubmit(create)
                .overlay(alignment: .trailing) {
                    // The picture of the field shows its symbol.
                    Button(action: create) { Color.clear.frame(width: 30, height: 28).contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .disabled(!draft.canCreateDisk)
                        .help(Self.help)
                        .accessibilityLabel("Create disk")
                }
        } else {
            HStack {
                field.multilineTextAlignment(.trailing).frame(width: 220)
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canCreateDisk)
                    .help(Self.help)
            }
        }
    }
}

private struct NameFieldLayout: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.leading, 11)
            .padding(.trailing, 30)
            .frame(width: 160, height: 28, alignment: .leading)
    }
}

/// The sidebar's name field, without AppKit's text field, which a shader cannot draw. The water moves
/// this, and the text field shows its text here once the water is still.
private struct NameFieldPicture: View {
    @ObservedObject var draft: SettingsDraft
    let isFocused: Bool
    let showsText: Bool
    /// Also while the field goes.
    @State private var name = ""

    var body: some View {
        Text(name.isEmpty ? NewDiskNameField.example : name)
            .foregroundStyle(name.isEmpty ? Color(nsColor: .placeholderTextColor) : .white)
            .opacity(showsText || draft.newDisk == nil ? 1 : 0)
            .modifier(NameFieldLayout())
            .background(.white.opacity(0.2), in: Capsule())
            .overlay(alignment: .trailing) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(draft.canCreateDisk ? 1 : 0.3))
                    .padding(.trailing, 7)
            }
            .overlay {
                Capsule().strokeBorder(Color(nsColor: .controlAccentColor), lineWidth: 1.5).opacity(isFocused ? 1 : 0)
            }
            .onChange(of: draft.newDisk?.name, initial: true) { _, new in if let new { name = new } }
            .accessibilityHidden(true)
    }
}

/// What is wrong with a row's value, in the place of its title.
struct WarningLabel: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).accessibilityHidden(true)
            Text(text)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityAddTraits(.updatesFrequently)
    }
}

struct VirtualMachineRows: View {
    @ObservedObject var draft: SettingsDraft
    var showsQoS = true

    private var host: HostResources { draft.snapshot.host }

    @Environment(\.memoryControl) private var memoryControl
    @Environment(\.countControl) private var countControl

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
        if countControl != nil {
            LabeledContent {
                CountStepper(title: "CPU cores", value: $draft.configuration.cpus, range: host.cpuRange)
            } label: {
                Text("CPU cores: \(draft.configuration.cpus) of \(host.logicalCores)")
                    .modifier(RollingNumber(value: draft.configuration.cpus))
                    .help(cpuHelp)
            }
        } else {
            // A short list, so there is no value that has to be shown beside a stepper (ADR-0058).
            LabeledContent {
                Picker("CPU cores", selection: $draft.configuration.cpus) {
                    ForEach(Array(host.cpuRange), id: \.self) { Text(name(ofCPUs: $0)).tag($0) }
                }
                .labelsHidden()
            } label: {
                Text("CPU cores").help(cpuHelp)
            }
        }
        if showsQoS {
            SwitchRow(title: "vCPU QoS", help: "Prefer performance cores for the virtual machine’s CPU threads.",
                      isOn: $draft.configuration.vcpuQoSEnabled)
        }
        if let memoryControl {
            memoryControl(draft).help(memoryHelp)
        } else {
            LabeledContent {
                MemoryField(memoryGiB: $draft.configuration.memoryGiB)
            } label: {
                Text("Guest memory").help(memoryHelp)
            }
        }
    }
}

/// The guest's memory in the window, to type like the disk's capacity. The launcher checks it.
private struct MemoryField: View {
    /// 0 while the field has no number.
    @Binding var memoryGiB: Int
    @State private var text = ""

    private var typed: Int { Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0 }

    var body: some View {
        HStack {
            TextField("Guest memory in GB", text: $text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
            Text("GB")
        }
        .onChange(of: text) { memoryGiB = typed }
        .onChange(of: memoryGiB, initial: true) { if typed != memoryGiB { text = String(memoryGiB) } }
    }
}

/// Why there is no new disk.
private struct FailedDiskRow: View {
    @ObservedObject var draft: SettingsDraft
    let name: String
    let reason: String
    @Environment(\.usesGlassControls) private var usesGlassControls

    var body: some View {
        LabeledContent {
            Button("Show Log", action: draft.showGuestDiskLog)
        } label: {
            Text("Could not create “\(name)”")
            Text(reason)
        }
        // The sidebar's rows have no space around text of more than two lines.
        .padding(.vertical, usesGlassControls ? 6 : 0)
    }
}

/// Like the system's small progress indicator, which is AppKit's, so a shader could not draw it.
struct Spinner: View {
    private static let spokes = 8

    var body: some View {
        TimelineView(.periodic(from: .distantPast, by: 0.1)) { context in
            let turn = Int((context.date.timeIntervalSinceReferenceDate * 10).rounded()) % Self.spokes
            ZStack {
                ForEach(0..<Self.spokes, id: \.self) { spoke in
                    let age = (turn - spoke + Self.spokes) % Self.spokes
                    Capsule()
                        .frame(width: 1.6, height: 4)
                        .offset(y: -5)
                        .rotationEffect(.degrees(Double(spoke) * 360 / Double(Self.spokes)))
                        .opacity(max(1 - Double(age) * 0.13, 0.2))
                }
            }
            .frame(width: 14, height: 14)
        }
        .accessibilityHidden(true)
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

/// The game window has this and the microphone's settings beside its sound button, not in the sidebar.
private struct SoundRows: View {
    @ObservedObject var draft: SettingsDraft

    var body: some View {
        LevelSlider(title: "Game volume",
                    help: "Makes the game louder or quieter on this Mac. The Mac’s output volume and other apps stay as they are.",
                    value: $draft.audio.volume)
    }
}

struct WebcamRows: View {
    static let qualities: [ChoicePicker.Choice] = [
        .init(id: "low", name: "Low", detail: "240 × 180, 10 fps"),
        .init(id: "balanced", name: "Balanced", detail: "320 × 240, 15 fps"),
        .init(id: "high", name: "High", detail: "400 × 300, 15 fps"),
    ]

    @ObservedObject var draft: SettingsDraft

    var body: some View {
        LabeledContent("Camera quality") {
            ChoicePicker(title: "Camera quality", choices: Self.qualities, selection: $draft.cameraQuality)
        }
    }
}

/// One of a few named choices. The Settings window has a menu for it, and the sidebar draws it.
struct ChoicePicker: View {
    struct Choice: Identifiable, Equatable {
        let id: String
        let name: String
        var detail: String?
        var isRemovable = false
        /// A spinner takes the place of its symbol.
        var isComing = false
    }

    struct Addition {
        let name: String
        /// Something else takes the place of the field, so the sidebar's list has to be gone first.
        var changesField = false
        let perform: () -> Void
    }

    let title: String
    let choices: [Choice]
    /// With a symbol, the sidebar shows only the current choice, which opens the list of them.
    var symbol: String?
    /// Below the choices in that list.
    var add: Addition?
    /// For the choices in that list that are removable.
    var remove: ((String) -> Void)?
    @Binding var selection: String
    @Environment(\.choiceControl) private var choiceControl

    var body: some View {
        if let choiceControl { choiceControl(self) } else { menu }
    }

    /// Below the choices, the menu has what else can be done with them, like the Mac's menus of printers and print
    /// presets (ADR-0058).
    var menu: some View {
        Picker(title, selection: menuItem) {
            ForEach(choices) { choice in
                Text(choice.detail.map { "\(choice.name) (\($0))" } ?? choice.name).tag(choice.id)
            }
            if add != nil || remove != nil { Divider() }
            if let add { Text(add.name).tag(Self.addItem) }
            if remove != nil {
                Text("Delete “\(selection)”…").tag(Self.removeItem)
                    .selectionDisabled(choices.first { $0.id == selection }?.isRemovable != true)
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
            case Self.removeItem: remove?(selection)
            default: selection = item
            }
        }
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

/// A row for a change of a sound's level in whole dB.
private struct LevelSlider: View {
    let title: LocalizedStringKey
    let help: LocalizedStringKey
    @Binding var value: Int

    var body: some View {
        let text = AudioSettings.text(value, isChange: true)
        LabeledContent(title) {
            HStack {
                // Rounded here: a step would draw a tick mark for each decibel.
                Slider(value: Binding { Double(value) } set: { value = Int($0.rounded()) },
                       in: Double(AudioSettings.gainRange.lowerBound)...Double(AudioSettings.gainRange.upperBound)) {
                    Text(title)
                }
                    .labelsHidden()
                    .accessibilityValue(text)
                Text(text)
                    .monospacedDigit()
                    .frame(width: 56, alignment: .trailing)
            }
            .frame(width: 280)
        }
        .help(help)
    }
}

/// A row of the sidebar changes as if something touched the water that it is on. Rings run over what was
/// there, which blurs while the new text and field come out of the blur. The place is never empty.
struct WaterTransition: Transition {
    static let duration = 0.35

    func body(content: Content, phase: TransitionPhase) -> some View {
        content.modifier(WaterTouch(phase: phase.value))
    }
}

private struct WaterTouch: ViewModifier, Animatable {
    /// Nil in a build without Metal's compiler: the text then only blurs.
    private static let function = Bundle.main.url(forResource: "GlassLens", withExtension: "metallib")
        .map { ShaderFunction(library: ShaderLibrary(url: $0), name: "water_touch") }

    /// -1 before the text comes, 0 while it is there and 1 when it is gone.
    var phase: Double
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }

    private static func step(_ low: Double, _ high: Double, _ value: Double) -> Double {
        let x = min(max((value - low) / (high - low), 0), 1)
        return x * x * (3 - 2 * x)
    }

    func body(content: Content) -> some View {
        let distance = abs(phase)
        // Both texts are in the same water.
        let time = phase < 0 ? 1 + phase : phase
        let moves = !reducesMotion && distance > 0
        // The phase moves these already. The transition's animation would make them lag behind it.
        content.animation(nil) { content in
            rings(content, time: time, isOn: moves)
                // The old text blurs at once, before the rings are high.
                .blur(radius: moves ? 3 * (phase > 0 ? Self.step(0, 0.35, distance) : Self.step(0.06, 0.6, distance)) : 0)
                // The old text only goes while the new one is there already.
                .opacity(1 - Self.step(0.35, 0.8, distance))
        }
    }

    @ViewBuilder
    private func rings(_ content: some View, time: Double, isOn: Bool) -> some View {
        if let function = Self.function {
            content.layerEffect(Shader(function: function, arguments: [.boundingRect, .float(time)]),
                                maxSampleOffset: CGSize(width: 8, height: 8), isEnabled: isOn)
        } else {
            content
        }
    }
}

extension View {
    /// Only the sidebar has water. A shader draws the view meanwhile, so nothing in it can be AppKit's.
    func changesInWater(_ isWater: Bool) -> some View {
        transition(isWater ? AnyTransition(WaterTransition()
            .animation(.linear(duration: WaterTransition.duration))) : .identity)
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
    /// Before the game starts, only the essential settings are here. The others can wait for the game (ADR-0058).
    let scope: SettingsDraft.Scope
    let close: () -> Void
    /// Set only before the first launch.
    let launch: Launch?
    @StateObject private var draft: SettingsDraft

    init(snapshot: SettingsSnapshot, scope: SettingsDraft.Scope, actions: any SettingsActions,
         close: @escaping () -> Void, launch: Launch?) {
        self.snapshot = snapshot
        self.scope = scope
        self.close = close
        self.launch = launch
        _draft = StateObject(wrappedValue: SettingsDraft(snapshot: snapshot, actions: actions))
    }

    var body: some View {
        content.onChange(of: snapshot) { _, new in draft.follow(new) }
    }

    /// From macOS 26, the form scrolls under the header and the Liquid Glass buttons, and is blurred there (ADR-0057).
    @ViewBuilder
    private var content: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            form
                .safeAreaBar(edge: .top) { header.padding(.top, 4).padding(.bottom, 18) }
                .safeAreaBar(edge: .bottom) { footer }
                // The header is beside the window's buttons.
                .ignoresSafeArea(.container, edges: .top)
        } else {
            stack
        }
        #else
        stack
        #endif
    }

    private var stack: some View {
        VStack(spacing: 0) {
            header
            form
            Divider()
            footer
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
                Text("You can change these settings later in the game window.")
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
            Section {
                // The first launch uses the default disk.
                GuestDiskRows(draft: draft, showsChoice: launch == nil)
            } header: {
                Text("Guest disk")
            } footer: {
                nextLaunchNote(visible: draft.guestDiskChangePending)
            }
            Section {
                VirtualMachineRows(draft: draft, showsQoS: scope != .essential)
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
            if scope != .essential {
                Section("Sound") {
                    SoundRows(draft: draft)
                }
                Section("Microphone") {
                    MicrophoneRow(draft: draft)
                }
                Section("Webcam") {
                    WebcamRows(draft: draft)
                }
            }
        }
        .formStyle(.grouped)
        // The window of the first launch has the size of its settings.
        .scrollDisabled(launch != nil)
    }

    @ViewBuilder
    private var footer: some View {
        if let launch {
            launchFooter(launch)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                errorText
                HStack {
                    Button("Reset") { draft.restoreDefaults(scope) }
                        .modifier(GlassButton())
                        .disabled(draft.showsDefaults(scope))
                        .help("Use this Mac’s recommended settings. Apply saves them.")
                    Spacer()
                    Button("Cancel", action: close).modifier(GlassButton())
                    Button { Task { _ = await draft.apply() } } label: { DefaultLabel("Apply") }
                        .modifier(GlassButton(isDefault: true))
                        .disabled(!draft.hasChanges || draft.applying || draft.newDisk != nil)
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

/// A button of the launcher's windows: Liquid Glass where the Mac has it, in the accent color for the default one.
struct GlassButton: ViewModifier {
    var isDefault = false
    /// Before macOS 26, a default button has the accent color too, and not only with the Return key.
    var fallsBackToProminent = false

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            Group {
                if isDefault { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        if fallsBackToProminent { content.buttonStyle(.borderedProminent) } else { content }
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
        if #available(macOS 26.0, *), isEnabled, appearsActive {
            Text(title).foregroundStyle(.white)
        } else {
            Text(title)
        }
    }
}
