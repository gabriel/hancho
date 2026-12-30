// Run with "xcrun swift scripts/memory.swift [samples]". Read only, one sample
// per second by default. Metal's currentAllocatedSize would describe this process alone.
import Darwin
import Foundation
import Metal

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func kernelValue<T>(_ name: String, _ initial: T) -> T? {
    var value = initial
    var size = MemoryLayout<T>.size
    let result = withUnsafeMutablePointer(to: &value) { sysctlbyname(name, $0, &size, nil, 0) }
    return result == 0 && size == MemoryLayout<T>.size ? value : nil
}

func pages(_ host: host_t) -> vm_statistics64_data_t {
    var vm = vm_statistics64_data_t()
    let capacity = MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size
    var count = mach_msg_type_number_t(capacity)
    let result = withUnsafeMutablePointer(to: &vm) {
        $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard result == KERN_SUCCESS else { fail("Could not read Mach VM statistics") }
    return vm
}

let usage = "Usage: hancho-memory [--json] [--interval-ms milliseconds] [positive sample count]"
var arguments = CommandLine.arguments.dropFirst()
if arguments.first == "--help" {
    print(usage)
    print("Read system memory once per second by default. The table uses GiB. JSON lines use bytes.")
    exit(0)
}
let json = arguments.first == "--json"
if json { arguments = arguments.dropFirst() }
var interval = 1000
if arguments.first == "--interval-ms" {
    guard let value = arguments.dropFirst().first, let ms = Int(value), ms > 0 else { fail(usage) }
    interval = ms
    arguments = arguments.dropFirst(2)
}
guard arguments.count <= 1, let samples = Int(arguments.first ?? "1"), samples > 0 else { fail(usage) }
guard let device = MTLCreateSystemDefaultDevice(), device.hasUnifiedMemory else {
    fail("This diagnostic requires a unified memory Metal device.")
}

let host = mach_host_self()
defer { mach_port_deallocate(mach_task_self_, host) }
var pageSize: vm_size_t = 0
guard host_page_size(host, &pageSize) == KERN_SUCCESS else { fail("Could not read VM page size") }
let gib = 1_073_741_824.0
let page = Double(pageSize) / gib
let ram = Double(ProcessInfo.processInfo.physicalMemory) / gib
let usable = kernelValue("hw.memsize_usable", UInt64(0)).map { String(format: "%.2f", Double($0) / gib) }
let recommendation = Double(device.recommendedMaxWorkingSetSize) / gib
if !json {
    print(String(format: "GiB   RAM %.2f   VM usable %@   Metal recommendation %.2f   Single buffer limit %.2f",
                 ram, usable ?? "unknown", recommendation, Double(device.maxBufferLength) / gib))
    print("Pressure   Unused  Free+cache  Host est.  Available   Wired  Compressed    Swap  Swap-in  Swap-out")
}
var previous: vm_statistics64_data_t?
for index in 0..<samples {
    if index > 0 { Thread.sleep(forTimeInterval: Double(interval) / 1000) }
    guard let level = kernelValue("kern.memorystatus_vm_pressure_level", UInt32(0)) else {
        fail("Could not read memory pressure")
    }
    guard let swap = kernelValue("vm.swapusage", xsw_usage()) else { fail("Could not read swap usage") }
    let vm = pages(host)
    let pressure = [1: "normal  ", 2: "warning ", 4: "critical"][Int(level)] ?? "unknown "
    // Mach includes speculative pages in both free and external counts.
    let free = Double(vm.free_count)
    let unused = max(0, free - Double(vm.speculative_count))
    let reclaimable = unused + Double(vm.external_page_count) + Double(vm.purgeable_count)
    let available = min(ram, (free + Double(vm.active_count) + Double(vm.inactive_count)) * page)
    let wired = Double(vm.wire_count)
    let compressed = Double(vm.compressor_page_count)
    let occupied = Double(vm.internal_page_count) + wired + compressed - Double(vm.purgeable_count)
    let immediate = max(0, ram - max(0, occupied) * page)
    let cached = min(available, immediate, reclaimable * page)
    if json {
        var row: [String: Any] = [
            "chip": device.name,
            "pressure": pressure.trimmingCharacters(in: .whitespaces),
            "total": ProcessInfo.processInfo.physicalMemory, "available": UInt64(available * gib),
            "freeAndCached": UInt64(cached * gib), "pageable": UInt64((available - cached) * gib),
            "unused": UInt64(unused * page * gib), "hostEstimate": UInt64(immediate * gib),
            "wired": UInt64(wired * page * gib), "compressed": UInt64(compressed * page * gib),
            "swap": swap.xsu_used, "metalRecommendation": device.recommendedMaxWorkingSetSize
        ]
        if let previous, vm.swapins >= previous.swapins, vm.swapouts >= previous.swapouts {
            row["swapIn"] = (vm.swapins - previous.swapins) * UInt64(pageSize)
            row["swapOut"] = (vm.swapouts - previous.swapouts) * UInt64(pageSize)
        }
        let line = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys])
        FileHandle.standardOutput.write(line + Data([0x0a]))
        previous = vm
        continue
    }
    let traffic = previous.map {
        String(format: "%8.3f %9.3f", Double(vm.swapins - $0.swapins) * page, Double(vm.swapouts - $0.swapouts) * page)
    } ?? "       -         -"
    print(pressure + String(format: "%9.3f %11.3f %10.3f %10.3f %7.3f %11.3f %7.3f ",
                            unused * page, cached, immediate, available, wired * page, compressed * page,
                            Double(swap.xsu_used) / gib) + traffic)
    previous = vm
}
