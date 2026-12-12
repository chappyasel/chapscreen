import Darwin
import Foundation

/// This Mac's load and free memory, for the All Macs tiles and `/stats`.
enum Stats {
    /// {"load": load per core, "mem": free memory in GB}. Load per core is the lower of the 1- and
    /// 5-minute load averages over the core count. Free memory is the kernel's memorystatus_level share
    /// of the RAM, less swap beyond half the RAM, and none at critical pressure.
    static func read() -> [String: Any] {
        var avg = [Double](repeating: 0, count: 3)
        let n = getloadavg(&avg, 3)
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let load = n >= 2 ? min(avg[0], avg[1]) / Double(cores) : 0
        let ram = Double(ProcessInfo.processInfo.physicalMemory)
        let level = Double(int("kern.memorystatus_level") ?? 0)
        let pressure = int("kern.memorystatus_vm_pressure_level") ?? 1
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let swapUsed = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 ? Double(swap.xsu_used) : 0
        let free = pressure >= 4 ? 0 : max(0, level / 100 * ram - max(0, swapUsed - ram / 2))
        return ["load": NSDecimalNumber(string: String(format: "%.2f", load)),
                "mem": NSDecimalNumber(string: String(format: "%.1f", free / 1_073_741_824))]
    }

    private static func int(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? Int(value) : nil
    }
}
