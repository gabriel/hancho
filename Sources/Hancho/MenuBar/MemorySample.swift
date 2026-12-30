import Darwin
import Foundation
import FritzChatCore
import FritzChatUI
import Metal

/// The same free-and-cached and pressure readings used by Hancho's load
/// policy. The supplemental VM counters explain them, never enlarge them.
struct SystemMemorySample {
    var total: UInt64
    var freeAndCached: UInt64?
    var pressure: DispatchSource.MemoryPressureEvent?
    var pageable: UInt64?
    var unused: UInt64?
    var wired: UInt64?
    var compressed: UInt64?
    var hostEstimate: UInt64?
    var metal: UInt64?
    var recommended: UInt64?
    var swap: UInt64?
    var swapIn: UInt64?
    var swapOut: UInt64?

    static func readVM() -> (vm_statistics64, UInt64)? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var vm = vm_statistics64()
        let capacity = MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        var sizeOfPage: vm_size_t = 0
        guard status == KERN_SUCCESS, host_page_size(host, &sizeOfPage) == KERN_SUCCESS, sizeOfPage > 0 else {
            return nil
        }
        return (vm, UInt64(sizeOfPage))
    }

    static func read() -> Self {
        let total = ProcessInfo.processInfo.physicalMemory
        var result = Self(total: total, freeAndCached: LocalModelHardware.freeAndCachedBytes,
                          pressure: LocalModelHardware.memoryPressure)
        if let occupied = LocalModelStatus.usedMemoryBytes {
            result.hostEstimate = total - min(occupied, total)
        }
        if let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory {
            result.metal = UInt64(device.currentAllocatedSize)
            result.recommended = device.recommendedMaxWorkingSetSize
        }

        var swap = xsw_usage()
        var size = MemoryLayout.size(ofValue: swap)
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0, size == MemoryLayout.size(ofValue: swap) {
            result.swap = swap.xsu_used
        }

        guard let (vm, page) = readVM() else { return result }
        if let free = result.freeAndCached {
            let available = min(total, (UInt64(vm.free_count) + UInt64(vm.active_count) + UInt64(vm.inactive_count)) * page)
            result.pageable = available - min(available, free)
        }
        result.unused = UInt64(vm.free_count - min(vm.free_count, vm.speculative_count)) * page
        result.wired = UInt64(vm.wire_count) * page
        result.compressed = UInt64(vm.compressor_page_count) * page
        result.swapIn = vm.swapins * page
        result.swapOut = vm.swapouts * page
        return result
    }
}

struct MemorySample {
    struct Point {
        let date: Date
        let free: UInt64
    }

    var date = Date()
    var system: SystemMemorySample
    var model: LocalModelStatus?
    var attempt: ModelMemoryAttempt?
    var swapInDelta: UInt64?
    var swapOutDelta: UInt64?
    var seconds: TimeInterval?
    var falling = false
    var peaks: [MemoryMetric: Double] = [:]
    var recent: [Point] = []

    var capacities: [MemoryMetric: (used: UInt64, total: UInt64)] {
        var result: [MemoryMetric: (UInt64, UInt64)] = [:]
        let total = system.total
        if let free = system.freeAndCached, total > 0 {
            result[.ram] = (total - min(free, total), total)
        }
        if let used = system.metal, let recommended = system.recommended, recommended > 0 {
            result[.metal] = (used, recommended)
        }
        if let usage = model?.lastUsage, let memory = model?.memory, memory.contextTokens > 0 {
            result[.usage] = (usage.inputTokens + usage.outputTokens, UInt64(memory.contextTokens))
        }
        return result
    }
}

/// Session-only high-water marks and a short window for the rate alert.
/// A refresh immediately after a workspace change must not count as a new
/// interval for swap traffic or turn one VM sample into a trend.
struct MemoryHistory {
    private var previous: MemorySample?
    private var points: [MemorySample.Point] = []
    private var falling = false
    private var peaks: [MemoryMetric: Double] = [:]

    mutating func update(_ sample: inout MemorySample) {
        let elapsed = previous.map { sample.date.timeIntervalSince($0.date) }
        if let previous, let elapsed, elapsed > 0, elapsed <= 65 {
            sample.seconds = elapsed
            if let current = sample.system.swapIn, let prior = previous.system.swapIn, current >= prior {
                sample.swapInDelta = current - prior
            }
            if let current = sample.system.swapOut, let prior = previous.system.swapOut, current >= prior {
                sample.swapOutDelta = current - prior
            }
        } else {
            points.removeAll()
            falling = false
        }
        if previous?.model?.id != sample.model?.id ||
            previous?.model?.memory?.contextTokens != sample.model?.memory?.contextTokens {
            peaks[.usage] = nil
        }
        for (metric, amount) in sample.capacities {
            peaks[metric] = max(peaks[metric] ?? 0, Double(amount.used) / Double(amount.total))
        }
        sample.peaks = peaks

        points.removeAll { sample.date.timeIntervalSince($0.date) > 60 }
        if let free = sample.system.freeAndCached, sample.system.total > 0 {
            if let first = points.first, sample.date.timeIntervalSince(first.date) >= 15 {
                let loss = (Double(first.free) - Double(free)) / Double(sample.system.total)
                if loss >= 0.10 { falling = true }
                if loss <= 0.05 { falling = false }
            } else { falling = false }
            if points.last.map({ sample.date.timeIntervalSince($0.date) >= 1 }) ?? true {
                points.append(MemorySample.Point(date: sample.date, free: free))
            }
        } else {
            points.removeAll()
            falling = false
        }
        sample.falling = falling
        sample.recent = points
        if elapsed.map({ $0 >= 0.9 || $0 < 0 }) ?? true { previous = sample }
    }
}
