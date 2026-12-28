// Run with "xcrun swift scripts/memory.swift [samples]". Read only, one sample
// per second. Metal's currentAllocatedSize would describe this process alone.
import Darwin
import Foundation
import Metal

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func readKernelValue<T>(_ name: String, into value: inout T) {
    var size = MemoryLayout<T>.size
    let result = withUnsafeMutablePointer(to: &value) { sysctlbyname(name, $0, &size, nil, 0) }
    guard result == 0, size == MemoryLayout<T>.size else { fail("Could not read \(name)") }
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

guard CommandLine.arguments.count <= 2, let samples = Int(CommandLine.arguments.dropFirst().first ?? "1"),
      samples > 0 else { fail("Usage: xcrun swift scripts/memory.swift [positive sample count]") }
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
let recommendation = Double(device.recommendedMaxWorkingSetSize) / gib
print(String(format: "GiB   RAM %.2f   Metal recommendation %.2f   Single buffer limit %.2f",
             ram, recommendation, Double(device.maxBufferLength) / gib))
print("Pressure   Unused  Free+cache  Host est.  Available   Wired  Compressed    Swap  Swap-in  Swap-out")
var previous: vm_statistics64_data_t?
for index in 0..<samples {
    if index > 0 { Thread.sleep(forTimeInterval: 1) }
    var level: UInt32 = 0
    var swap = xsw_usage()
    readKernelValue("kern.memorystatus_vm_pressure_level", into: &level)
    readKernelValue("vm.swapusage", into: &swap)
    let vm = pages(host)
    let pressure = [1: "normal  ", 2: "warning ", 4: "critical"][Int(level)] ?? "unknown "
    // Mach includes speculative pages in free_count. Count them once as cache.
    let free = Double(vm.free_count)
    let unused = max(0, free - Double(vm.speculative_count))
    let reclaimable = free + Double(vm.external_page_count) + Double(vm.purgeable_count)
    let available = min(ram, (free + Double(vm.active_count) + Double(vm.inactive_count)) * page)
    let wired = Double(vm.wire_count)
    let compressed = Double(vm.compressor_page_count)
    let occupied = Double(vm.internal_page_count) + wired + compressed - Double(vm.purgeable_count)
    let immediate = max(0, ram - max(0, occupied) * page)
    let cached = min(immediate, reclaimable * page)
    let traffic = previous.map {
        String(format: "%8.3f %9.3f", Double(vm.swapins - $0.swapins) * page, Double(vm.swapouts - $0.swapouts) * page)
    } ?? "       -         -"
    print(pressure + String(format: "%9.3f %11.3f %10.3f %10.3f %7.3f %11.3f %7.3f ",
                            unused * page, cached, immediate, available, wired * page, compressed * page,
                            Double(swap.xsu_used) / gib) + traffic)
    previous = vm
}
