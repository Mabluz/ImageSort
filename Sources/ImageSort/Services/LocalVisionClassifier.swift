import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Svar fra den lokale bildemodellen.
struct VisionVerdict: Equatable, Sendable {
    var who: Who
    var confident: Bool
    var note: String
}

enum LocalVisionError: LocalizedError {
    case cloudModel(String)
    case notRunning
    case modelMissing(String)
    case failed(String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .cloudModel(let m): return "«\(m)» kjører i skyen og ville sendt bildene ut. Velg en lokal modell."
        case .notRunning: return "Ollama kjører ikke. Start Ollama-appen (eller `ollama serve`)."
        case .modelMissing(let m): return "Modellen «\(m)» er ikke lastet ned. Kjør `ollama pull \(m)` i Terminal."
        case .failed(let m): return "Den lokale modellen feilet: \(m)"
        case .badResponse(let m): return "Forsto ikke svaret fra den lokale modellen: \(m)"
        }
    }
}

/// Avgjør hvem som er på et bilde med en bildemodell som kjører lokalt i Ollama.
/// Snakker bare med localhost – ingen bilder forlater Macen.
enum LocalVisionClassifier {
    static let endpoint = URL(string: "http://127.0.0.1:11434")!
    static let defaultModel = "qwen2.5vl:7b"
    static let maxPixel = 768

    static func isLocalModel(_ name: String) -> Bool {
        !name.lowercased().contains("-cloud") && !name.lowercased().hasSuffix(":cloud")
    }

    /// Installerte modeller, eller nil hvis Ollama ikke svarer.
    static func installedModels() async -> [String]? {
        var req = URLRequest(url: endpoint.appendingPathComponent("api/tags"))
        req.timeoutInterval = 3
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = obj["models"] as? [[String: Any]] else { return nil }
        return models.compactMap { $0["name"] as? String }
    }

    /// Prompten. Barna beskrives med alder på opptaksdatoen, for det er alder som skiller dem.
    static func prompt(children: [Child], date: Date?, frames: Int) -> String {
        let sorted = children.sorted { $0.birthDate > $1.birthDate } // yngst først
        let ref = date ?? Date()
        let lines = sorted.map { c in
            "- \(c.name): \(DumpRules.ageText(born: c.birthDate, on: ref)) gammel"
        }.joined(separator: "\n")
        let what = frames > 1 ? "Dette er \(frames) bilder fra samme video." : "Dette er et familiebilde."
        let keys = sorted.map { "\"\($0.name)\": true/false" }.joined(separator: ", ")
        return """
        \(what) Familien har disse barna\(date == nil ? " (omtrent)" : " da bildet ble tatt"):
        \(lines)
        Barna skilles på alder og størrelse, ikke ansikt. Voksne og andre barn som er tydelig eldre/yngre teller ikke.
        Hvilke av barna er med på bildet? Et barn som bare synes litt (bakhode, del av kroppen) teller også hvis du ser hvem det er.
        Svar bare med JSON: {\(keys), "sikker": true/false, "notat": "<kort, norsk>"}
        "sikker" er false hvis det er vanskelig å se, eller du er i tvil om hvilket barn det er.
        """
    }

    static func schema(children: [Child]) -> [String: Any] {
        var props: [String: Any] = ["sikker": ["type": "boolean"], "notat": ["type": "string"]]
        for c in children { props[c.name] = ["type": "boolean"] }
        return ["type": "object", "properties": props, "required": children.map(\.name) + ["sikker", "notat"]]
    }

    static func jpegBase64(_ url: URL) -> String? {
        guard let cg = ImageLoader.cgImage(url: url, maxPixel: maxPixel) else { return nil }
        return jpegBase64(cg)
    }

    static func jpegBase64(_ cg: CGImage) -> String? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (data as Data).base64EncodedString()
    }

    /// Klassifiserer ett bilde (eller flere bilder fra samme video).
    static func classify(imagesBase64: [String], date: Date?, children: [Child], model: String) async throws -> VisionVerdict {
        guard isLocalModel(model) else { throw LocalVisionError.cloudModel(model) }
        let body: [String: Any] = [
            "model": model,
            "stream": false,
            "format": schema(children: children),
            "options": ["temperature": 0],
            "keep_alive": "10m",
            "messages": [["role": "user", "content": prompt(children: children, date: date, frames: imagesBase64.count),
                          "images": imagesBase64]],
        ]
        var req = URLRequest(url: endpoint.appendingPathComponent("api/chat"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        req.timeoutInterval = 300
        let data: Data, resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) } catch { throw LocalVisionError.notRunning }
        let text = String(data: data, encoding: .utf8) ?? ""
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            if http.statusCode == 404 { throw LocalVisionError.modelMissing(model) }
            throw LocalVisionError.failed(String(text.prefix(300)))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = obj["message"] as? [String: Any], let content = msg["content"] as? String else {
            throw LocalVisionError.badResponse(String(text.prefix(200)))
        }
        return try parse(content, children: children)
    }

    static func parse(_ content: String, children: [Child]) throws -> VisionVerdict {
        guard let s = content.firstIndex(of: "{"), let e = content.lastIndex(of: "}"), s < e,
              let data = String(content[s...e]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalVisionError.badResponse(String(content.prefix(200)))
        }
        let present = children.filter { (obj[$0.name] as? Bool) == true }.map(\.name)
        let who: Who
        switch present.count {
        case 0: who = .other
        case 1: who = .child(present[0])
        default: who = present.count == children.count ? .both : .child(present[0])
        }
        // Med flere enn to barn finnes ingen «delvis felles»-regel; behandle det som usikkert.
        let ambiguous = present.count > 1 && present.count < children.count
        return VisionVerdict(who: who, confident: (obj["sikker"] as? Bool ?? false) && !ambiguous,
                             note: obj["notat"] as? String ?? "")
    }
}
