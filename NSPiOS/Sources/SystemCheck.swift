import Foundation
import Darwin
import os
import SwiftUI

/// What the games get from the system. NSPiOS runs in the same process as the games (LiveContainer):
/// LiveContainer's entitlements count, and those are exactly what is checked here.
enum SystemCheck {
    @_silgen_name("SecTaskCreateFromSelf")
    private static func SecTaskCreateFromSelf(_ allocator: CFAllocator?) -> OpaquePointer?

    @_silgen_name("SecTaskCopyValueForEntitlement")
    private static func SecTaskCopyValueForEntitlement(_ task: OpaquePointer, _ entitlement: NSString, _ error: NSErrorPointer) -> CFTypeRef?

    static func hasEntitlement(_ name: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        defer { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(task)).release() }
        guard let value = SecTaskCopyValueForEntitlement(task, name as NSString, nil) else { return false }
        return (value as? NSNumber)?.boolValue ?? (value as? Bool) ?? false
    }

    static let increasedMemory = "com.apple.developer.kernel.increased-memory-limit"
    static let extendedVA = "com.apple.developer.kernel.extended-virtual-addressing"

    /// Memory used by this process (phys_footprint) and memory still available, in MB.
    nonisolated static func memoryMB() -> (used: Int, available: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ((kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0) >> 20, Int(os_proc_available_memory()) >> 20)
    }

    /// Memory limit of this process in MB (used + still available).
    static func memoryLimitMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let footprint = kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
        return (footprint + Int(os_proc_available_memory())) / (1 << 20)
    }

    /// Can a large address space be reserved (as large games need)? Only reserved, never used.
    static func canReserve(gigabytes: Int) -> Bool {
        let size = gigabytes << 30
        guard let p = mmap(nil, size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0), p != MAP_FAILED else { return false }
        munmap(p, size)
        return true
    }
}

/// "System" window in the settings: memory and address space for the games.
struct SystemPanel: View {
    @State private var memory = false
    @State private var limit = 0
    @State private var extended = false
    @State private var reserve16 = false
    @State private var reserve64 = false

    var body: some View {
        PanelGroup(title: L("System for games", "System für Spiele"),
                   footer: L("Games run inside LiveContainer, so its signing decides. Large games (e.g. with virtual address memory) need the large address space; without it they may not start. Fix: re-sign LiveContainer with both entitlements (e.g. SideStore with your own certificate).",
                             "Spiele laufen in LiveContainer, also entscheidet dessen Signatur. Große Spiele (z. B. mit virtuellem Adressspeicher) brauchen den großen Adressraum; ohne starten sie evtl. nicht. Abhilfe: LiveContainer mit beiden Entitlements signieren (z. B. SideStore mit eigenem Zertifikat).")) {
            row(L("More memory", "Mehr Arbeitsspeicher"), ok: memory,
                detail: L("Limit \(limit) MB", "Grenze \(limit) MB") + (memory ? "" : L(" · entitlement missing", " · Entitlement fehlt")))
            row(L("Large address space", "Großer Adressraum"), ok: extended || reserve64,
                detail: (extended ? L("entitlement active", "Entitlement aktiv") : L("entitlement missing", "Entitlement fehlt"))
                    + " · 16 GB " + (reserve16 ? "✓" : "✗") + " · 64 GB " + (reserve64 ? "✓" : "✗"))
        }
        .task {
            memory = SystemCheck.hasEntitlement(SystemCheck.increasedMemory)
            extended = SystemCheck.hasEntitlement(SystemCheck.extendedVA)
            limit = SystemCheck.memoryLimitMB()
            reserve16 = SystemCheck.canReserve(gigabytes: 16)
            reserve64 = SystemCheck.canReserve(gigabytes: 64)
        }
    }

    private func row(_ title: String, ok: Bool, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(ok ? .green : .orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }
    }
}
