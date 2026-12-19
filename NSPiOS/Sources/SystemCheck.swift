import Foundation
import Darwin
import os
import SwiftUI

/// Was die Spiele vom System bekommen. NSPiOS läuft im selben Prozess wie die Spiele (LiveContainer):
/// es zählen LiveContainers Entitlements, und genau die prüft das hier.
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

    /// Belegter Speicher dieses Prozesses (phys_footprint) und noch verfügbarer, in MB.
    nonisolated static func memoryMB() -> (used: Int, available: Int) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return ((kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0) >> 20, Int(os_proc_available_memory()) >> 20)
    }

    /// Speichergrenze dieses Prozesses in MB (belegt + noch verfügbar).
    static func memoryLimitMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        let footprint = kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
        return (footprint + Int(os_proc_available_memory())) / (1 << 20)
    }

    /// Lässt sich ein großer Adressraum reservieren (wie ihn große Spiele brauchen)? Nur reserviert, nie belegt.
    static func canReserve(gigabytes: Int) -> Bool {
        let size = gigabytes << 30
        guard let p = mmap(nil, size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0), p != MAP_FAILED else { return false }
        munmap(p, size)
        return true
    }
}

/// Anzeige in den Einstellungen: Arbeitsspeicher und Adressraum für die Spiele.
struct SystemCheckSection: View {
    @State private var memory = false
    @State private var limit = 0
    @State private var extended = false
    @State private var reserve16 = false
    @State private var reserve64 = false

    var body: some View {
        Section {
            row(L("More memory", "Mehr Arbeitsspeicher"), ok: memory,
                detail: L("Limit \(limit) MB", "Grenze \(limit) MB") + (memory ? "" : L(" · entitlement missing", " · Entitlement fehlt")))
            row(L("Large address space", "Großer Adressraum"), ok: extended || reserve64,
                detail: (extended ? L("entitlement active", "Entitlement aktiv") : L("entitlement missing", "Entitlement fehlt"))
                    + " · 16 GB " + (reserve16 ? "✓" : "✗") + " · 64 GB " + (reserve64 ? "✓" : "✗"))
        } header: {
            Text(L("System for games", "System für Spiele"))
        } footer: {
            Text(L("Games run inside LiveContainer, so its signing decides. Large games (e.g. with virtual address memory) need the large address space; without it they may not start. Fix: re-sign LiveContainer with both entitlements (e.g. SideStore with your own certificate).",
                   "Spiele laufen in LiveContainer, also entscheidet dessen Signatur. Große Spiele (z. B. mit virtuellem Adressspeicher) brauchen den großen Adressraum; ohne starten sie evtl. nicht. Abhilfe: LiveContainer mit beiden Entitlements signieren (z. B. SideStore mit eigenem Zertifikat)."))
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
        .listRowBackground(Theme.rowBackground)
    }
}
