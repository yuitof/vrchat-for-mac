// hwprobe: report the host capabilities that VRChat for Mac adapts to.
//
// Prints one JSON object describing the CPU, memory, virtualization support,
// storage, Metal GPU features and displays of the running Mac. It only reads
// system information; it changes nothing.
//
//   swift tools/hwprobe/hwprobe.swift            # run as a script
//   swiftc -O -o build/hwprobe tools/hwprobe/hwprobe.swift
//
// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import Metal

func sysctlInt(_ name: String) -> Int64? {
    var value: Int64 = 0
    var size = MemoryLayout<Int64>.size
    guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
    // Some sysctls are 32-bit; sysctlbyname then fills only 4 bytes.
    if size == MemoryLayout<Int32>.size {
        return Int64(Int32(truncatingIfNeeded: value))
    }
    return value
}

func sysctlString(_ name: String) -> String? {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
    return String(cString: buf)
}

/// JSON value for an optional: the value, or null.
func orNull(_ value: Any?) -> Any { value ?? NSNull() }

var report: [String: Any] = [:]

let osv = ProcessInfo.processInfo.operatingSystemVersion
var macos: [String: Any] = [:]
macos["version"] = "\(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion)"
macos["build"] = orNull(sysctlString("kern.osversion"))
report["macos"] = macos

var cpu: [String: Any] = [:]
cpu["brand"] = orNull(sysctlString("machdep.cpu.brand_string"))
cpu["logical"] = orNull(sysctlInt("hw.logicalcpu"))
cpu["performance_cores"] = orNull(sysctlInt("hw.perflevel0.physicalcpu"))
cpu["efficiency_cores"] = orNull(sysctlInt("hw.perflevel1.physicalcpu"))
cpu["page_size"] = orNull(sysctlInt("hw.pagesize"))
for feature in ["FEAT_SME", "FEAT_LSE2", "FEAT_AFP", "FEAT_BF16"] {
    cpu[feature.lowercased()] = orNull(sysctlInt("hw.optional.arm.\(feature)"))
}
report["cpu"] = cpu

report["memory"] = ["physical_bytes": orNull(sysctlInt("hw.memsize"))]

var hv: [String: Any] = [:]
hv["supported"] = (sysctlInt("kern.hv_support") ?? 0) == 1
hv["running_inside_vm"] = (sysctlInt("kern.hv_vmm_present") ?? 0) == 1
hv["max_address_spaces"] = orNull(sysctlInt("kern.hv.max_address_spaces"))
hv["ipa_size_4k_bytes"] = orNull(sysctlInt("kern.hv.ipa_size_4k"))
hv["ipa_size_16k_bytes"] = orNull(sysctlInt("kern.hv.ipa_size_16k"))
report["hypervisor"] = hv

if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
    let keys: Set<URLResourceKey> = [
        .volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey,
        .volumeSupportsSparseFilesKey, .volumeSupportsCaseSensitiveNamesKey,
    ]
    if let values = try? appSupport.resourceValues(forKeys: keys) {
        var storage: [String: Any] = [:]
        storage["volume_total_bytes"] = orNull(values.volumeTotalCapacity)
        storage["available_important_bytes"] = orNull(values.volumeAvailableCapacityForImportantUsage)
        storage["supports_sparse_files"] = orNull(values.volumeSupportsSparseFiles)
        storage["case_sensitive"] = orNull(values.volumeSupportsCaseSensitiveNames)
        report["storage"] = storage
    }
}

if let device = MTLCreateSystemDefaultDevice() {
    let known: [(String, MTLGPUFamily)] = [
        ("apple7", .apple7), ("apple8", .apple8), ("apple9", .apple9),
        ("mac2", .mac2), ("metal3", .metal3),
    ]
    var families = known.filter { device.supportsFamily($0.1) }.map { $0.0 }
    // Families that may be newer than the SDK are probed by raw value, so the
    // probe still builds with older toolchains.
    for (name, raw) in [("apple10", 1010), ("metal4", 5002)] {
        if let family = MTLGPUFamily(rawValue: raw), device.supportsFamily(family) {
            families.append(name)
        }
    }
    var metal: [String: Any] = [:]
    metal["name"] = device.name
    metal["registry_id"] = device.registryID
    metal["families"] = families
    metal["unified_memory"] = device.hasUnifiedMemory
    metal["recommended_max_working_set_bytes"] = device.recommendedMaxWorkingSetSize
    metal["max_buffer_length"] = device.maxBufferLength
    metal["max_threadgroup_memory"] = device.maxThreadgroupMemoryLength
    metal["argument_buffers_tier"] = device.argumentBuffersSupport == .tier2 ? 2 : 1
    metal["supports_bc_textures"] = device.supportsBCTextureCompression
    metal["supports_raytracing"] = device.supportsRaytracing
    metal["supports_32bit_float_filtering"] = device.supports32BitFloatFiltering
    metal["supports_shader_barycentric"] = device.supportsShaderBarycentricCoordinates
    metal["supports_msaa_8x"] = device.supportsTextureSampleCount(8)
    report["metal"] = metal
} else {
    report["metal"] = NSNull()
}

report["displays"] = NSScreen.screens.map { screen -> [String: Any] in
    var display: [String: Any] = [:]
    display["name"] = screen.localizedName
    display["points"] = [Int(screen.frame.width), Int(screen.frame.height)]
    display["backing_scale"] = screen.backingScaleFactor
    display["max_fps"] = screen.maximumFramesPerSecond
    display["max_edr"] = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
    return display
}

let json = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: json, as: UTF8.self))
