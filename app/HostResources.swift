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

    /// With 4 GiB, Linux ran out of memory and ended VRChat before it reached a world
    /// (docs/measurements/2026-12-24-guest-memory.md). A Mac with 8 GB also gets this much, and pages.
    static let minimumMemoryGiB = 8
    /// With 4 vCPUs VRChat never reached a world (0 of 3 runs); 6 and more always did
    /// (docs/measurements/2026-12-19-vm-resources.md). Every Apple silicon Mac has at least 8 cores.
    static let minimumCPUs = 6

    var cpuRange: ClosedRange<Int> { min(Self.minimumCPUs, logicalCores)...logicalCores }

    /// Sizes that memory usually comes in.
    private static let memoryMilestonesGiB = [12, 16, 24, 32, 48, 64, 96, 128, 256, 512, 1024]

    /// Settings offers the milestones that are multiples of this: fewer small ones on a larger Mac.
    private var memoryStepGiB: Int {
        switch memoryGiB {
        case ...24: 4
        case ...64: 8
        case ...128: 16
        default: 32
        }
    }

    /// Up to all of the Mac's memory. It is a limit: macOS keeps what the guest does not use, and gets back
    /// what it frees (docs/measurements/2026-12-25-guest-memory-limit.md).
    var memoryRange: ClosedRange<Int> { Self.minimumMemoryGiB...max(Self.minimumMemoryGiB, memoryGiB) }

    /// The guest memory that Settings marks, ascending: the minimum, this Mac's milestones and the maximum.
    var memoryMarks: [Int] {
        let milestones = Self.memoryMilestonesGiB.filter { $0 % memoryStepGiB == 0 && $0 < memoryRange.upperBound }
        return [memoryRange.lowerBound] + milestones + (memoryRange.count > 1 ? [memoryRange.upperBound] : [])
    }

    /// Two performance cores left to macOS and the GPU executor, between 6 and 8 vCPUs. VRChat is
    /// limited by its main thread: beyond 6 vCPUs the frame rate did not rise, but the VMM used more CPU.
    var defaultCPUs: Int {
        cpuRange.clamp(min(8, max(Self.minimumCPUs, performanceCores - 2)))
    }

    /// 24 GiB, or the mark after it, if that leaves 8 GiB for macOS and Metal. Otherwise the largest mark
    /// that does. The home world fits in 8 GiB with compressed swap; busy instances have needed more than
    /// 12 GiB. Unused guest memory returns to macOS.
    var defaultMemoryGiB: Int {
        let marks = memoryMarks.filter { $0 <= memoryGiB - 8 }
        return marks.first { $0 >= 24 } ?? marks.last ?? Self.minimumMemoryGiB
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
