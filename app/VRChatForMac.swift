// SPDX-License-Identifier: MIT
import AppKit
import Darwin
import Metal
import SwiftUI

@MainActor
final class Runtime: ObservableObject {
    static let shared = Runtime()

    @AppStorage("workspace") private var savedWorkspace = ""
    @Published private(set) var workspace: URL
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published private(set) var status = "VM stopped"
    @Published private(set) var password: String?

    private var vm: Process?
    private var readiness: Task<Void, Never>?
    private var launcher: Process?
    private var stopping = false
    private var quitPending = false

    let hardware = MTLCreateSystemDefaultDevice()?.name ?? "Metal unavailable"
    let memoryGiB = ProcessInfo.processInfo.physicalMemory / (1 << 30)
    let logicalCores = ProcessInfo.processInfo.activeProcessorCount

    var log: URL { workspace.appending(path: "build/logs/app-vm.log") }
    private var launcherLog: URL { workspace.appending(path: "build/logs/app-launch.log") }
    private var disk: URL { workspace.appending(path: "build/guest/system.img") }

    private init() {
        let inferred = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
        let saved = UserDefaults.standard.string(forKey: "workspace")
        workspace = saved.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? inferred
    }

    func pickWorkspace() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.directoryURL = workspace
        if panel.runModal() == .OK, let url = panel.url {
            workspace = url
            savedWorkspace = url.path
        }
    }

    func start(cpus: Int, memoryMiB: Int, share: String) {
        guard vm == nil, !busy else { return }
        let files = FileManager.default
        let required = ["build/bin/vfm-vmm", "build/guest/Image", "build/guest/system.img",
                        "build/guest/dev_ssh_key", "scripts/guest-ssh.sh", "scripts/guest-poweroff.sh"]
        if let missing = required.first(where: { !files.fileExists(atPath: workspace.appending(path: $0).path) }) {
            status = "Build artifact missing: \(missing)"
            return
        }
        guard (1...logicalCores).contains(cpus), memoryMiB >= 2048,
              memoryMiB <= (Int(memoryGiB) - 2) * 1024 else {
            status = "Choose a CPU count and memory size supported by this Mac."
            return
        }
        if !share.isEmpty {
            var directory: ObjCBool = false
            guard files.fileExists(atPath: share, isDirectory: &directory), directory.boolValue else {
                status = "Choose an existing folder to share with the guest."
                return
            }
        }
        busy = true
        status = "Checking the guest image…"
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        check.arguments = ["-t", "--", disk.path]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        check.terminationHandler = { [weak self] command in
            let inUse = command.terminationStatus == 0
            Task { @MainActor in
                guard let self else { return }
                if inUse {
                    self.busy = false
                    self.status = "The guest disk is already open. Stop the other VM first."
                    return
                }
                self.boot(cpus: cpus, memoryMiB: memoryMiB, share: share)
            }
        }
        do { try check.run() } catch { busy = false; status = "Could not check the guest image." }
    }

    private func boot(cpus: Int, memoryMiB: Int, share: String) {
        var arguments = ["--kernel", workspace.appending(path: "build/guest/Image").path,
                         "--disk", disk.path, "--cpus", String(cpus), "--ram-mib", String(memoryMiB),
                         "--dev-ssh", "--vnc"]
        if !share.isEmpty { arguments += ["--share", share] }
        do {
            let process = try command("build/bin/vfm-vmm", arguments, log: log)
            process.terminationHandler = { [weak self] process in
                let result = process.terminationStatus
                Task { @MainActor in self?.didStop(result) }
            }
            try process.run()
            vm = process
            status = "Starting the VM…"
            readiness = Task { [weak self] in
                for _ in 0..<60 {
                    guard let self, !Task.isCancelled, self.vm != nil else { return }
                    if await self.guestCommand("scripts/guest-ssh.sh", ["true"]) == 0 {
                        guard !Task.isCancelled, self.vm != nil else { return }
                        let mounted = if share.isEmpty {
                            true
                        } else {
                            await self.guestCommand("scripts/guest-mount-share.sh", []) == 0
                        }
                        guard !Task.isCancelled, self.vm != nil else { return }
                        self.running = true
                        self.busy = false
                        self.status = mounted ? "VM ready" : "VM ready. The shared folder could not be mounted."
                        self.password = self.desktopPassword()
                        return
                    }
                    try? await Task.sleep(for: .seconds(1))
                }
                guard let self, !Task.isCancelled, self.vm != nil else { return }
                self.busy = false
                self.status = "The guest SSH forward did not become ready. See the VM log."
            }
        } catch {
            busy = false
            status = "Could not start the VM: \(error.localizedDescription)"
        }
    }

    func stop() {
        guard vm != nil, !stopping else { return }
        readiness?.cancel()
        if let launcher, launcher.isRunning { launcher.terminate() }
        stopping = true
        busy = true
        status = "Shutting down Steam and the VM…"
        Task { [weak self] in
            guard let self else { return }
            let result = await self.guestCommand("scripts/guest-poweroff.sh", [])
            for _ in 0..<30 {
                guard self.vm != nil else { return }
                try? await Task.sleep(for: .seconds(1))
            }
            self.status = result == 0 ? "Still waiting for the guest to power off." : "Guest shutdown failed. See the VM log."
            self.busy = false
            self.stopping = false
            if self.quitPending { NSApp.reply(toApplicationShouldTerminate: false); self.quitPending = false }
        }
    }

    private func didStop(_ result: Int32) {
        readiness?.cancel()
        vm = nil
        running = false
        busy = false
        stopping = false
        password = nil
        status = result == 0 ? "VM stopped" : "VM exited with status \(result). See the VM log."
        if quitPending {
            quitPending = false
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    func requestQuit() -> NSApplication.TerminateReply {
        if vm != nil {
            quitPending = true
            stop()
            return .terminateLater
        }
        return busy ? .terminateCancel : .terminateNow
    }

    func launchGame() {
        guard running, !busy, launcher == nil else { return }
        do {
            let process = try command("scripts/guest-launch-vrchat.sh", [], log: launcherLog)
            process.terminationHandler = { [weak self] process in
                let success = process.terminationStatus == 0
                Task { @MainActor in
                    guard let self else { return }
                    self.launcher = nil
                    if self.running && !self.busy {
                        self.status = success ? "VRChat is running" : "VRChat launch failed. Open Steam or the launch log."
                    }
                }
            }
            try process.run()
            launcher = process
            status = "Launching VRChat through Steam…"
        } catch { status = "Could not launch VRChat: \(error.localizedDescription)" }
    }

    func openDesktop() {
        if let url = URL(string: "vnc://127.0.0.1:5905") { NSWorkspace.shared.open(url) }
    }

    func openLog(launch: Bool) {
        NSWorkspace.shared.activateFileViewerSelecting([launch ? launcherLog : log])
    }

    var canStop: Bool { vm != nil && !busy }

    private func command(_ path: String, _ args: [String], log: URL? = nil) throws -> Process {
        let process = Process()
        process.executableURL = workspace.appending(path: path)
        process.currentDirectoryURL = workspace
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        if let log {
            try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            let descriptor = open(log.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXError(.EACCES) }
            let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            _ = fchmod(descriptor, 0o600)
            process.standardOutput = output
            process.standardError = output
        } else {
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        }
        return process
    }

    private func guestCommand(_ path: String, _ arguments: [String]) async -> Int32 {
        await withCheckedContinuation { continuation in
            do {
                let process = try command(path, arguments)
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                try process.run()
            } catch { continuation.resume(returning: -1) }
        }
    }

    private func desktopPassword() -> String? {
        guard let handle = try? FileHandle(forReadingFrom: log),
              let data = try? handle.read(upToCount: 32768),
              let line = String(decoding: data, as: UTF8.self).split(separator: "\n")
                .first(where: { $0.hasPrefix("vfm-vmm: desktop:") }),
              let marker = line.range(of: ", password ") else { return nil }
        return String(line[marker.upperBound...])
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Runtime.shared.requestQuit()
    }
}

struct ControlPanel: View {
    @ObservedObject var runtime: Runtime
    @AppStorage("cpus") private var cpus = min(6, ProcessInfo.processInfo.activeProcessorCount)
    @AppStorage("memoryGiB") private var memoryGiB = max(2, min(24, Int(ProcessInfo.processInfo.physicalMemory / (2 << 30))))
    @AppStorage("share") private var share = ""

    var body: some View {
        Form {
            Section("Virtual machine") {
                LabeledContent("Mac", value: "\(runtime.hardware) · \(runtime.memoryGiB) GB")
                LabeledContent("Project folder") {
                    Button(runtime.workspace.lastPathComponent, action: runtime.pickWorkspace)
                        .help(runtime.workspace.path)
                        .disabled(runtime.running || runtime.busy || runtime.canStop)
                }
                Stepper("CPU cores: \(cpus)", value: $cpus, in: 1...runtime.logicalCores)
                    .disabled(runtime.running || runtime.busy || runtime.canStop)
                Stepper("Guest memory: \(memoryGiB) GB", value: $memoryGiB, in: 2...max(2, Int(runtime.memoryGiB) - 2))
                    .disabled(runtime.running || runtime.busy || runtime.canStop)
                LabeledContent("Shared folder") {
                    HStack {
                        Text(share.isEmpty ? "None" : URL(fileURLWithPath: share).lastPathComponent)
                        Button("Choose…", action: chooseShare)
                        if !share.isEmpty { Button("Clear") { share = "" } }
                    }
                    .disabled(runtime.running || runtime.busy || runtime.canStop)
                }
                HStack {
                    Button("Start VM") { runtime.start(cpus: cpus, memoryMiB: memoryGiB * 1024, share: share) }
                        .disabled(runtime.running || runtime.busy || runtime.canStop)
                    Button("Stop VM", action: runtime.stop).disabled(!runtime.canStop)
                }
            }
            Section("Steam and VRChat") {
                HStack {
                    Button("Open Steam Desktop", action: runtime.openDesktop)
                    Button("Launch VRChat", action: runtime.launchGame)
                }
                .disabled(!runtime.running || runtime.busy)
                if let password = runtime.password {
                    Button("Copy Desktop Password") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(password, forType: .string)
                    }
                }
            }
            Section {
                Text(runtime.status)
                HStack {
                    Button("VM Log") { runtime.openLog(launch: false) }
                    Button("Launch Log") { runtime.openLog(launch: true) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 480, minHeight: 400)
    }

    private func chooseShare() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.message = "Choose a folder the Linux guest can read and write."
        if panel.runModal() == .OK, let url = panel.url { share = url.path }
    }
}

@main
struct VRChatForMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("VRChat for Mac", id: "main") {
            ControlPanel(runtime: .shared)
        }
        .defaultSize(width: 510, height: 430)
    }
}
