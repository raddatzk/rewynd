import Foundation
import os

/// Numbers for the debug overlay, to check that memory stays flat during long sessions.
enum Diagnostics {
    /// Memory the system charges to this app, in bytes. Same number as Xcode's memory gauge.
    static func memoryFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    /// Memory the app may still use before the system terminates it, in bytes.
    static func availableMemory() -> Int {
        os_proc_available_memory()
    }

    static func thermalState() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: String(localized: "normal")
        case .fair: String(localized: "warm")
        case .serious: String(localized: "heiß")
        case .critical: String(localized: "kritisch")
        @unknown default: "?"
        }
    }

    static func megabytes(_ bytes: some BinaryInteger) -> String {
        String(format: "%.0f MB", Double(bytes) / 1_048_576)
    }
}

extension Duration {
    var secondsText: String {
        String(format: "%.1f s", seconds)
    }
}
