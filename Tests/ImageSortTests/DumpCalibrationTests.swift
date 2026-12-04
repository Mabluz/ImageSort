import Testing
import Foundation
@testable import ImageSort

/// Måler den lokale bildemodellen mot bilder som allerede er sortert. Kjøres bare manuelt:
///   IMAGESORT_DUMP_DIR=/sti/til/dump IMAGESORT_CHILDREN="Ola=2024-01-31,Kari=2019-05-17" \
///     [IMAGESORT_DUMP_LIMIT=40] [IMAGESORT_DUMP_MODEL=qwen2.5vl:7b] \
///     swift test --filter DumpCalibration
/// Leser bare filene; ingenting flyttes.
@Suite struct DumpCalibration {
    static let env = ProcessInfo.processInfo.environment

    @Test(.enabled(if: env["IMAGESORT_DUMP_DIR"] != nil), .timeLimit(.minutes(120)))
    func measureAccuracy() async throws {
        let root = URL(fileURLWithPath: Self.env["IMAGESORT_DUMP_DIR"]!)
        let model = Self.env["IMAGESORT_DUMP_MODEL"] ?? LocalVisionClassifier.defaultModel
        let limit = Int(Self.env["IMAGESORT_DUMP_LIMIT"] ?? "") ?? .max
        // Navn og fødselsdatoer kommer fra miljøet, aldri fra koden.
        let children: [Child] = (Self.env["IMAGESORT_CHILDREN"] ?? "").split(separator: ",").compactMap { part in
            let kv = part.split(separator: "=")
            guard kv.count == 2 else { return nil }
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = .current
            return f.date(from: String(kv[1])).map { Child(name: String(kv[0]), birthDate: $0.addingTimeInterval(12 * 3600)) }
        }
        try #require(!children.isEmpty, "Sett IMAGESORT_CHILDREN")

        // Fasit: filnavn i Felles = Begge (kopiene i barnemappene telles ikke dobbelt).
        let exts: Set<String> = ["jpg", "jpeg", "png", "heic"]
        func files(_ top: String) -> [URL] {
            let e = FileManager.default.enumerator(at: root.appendingPathComponent(top), includingPropertiesForKeys: nil)
            return (e?.allObjects as? [URL] ?? []).filter { exts.contains($0.pathExtension.lowercased()) }
        }
        var truth: [(URL, Who)] = files("Felles").map { ($0, .both) }
        let shared = Set(truth.map { $0.0.lastPathComponent })
        for c in children {
            truth += files(c.name).filter { !shared.contains($0.lastPathComponent) }.map { ($0, .child(c.name)) }
        }
        truth += files("Annet").map { ($0, .other) }
        // Spre utvalget jevnt når det er begrenset.
        truth.sort { $0.0.lastPathComponent < $1.0.lastPathComponent }
        if truth.count > limit {
            let step = Double(truth.count) / Double(limit)
            truth = (0..<limit).map { truth[Int(Double($0) * step)] }
        }

        var ok = 0, sure = 0, sureOk = 0, n = 0
        var perClass: [String: (Int, Int)] = [:]
        let start = Date()
        for (url, who) in truth {
            let date = FolderScanner.captureDate(of: url) ?? FolderScanner.dateFromFileName(url.lastPathComponent)
            let t0 = Date()
            let v: VisionVerdict
            if Self.env["IMAGESORT_DUMP_MODE"] == "crops" {
                guard let cg = ImageLoader.cgImage(url: url, maxPixel: 2048) else { continue }
                v = try await LocalVisionClassifier.classifyByCrops(images: [cg], date: date, children: children, model: model)
            } else {
                guard let img = LocalVisionClassifier.jpegBase64(url) else { continue }
                v = try await LocalVisionClassifier.classify(imagesBase64: [img], date: date, children: children, model: model,
                                                             useAges: Self.env["IMAGESORT_DUMP_MODE"] != "names")
            }
            n += 1
            let hit = v.who == who
            if hit { ok += 1 }
            if v.confident { sure += 1; if hit { sureOk += 1 } }
            let c = perClass[who.label] ?? (0, 0)
            perClass[who.label] = (c.0 + (hit ? 1 : 0), c.1 + 1)
            log(String(format: "%@ %@ fasit=%@ svar=%@ %@ %.1fs  %@", hit ? "✓" : "✗",
                         url.lastPathComponent, who.label, v.who.label, v.confident ? "sikker" : "usikker",
                         Date().timeIntervalSince(t0), v.note))
        }
        let secs = Date().timeIntervalSince(start)
        log("\n== \(model): \(ok)/\(n) riktige (\(100 * ok / max(n, 1)) %)")
        log("== sikre: \(sure)/\(n) (\(100 * sure / max(n, 1)) %), av dem riktige: \(sureOk)/\(sure) (\(100 * sureOk / max(sure, 1)) %)")
        for (k, v) in perClass.sorted(by: { $0.key < $1.key }) { log("== \(k): \(v.0)/\(v.1)") }
        log(String(format: "== %.1f s per bilde", secs / Double(max(n, 1))))
    }
}

/// Skriver uten buffer (stderr), så fremdriften kan følges i en loggfil.
private func log(_ s: String) {
    FileHandle.standardError.write(Data((s + "\n").utf8))
}
