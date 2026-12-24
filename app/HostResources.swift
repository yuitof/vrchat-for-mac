// SPDX-License-Identifier: MIT
import Darwin
import Foundation

/// This Mac's processors and memory, and the VM settings they allow.
/// The VMM applies the same rules when it is started without settings (vmm/src/main.rs).
struct HostResources: Codable, Equatable {
    /// All processors macOS schedules on, performance and efficiency.
    let logicalCores: Int
    /// Performance cores, or all processors on a Mac that reports no performance levels.
    let performanceCores: Int
    /// Physical memory in GiB.
    let memoryGiB: Int

    static let current = HostResources(
        logicalCores: ProcessInfo.processInfo.activeProcessorCount,
        performanceCores: sysctl("hw.perflevel0.physicalcpu"),
        memoryGiB: Int(ProcessInfo.processInfo.physicalMemory >> 30)
    )

    init(logicalCores: Int, performanceCores: Int?, memoryGiB: Int) {
        self.logicalCores = max(1, logicalCores)
        self.performanceCores = min(self.logicalCores, max(1, performanceCores ?? self.logicalCores))
        self.memoryGiB = max(1, memoryGiB)
    }

    /// Memory kept for macOS, the GPU executor and Metal resources, which live outside the guest.
    static let hostReserveGiB = 4
    /// With 4 GiB, Linux ran out of memory and ended VRChat before it reached a world
    /// (docs/measurements/2026-12-24-guest-memory.md). A Mac with 8 GB also gets this much, and pages.
    static let minimumMemoryGiB = 8
    /// With 4 vCPUs VRChat never reached a world (0 of 3 runs); 6 and more always did
    /// (docs/measurements/2026-12-19-vm-resources.md). Every Apple silicon Mac has at least 8 cores.
    static let minimumCPUs = 6

    var cpuRange: ClosedRange<Int> { min(Self.minimumCPUs, logicalCores)...logicalCores }

    /// Guest memory is a multiple of this, so that the choices are sizes memory comes in.
    static let memoryStepGiB = 4

    private static func wholeSteps(_ gib: Int) -> Int { gib / memoryStepGiB * memoryStepGiB }

    var memoryRange: ClosedRange<Int> {
        Self.minimumMemoryGiB...max(Self.minimumMemoryGiB, Self.wholeSteps(memoryGiB - Self.hostReserveGiB))
    }

    /// The marks of the memory slider: at most nine steps of 4, 8, 16… GiB up to the Mac's memory.
    var memoryMarks: [Int] {
        var step = Self.memoryStepGiB
        while memoryGiB / step > 9 { step *= 2 }
        return [Self.minimumMemoryGiB] + stride(from: step, through: max(memoryGiB, step), by: step)
            .filter { $0 > Self.minimumMemoryGiB }
    }

    /// The nearest guest memory that this Mac allows.
    func allowedMemory(_ gib: Int) -> Int {
        memoryRange.clamp(Self.wholeSteps(gib + Self.memoryStepGiB / 2))
    }

    /// Two performance cores left to macOS and the GPU executor, between 6 and 8 vCPUs. VRChat is
    /// limited by its main thread: beyond 6 vCPUs the frame rate did not rise, but the VMM used more CPU.
    var defaultCPUs: Int {
        cpuRange.clamp(min(8, max(Self.minimumCPUs, performanceCores - 2)))
    }

    /// Everything but 8 GiB for macOS and Metal, between 8 and 24 GiB. The home world fits in 8 GiB with
    /// compressed swap; busy instances have needed more than 12 GiB. Unused guest memory returns to macOS.
    var defaultMemoryGiB: Int {
        memoryRange.clamp(Self.wholeSteps(min(24, max(8, memoryGiB - 8))))
    }

    private static func sysctl(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}

extension ClosedRange where Bound == Int {
    func clamp(_ value: Int) -> Int { Swift.min(upperBound, Swift.max(lowerBound, value)) }
}
