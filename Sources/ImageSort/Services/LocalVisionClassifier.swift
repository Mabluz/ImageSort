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
    static let defaultModel = MLXWorker.defaultModel
    static let maxPixel = 1024

    /// Modeller fra Hugging Face (f.eks. «mlx-community/…») kjøres med MLX, resten med Ollama.
    static func usesMLX(_ model: String) -> Bool { model.contains("/") }

    static func chatMLX(model: String, prompt: String, images: [String]) async throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ImageSort-mlx-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var paths: [URL] = []
        for (i, b64) in images.enumerated() {
            guard let data = Data(base64Encoded: b64) else { continue }
            let url = dir.appendingPathComponent("\(i + 1).jpg")
            try data.write(to: url)
            paths.append(url)
        }
        return try await MLXWorker.shared.generate(model: model, prompt: prompt, imagePaths: paths)
    }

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

    // MARK: Aldersmetoden: modellen anslår alder på hvert barn, appen kobler alder til navn.

    static func agePrompt(frames: Int) -> String {
        let what = frames > 1 ? "Dette er \(frames) bilder fra samme video." : "Se nøye på hele bildet, også kantene og bakgrunnen."
        return """
        \(what)
        List opp ALLE barn (under 16 år) som er med, også de som bare synes delvis, er uskarpe, sitter på fanget til noen eller står i bakgrunnen.
        For hvert barn: anslå alderen i år (desimaltall, f.eks. 0.8 for en baby, 1.5 for et lite barn som går, 6 for et skolebarn) ut fra kroppsstørrelse, proporsjoner og ansikt.
        Voksne skal ikke listes.
        Svar bare med JSON: {"barn": [{"alder": <tall>, "beskrivelse": "<kort, norsk>"}], "sikker": true/false}
        "sikker" er false hvis bildet er vanskelig å tolke (mørkt, uskarpt, bare en hånd/fot synlig).
        """
    }

    static let ageSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "barn": ["type": "array", "items": ["type": "object", "properties": [
                "alder": ["type": "number"], "beskrivelse": ["type": "string"]], "required": ["alder", "beskrivelse"]]],
            "sikker": ["type": "boolean"],
        ],
        "required": ["barn", "sikker"],
    ]

    /// Kobler anslåtte aldre til barna (alder på opptaksdatoen). Et anslag som ikke passer noen av barna gjør svaret usikkert.
    static func matchAges(_ estimates: [Double], date: Date, children: [Child]) -> (who: Who, confident: Bool) {
        let actual = children.map { (name: $0.name, age: Double(DumpRules.ageMonths(born: $0.birthDate, on: date)) / 12) }
        var found = Set<String>()
        var unmatched = false
        for est in estimates {
            // Nærmeste barn på log-skala (forskjellen mellom 1 og 2 år er større enn mellom 10 og 11).
            let ranked = actual.sorted { abs(log(($0.age + 0.5) / (est + 0.5))) < abs(log(($1.age + 0.5) / (est + 0.5))) }
            guard let best = ranked.first else { continue }
            let dist = abs(log((best.age + 0.5) / (est + 0.5)))
            if dist <= 0.75 { found.insert(best.name) } else { unmatched = true }
        }
        // Modellen anslår gjerne store barn for unge. Er det to barn med klart ulik alder på samme bilde,
        // men begge ble koblet til samme barn, regnes det yngste som det yngste barnet og det eldste som det eldste.
        let kidsSorted = estimates.filter { $0 < 16 }.sorted()
        if found.count == 1, children.count == 2, let lo = kidsSorted.first, let hi = kidsSorted.last,
           (hi + 0.5) / (lo + 0.5) >= 1.65 {
            found = Set(children.map(\.name))
        }
        let names = children.map(\.name).filter { found.contains($0) }
        let who: Who = names.isEmpty ? .other : names.count == children.count ? .both : names.count == 1 ? .child(names[0]) : .child(names[0])
        let partial = names.count > 1 && names.count < children.count
        return (who, !unmatched && !partial)
    }

    static func parseAges(_ content: String, date: Date?, children: [Child]) throws -> VisionVerdict {
        guard let s = content.firstIndex(of: "{"), let e = content.lastIndex(of: "}"), s < e,
              let data = String(content[s...e]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalVisionError.badResponse(String(content.prefix(200)))
        }
        let kids = (obj["barn"] as? [[String: Any]]) ?? []
        let ages = kids.compactMap { ($0["alder"] as? NSNumber)?.doubleValue }
        let note = kids.map { k in
            let a = (k["alder"] as? NSNumber)?.doubleValue.formatted(.number.precision(.fractionLength(0...1))) ?? "?"
            return "\(a) år: \(k["beskrivelse"] as? String ?? "")"
        }.joined(separator: "; ")
        let m = matchAges(ages, date: date ?? Date(), children: children)
        return VisionVerdict(who: m.who, confident: m.confident && (obj["sikker"] as? Bool ?? false),
                             note: note.isEmpty ? "ingen barn" : note)
    }

    // MARK: Utsnittmetoden: Apple finner personene, modellen anslår alder per utsnitt.

    static func cropPrompt(count: Int) -> String {
        """
        Her er \(count) utsnitt fra samme familiebilde. Hvert utsnitt viser én person (nummerert 1–\(count) i rekkefølgen de kommer).
        For hvert utsnitt: anslå personens alder i år ut fra kroppsstørrelse, proporsjoner og ansikt (desimaltall, f.eks. 0.8 for en baby, 1.5 for et lite barn som går, 6 for et skolebarn, 35 for en voksen).
        Svar bare med JSON: {"personer": [{"nr": <1–\(count)>, "alder": <tall>}], "sikker": true/false}
        "sikker" er false hvis noen av utsnittene er vanskelige å tolke.
        """
    }

    static let cropSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "personer": ["type": "array", "items": ["type": "object", "properties": [
                "nr": ["type": "integer"], "alder": ["type": "number"]], "required": ["nr", "alder"]]],
            "sikker": ["type": "boolean"],
        ],
        "required": ["personer", "sikker"],
    ]

    /// Klassifiserer med utsnitt av hver person. Finner Apple ingen personer, brukes hele bildet.
    static func classifyByCrops(images: [CGImage], date: Date?, children: [Child], model: String) async throws -> VisionVerdict {
        let crops = images.flatMap { PersonCropper.crops(of: $0) }
        if crops.isEmpty {
            let full = images.compactMap { PersonCropper.scaled($0, maxSide: 768).flatMap(jpegBase64) }
            var v = try await classify(imagesBase64: full, date: date, children: children, model: model, useAges: true)
            v.note = "fant ingen personer; " + v.note
            return v
        }
        let encoded = crops.compactMap(jpegBase64)
        let content = try await chat(model: model, prompt: cropPrompt(count: encoded.count), images: encoded, format: cropSchema)
        guard let s = content.firstIndex(of: "{"), let e = content.lastIndex(of: "}"), s < e,
              let data = String(content[s...e]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw LocalVisionError.badResponse(String(content.prefix(200)))
        }
        let people = (obj["personer"] as? [[String: Any]]) ?? []
        let ages = people.compactMap { ($0["alder"] as? NSNumber)?.doubleValue }
        let kids = ages.filter { $0 < 16 }
        let m = matchAges(kids, date: date ?? Date(), children: children)
        var confident = m.confident && (obj["sikker"] as? Bool ?? false) && ages.count == encoded.count
        // Mangler ett av barna kan det skjule seg; vær forsiktig når bildet har mange personer.
        if case .child = m.who, crops.count >= 4 { confident = false }
        let note = ages.map { $0.formatted(.number.precision(.fractionLength(0...1))) + " år" }.joined(separator: ", ")
        return VisionVerdict(who: m.who, confident: confident, note: "\(crops.count) personer: " + note)
    }

    /// Ett kall til Ollama, returnerer modellens tekst.
    static func chat(model: String, prompt: String, images: [String], format: [String: Any]) async throws -> String {
        guard isLocalModel(model) else { throw LocalVisionError.cloudModel(model) }
        if usesMLX(model) { return try await chatMLX(model: model, prompt: prompt, images: images) }
        let body: [String: Any] = [
            "model": model, "stream": false, "think": false, "format": format,
            "options": ["temperature": 0, "num_predict": 200], "keep_alive": "10m",
            "messages": [["role": "user", "content": prompt, "images": images]],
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
        return content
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
    static func classify(imagesBase64: [String], date: Date?, children: [Child], model: String,
                         useAges: Bool = true) async throws -> VisionVerdict {
        let content = try await chat(model: model,
                                     prompt: useAges ? agePrompt(frames: imagesBase64.count)
                                                     : prompt(children: children, date: date, frames: imagesBase64.count),
                                     images: imagesBase64,
                                     format: useAges ? ageSchema : schema(children: children))
        return useAges ? try parseAges(content, date: date, children: children) : try parse(content, children: children)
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

extension LocalVisionClassifier {
    /// Kjører to uavhengige vurderinger: modellen ser hele bildet (navn ut fra alder), og hver person
    /// som utsnitt (anslått alder). Bare når begge er sikre og enige regnes svaret som sikkert.
    /// Målt på allerede sorterte bilder: enige svar var riktige i 31 av 31 tilfeller.
    static func classifyCombined(images: [CGImage], date: Date?, children: [Child], model: String) async throws -> VisionVerdict {
        let full = images.compactMap { PersonCropper.scaled($0, maxSide: 768).flatMap(jpegBase64) }
        let byName = try await classify(imagesBase64: full, date: date, children: children, model: model, useAges: false)
        let byCrops = try await classifyByCrops(images: images, date: date, children: children, model: model)
        let agree = byName.who == byCrops.who
        let confident = agree && byName.confident && byCrops.confident
        let note = agree ? byCrops.note
            : "Uenige: helt bilde sier \(byName.who.label), utsnitt sier \(byCrops.who.label) (\(byCrops.note))"
        return VisionVerdict(who: byName.who, confident: confident, note: note)
    }
}
