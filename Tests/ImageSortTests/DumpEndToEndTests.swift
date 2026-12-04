import Testing
import Foundation
@testable import ImageSort

/// Kjører hele «Sorter dump» på en KOPI av en dump-mappe, og angrer etterpå. Kjøres bare manuelt:
///   IMAGESORT_DUMP_E2E=/sti/til/kopi IMAGESORT_CHILDREN="Ola=2024-01-31,Kari=2019-05-17" swift test --filter DumpEndToEnd
@Suite struct DumpEndToEnd {
    static let env = ProcessInfo.processInfo.environment

    @Test(.enabled(if: env["IMAGESORT_DUMP_E2E"] != nil), .timeLimit(.minutes(60)))
    @MainActor func sortAndUndo() async throws {
        let root = URL(fileURLWithPath: Self.env["IMAGESORT_DUMP_E2E"]!)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let saved = Settings.children
        defer { Settings.children = saved }
        Settings.children = (Self.env["IMAGESORT_CHILDREN"] ?? "").split(separator: ",").compactMap { part in
            let kv = part.split(separator: "=")
            return kv.count == 2 ? f.date(from: String(kv[1])).map { Child(name: String(kv[0]), birthDate: $0.addingTimeInterval(43200)) } : nil
        }
        let before = Set(DumpSorter.looseFiles(in: root).map(\.lastPathComponent))
        let dump = DumpViewModel()
        dump.root = root
        let start = Date()
        dump.start()
        while dump.phase != .finished {
            if dump.phase == .idle, let e = dump.errorMessage { Issue.record("\(e)"); return }
            try await Task.sleep(for: .milliseconds(300))
        }
        log("Tid: \(Int(Date().timeIntervalSince(start))) s for \(before.count) filer")
        log("Duplikater: \(dump.duplicates.map { "\($0.file) = \($0.sortedAs)" })")
        for row in dump.summary { log("  \(row.count) → \(row.folder)") }
        for item in dump.items {
            switch item.status {
            case .sorted(let folders): log("✓ \(item.fileName) → \(folders.joined(separator: " + "))  [\(item.verdict?.note ?? "")]")
            case .needsYou(let why): log("? \(item.fileName): \(why)  [forslag \(item.verdict?.who.label ?? "-")]")
            default: log("! \(item.fileName): \(item.status)")
            }
        }
        #expect(!dump.duplicates.isEmpty)

        // Angre alt: alle filene skal tilbake i roten.
        while dump.canUndo { dump.undo() }
        let after = Set(DumpSorter.looseFiles(in: root).map(\.lastPathComponent))
        #expect(after == before, "Etter angre: mangler \(before.subtracting(after)), ekstra \(after.subtracting(before))")
        log("Angre OK: \(after.count) filer tilbake i roten")
    }
}

private func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
