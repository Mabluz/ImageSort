import AppKit
import Observation

/// Holder styr på den lokale AI-motoren (Ollama): finnes den, kjører den, er modellen lastet ned?
/// Kan installere (Homebrew), starte, og laste ned/oppdatere modellen.
@Observable @MainActor
final class OllamaManager {
    static let shared = OllamaManager()

    enum State: Equatable {
        case checking
        case notInstalled
        case notRunning
        case modelMissing
        case ready
    }

    var state: State = .checking
    var version: String?
    var binaryPath: String?
    var hasBrew = false
    var busy: String?
    var progress: Double?
    var error: String?

    var model: String { UserDefaults.standard.string(forKey: Settings.localModelKey) ?? LocalVisionClassifier.defaultModel }

    static let binaryCandidates = ["/opt/homebrew/bin/ollama", "/usr/local/bin/ollama",
                                   "/Applications/Ollama.app/Contents/Resources/ollama"]

    func refresh() async {
        if state != .ready { state = .checking }
        binaryPath = Self.binaryCandidates.first { FileManager.default.isExecutableFile(atPath: $0) }
        hasBrew = FileManager.default.isExecutableFile(atPath: "/opt/homebrew/bin/brew")
            || FileManager.default.isExecutableFile(atPath: "/usr/local/bin/brew")
        version = await Self.serverVersion()
        if version == nil {
            state = binaryPath == nil ? .notInstalled : .notRunning
            return
        }
        let models = await LocalVisionClassifier.installedModels() ?? []
        state = models.contains(where: { Self.sameModel($0, model) }) ? .ready : .modelMissing
    }

    static func sameModel(_ a: String, _ b: String) -> Bool {
        func norm(_ s: String) -> String { s.contains(":") ? s : s + ":latest" }
        return norm(a) == norm(b)
    }

    static func serverVersion() async -> String? {
        var req = URLRequest(url: LocalVisionClassifier.endpoint.appendingPathComponent("api/version"))
        req.timeoutInterval = 2
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return obj["version"] as? String
    }

    /// Installerer med Homebrew hvis det finnes, ellers åpnes nedlastingssiden.
    func install() async {
        guard hasBrew else {
            NSWorkspace.shared.open(URL(string: "https://ollama.com/download/mac")!)
            return
        }
        await runStep("Installerer Ollama …", "brew install ollama")
        await start()
    }

    /// Oppdaterer selve Ollama (bare når den er installert med Homebrew).
    func upgrade() async {
        guard binaryPath?.hasPrefix("/Applications") == false, hasBrew else {
            NSWorkspace.shared.open(URL(string: "https://ollama.com/download/mac")!)
            return
        }
        await runStep("Oppdaterer Ollama …", "brew upgrade ollama")
        // Start serveren på nytt med den nye versjonen.
        _ = try? await ClaudeAdvisor.runShell("pkill -f 'ollama serve'", env: [:], cwd: nil, timeout: 10)
        try? await Task.sleep(for: .seconds(1))
        await start()
    }

    func start() async {
        busy = "Starter Ollama …"; error = nil
        defer { busy = nil }
        if FileManager.default.fileExists(atPath: "/Applications/Ollama.app") {
            NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Ollama.app"))
        } else if let bin = binaryPath ?? Self.binaryCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            // Kjør i bakgrunnen, uavhengig av appen.
            _ = try? await ClaudeAdvisor.runShell("nohup '\(bin)' serve >/dev/null 2>&1 &", env: [:], cwd: nil, timeout: 10)
        }
        for _ in 0..<20 {
            if await Self.serverVersion() != nil { break }
            try? await Task.sleep(for: .milliseconds(500))
        }
        await refresh()
        if state == .notRunning { error = "Fikk ikke startet Ollama." }
    }

    /// Laster ned (eller oppdaterer) modellen via Ollama sitt API, med fremdrift.
    func pullModel() async {
        let model = self.model
        guard LocalVisionClassifier.isLocalModel(model) else { error = LocalVisionError.cloudModel(model).errorDescription; return }
        busy = "Laster ned \(model) …"; progress = 0; error = nil
        defer { busy = nil; progress = nil }
        var req = URLRequest(url: LocalVisionClassifier.endpoint.appendingPathComponent("api/pull"))
        req.httpMethod = "POST"
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["model": model, "stream": true])
        req.timeoutInterval = 3600
        do {
            let (bytes, _) = try await URLSession.shared.bytes(for: req)
            for try await line in bytes.lines {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
                if let e = obj["error"] as? String { error = e; break }
                if let total = (obj["total"] as? NSNumber)?.doubleValue, total > 0,
                   let done = (obj["completed"] as? NSNumber)?.doubleValue {
                    progress = done / total
                }
                if let s = obj["status"] as? String { busy = "\(model): \(s)" }
            }
        } catch {
            self.error = "Nedlastingen feilet: \(error.localizedDescription)"
        }
        await refresh()
    }

    private func runStep(_ title: String, _ command: String) async {
        busy = title; error = nil
        defer { busy = nil }
        do {
            let r = try await ClaudeAdvisor.runShell(command, env: [:], cwd: nil, timeout: 1800)
            if r.status != 0 { error = String((r.stderr.isEmpty ? r.stdout : r.stderr).suffix(300)) }
        } catch {
            self.error = error.localizedDescription
        }
        await refresh()
    }
}
