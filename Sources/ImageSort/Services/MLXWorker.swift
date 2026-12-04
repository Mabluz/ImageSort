import Foundation

/// Kjører en bildemodell med Apples MLX (mlx-vlm) i en egen Python-prosess som lever så lenge appen trenger den.
/// Alt skjer lokalt: bildene skrives som midlertidige filer og leses av prosessen.
actor MLXWorker {
    static let shared = MLXWorker()
    static let defaultModel = "mlx-community/Qwen3-VL-8B-Instruct-4bit"

    /// Mappen med Python-miljøet (opprettes av `MLXSetup`).
    static var baseDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ImageSort/mlx", isDirectory: true)
    }
    static var python: URL { baseDir.appendingPathComponent(".venv/bin/python") }
    static var scriptURL: URL { baseDir.appendingPathComponent("worker.py") }

    static var isInstalled: Bool { FileManager.default.isExecutableFile(atPath: python.path) }

    /// Modellen er lastet ned fra Hugging Face (ligger i den lokale cachen).
    static func isModelDownloaded(_ model: String) -> Bool {
        let snaps = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub/models--" + model.replacingOccurrences(of: "/", with: "--"))
            .appendingPathComponent("snapshots")
        for snap in (try? FileManager.default.contentsOfDirectory(at: snaps, includingPropertiesForKeys: nil)) ?? [] {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: snap.path)) ?? []
            let weights = files.filter { $0.hasSuffix(".safetensors") }
            // fileExists følger symlenken, så halvferdige nedlastinger teller ikke.
            if files.contains("config.json"), !weights.isEmpty,
               weights.allSatisfy({ FileManager.default.fileExists(atPath: snap.appendingPathComponent($0).path) }) {
                return true
            }
        }
        return false
    }

    static let workerSource = #"""
    import sys, os, json
    # Biblioteker kan skrive til stdout; bruk en egen kanal for svarene.
    out = os.fdopen(os.dup(1), "w")
    os.dup2(2, 1)
    from mlx_vlm import load, generate
    from mlx_vlm.prompt_utils import apply_chat_template
    model, processor = load(sys.argv[1])
    out.write(json.dumps({"ready": True}) + "\n"); out.flush()
    for line in sys.stdin:
        try:
            req = json.loads(line)
            prompt = apply_chat_template(processor, model.config, req["prompt"], num_images=len(req["images"]))
            res = generate(model, processor, prompt, req["images"], max_tokens=req.get("max_tokens", 200),
                           temperature=0.0, verbose=False)
            out.write(json.dumps({"text": getattr(res, "text", res)}) + "\n")
        except Exception as e:
            out.write(json.dumps({"error": str(e)}) + "\n")
        out.flush()
    """#

    private var process: Process?
    private var stdin: FileHandle?
    private var reader: LineReader?
    private var loadedModel: String?

    /// Sender én forespørsel og returnerer modellens tekst. Starter prosessen ved behov.
    func generate(model: String, prompt: String, imagePaths: [URL], maxTokens: Int = 200) async throws -> String {
        try await ensureRunning(model: model)
        let req: [String: Any] = ["prompt": prompt, "images": imagePaths.map(\.path), "max_tokens": maxTokens]
        var data = try JSONSerialization.data(withJSONObject: req)
        data.append(0x0A)
        try stdin?.write(contentsOf: data)
        guard let line = await reader?.nextLine(timeout: 300) else {
            stop()
            throw LocalVisionError.failed("MLX svarte ikke")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else {
            throw LocalVisionError.badResponse(String(line.prefix(200)))
        }
        if let e = obj["error"] as? String { throw LocalVisionError.failed(e) }
        return obj["text"] as? String ?? ""
    }

    func stop() {
        process?.terminate()
        process = nil; stdin = nil; reader = nil; loadedModel = nil
    }

    private func ensureRunning(model: String) async throws {
        if process?.isRunning == true, loadedModel == model { return }
        stop()
        guard Self.isInstalled else { throw LocalVisionError.failed("MLX er ikke installert. Installer det under Innstillinger.") }
        try Self.workerSource.write(to: Self.scriptURL, atomically: true, encoding: .utf8)
        let p = Process()
        p.executableURL = Self.python
        p.arguments = ["-I", Self.scriptURL.path, model]
        var env = ProcessInfo.processInfo.environment
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"
        // Bruk bare modeller som allerede er lastet ned; ingen nettverk under sortering.
        if Self.isModelDownloaded(model) { env["HF_HUB_OFFLINE"] = "1" }
        p.environment = env
        let inPipe = Pipe(), outPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        let reader = LineReader(outPipe.fileHandleForReading)
        try p.run()
        process = p; stdin = inPipe.fileHandleForWriting; self.reader = reader
        // Første linje er {"ready": true} når modellen er lastet (kan ta litt tid første gang).
        guard let first = await reader.nextLine(timeout: 1800), first.contains("ready") else {
            stop()
            throw LocalVisionError.failed("Fikk ikke startet MLX-modellen \(model).")
        }
        loadedModel = model
    }
}

/// Leser linjer fra en pipe uten å blokkere Swift-trådene.
final class LineReader: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private var lines: [String] = []
    private var waiters: [(id: UUID, cont: CheckedContinuation<String?, Never>)] = []
    private var closed = false

    init(_ handle: FileHandle) {
        handle.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil }
            self?.receive(chunk)
        }
    }

    private func receive(_ chunk: Data) {
        lock.lock()
        if chunk.isEmpty { closed = true } else { buffer.append(chunk) }
        while let nl = buffer.firstIndex(of: 0x0A) {
            lines.append(String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self))
            buffer.removeSubrange(buffer.startIndex...nl)
        }
        var ready: [(CheckedContinuation<String?, Never>, String?)] = []
        while !waiters.isEmpty, !lines.isEmpty || closed {
            ready.append((waiters.removeFirst().cont, lines.isEmpty ? nil : lines.removeFirst()))
        }
        lock.unlock()
        for (c, l) in ready { c.resume(returning: l) }
    }

    /// Neste linje, eller nil ved tidsavbrudd eller når prosessen er avsluttet.
    func nextLine(timeout: TimeInterval) async -> String? {
        let id = UUID()
        return await withCheckedContinuation { c in
            lock.lock()
            if !lines.isEmpty { let l = lines.removeFirst(); lock.unlock(); c.resume(returning: l); return }
            if closed { lock.unlock(); c.resume(returning: nil); return }
            waiters.append((id, c))
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.expire(id) }
        }
    }

    private func expire(_ id: UUID) {
        lock.lock()
        let i = waiters.firstIndex { $0.id == id }
        let c = i.map { waiters.remove(at: $0).cont }
        lock.unlock()
        c?.resume(returning: nil)
    }
}
