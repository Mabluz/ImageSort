import AppKit
import Observation

/// Setter opp og viser status for den lokale bildemodellen som kjøres med Apples MLX.
@Observable @MainActor
final class MLXManager {
    static let shared = MLXManager()

    enum State: Equatable { case checking, notInstalled, modelMissing, ready }

    var state: State = .checking
    var busy: String?
    var progress: Double?
    var error: String?

    /// Omtrentlig størrelse på standardmodellen, for fremdriftsvisning.
    static let approxModelBytes: Double = 5.4e9

    func refresh(model: String) {
        if !MLXWorker.isInstalled { state = .notInstalled }
        else if !MLXWorker.isModelDownloaded(model) { state = .modelMissing }
        else { state = .ready }
    }

    static var uvPath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/uv", "/opt/homebrew/bin/uv", "/usr/local/bin/uv"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Lager et eget Python-miljø med mlx-vlm (ca. 1,5 GB). Bruker `uv`, og installerer det ved behov.
    func install(model: String) async {
        busy = "Installerer MLX …"; progress = nil; error = nil
        defer { busy = nil }
        let dir = MLXWorker.baseDir.path
        try? FileManager.default.createDirectory(at: MLXWorker.baseDir, withIntermediateDirectories: true)
        var uv = Self.uvPath
        if uv == nil {
            busy = "Installerer uv (Python-verktøy) …"
            _ = try? await ClaudeAdvisor.runShell("curl -LsSf https://astral.sh/uv/install.sh | sh", env: [:], cwd: nil, timeout: 600)
            uv = Self.uvPath
        }
        guard let uv else { error = "Fant ikke uv. Installer det med «brew install uv» og prøv igjen."; return }
        busy = "Installerer MLX (kan ta noen minutter) …"
        let cmd = "'\(uv)' venv --python 3.12 '\(dir)/.venv' && '\(uv)' pip install --python '\(dir)/.venv/bin/python' mlx-vlm torch torchvision"
        do {
            let r = try await ClaudeAdvisor.runShell(cmd, env: [:], cwd: nil, timeout: 1800)
            if r.status != 0 { error = String((r.stderr.isEmpty ? r.stdout : r.stderr).suffix(400)) }
        } catch { self.error = error.localizedDescription }
        refresh(model: model)
        if state == .modelMissing { await downloadModel(model) }
    }

    /// Laster ned modellen fra Hugging Face (én gang). Fremdriften anslås fra størrelsen på cachen.
    func downloadModel(_ model: String) async {
        guard MLXWorker.isInstalled else { return }
        busy = "Laster ned \(model) …"; progress = 0; error = nil
        defer { busy = nil; progress = nil }
        let hub = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
        let start = Self.directorySize(hub)
        let poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let done = Double(Self.directorySize(hub) - start)
                self?.progress = min(0.99, done / Self.approxModelBytes)
            }
        }
        defer { poll.cancel() }
        let py = MLXWorker.python.path
        let cmd = "'\(py)' -I -c 'import sys; from huggingface_hub import snapshot_download; snapshot_download(sys.argv[1])' '\(model)'"
        do {
            let r = try await ClaudeAdvisor.runShell(cmd, env: ["HF_HUB_DISABLE_TELEMETRY": "1"], cwd: nil, timeout: 7200)
            if r.status != 0 { error = String(r.stderr.suffix(400)) }
        } catch { self.error = error.localizedDescription }
        refresh(model: model)
    }

    nonisolated static func directorySize(_ url: URL) -> Int64 {
        var total: Int64 = 0
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileAllocatedSizeKey, .isRegularFileKey])
        while let f = e?.nextObject() as? URL {
            if let v = try? f.resourceValues(forKeys: [.fileAllocatedSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                total += Int64(v.fileAllocatedSize ?? 0)
            }
        }
        return total
    }
}
