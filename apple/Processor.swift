import Foundation
import Darwin

// The kernel reports ticks accumulated across all cores. Send counters to
// Dart so each viewer can measure its interval without blocking the UI.
enum Processor {
  static func counters() -> [Int64] {
    var stats = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
    let capacity = Int(count)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let status = withUnsafeMutablePointer(to: &stats) { ptr in
      ptr.withMemoryRebound(to: integer_t.self, capacity: capacity) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    let heat = Int64(ProcessInfo.processInfo.thermalState.rawValue)
    guard status == KERN_SUCCESS else { return [0, 0, heat] }
    let (user, system, idle, nice) = stats.cpu_ticks
    let busy = Int64(user) + Int64(system) + Int64(nice)
    return [busy, busy + Int64(idle), heat]
  }
}
