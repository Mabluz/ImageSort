import AppKit
import Observation

/// Styrer «Sorter dump»: finner løse filer, fjerner duplikater, spør den lokale modellen,
/// sorterer det den er sikker på og legger resten fram for brukeren.
@Observable @MainActor
final class DumpViewModel {
    enum Phase: Equatable {
        case idle
        case preparing
        case classifying(done: Int, total: Int)
        case finished
    }

    var root: URL? {
        didSet { UserDefaults.standard.set(root?.path, forKey: Settings.dumpFolderKey) }
    }
    var phase: Phase = .idle
    var items: [DumpItem] = []
    var duplicates: [(file: String, sortedAs: String)] = []
    var errorMessage: String?
    var focusedID: URL?
    private var undoStack: [[DumpUndoStep]] = []
    private var task: Task<Void, Never>?

    init() {
        if let p = UserDefaults.standard.string(forKey: Settings.dumpFolderKey) {
            root = URL(fileURLWithPath: p, isDirectory: true)
        }
    }

    var children: [Child] { Settings.children }
    var model: String { UserDefaults.standard.string(forKey: Settings.localModelKey) ?? LocalVisionClassifier.defaultModel }

    var needsYou: [DumpItem] { items.filter { if case .needsYou = $0.status { return true }; return false } }
    var sorted: [DumpItem] { items.filter { if case .sorted = $0.status { return true }; return false } }
    var failed: [DumpItem] { items.filter { if case .failed = $0.status { return true }; return false } }
    var canUndo: Bool { !undoStack.isEmpty && !isRunning }
    var isRunning: Bool {
        switch phase { case .preparing, .classifying: return true; default: return false }
    }

    /// Antall filer per målmappe (for oppsummeringen).
    var summary: [(folder: String, count: Int)] {
        var counts: [String: Int] = [:]
        for item in sorted { if case .sorted(let folders) = item.status { for f in folders { counts[f, default: 0] += 1 } } }
        return counts.map { ($0.key, $0.value) }.sorted { $0.folder < $1.folder }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Velg dump-mappe"
        panel.directoryURL = root
        if panel.runModal() == .OK, let url = panel.url { root = url }
    }

    func cancel() {
        task?.cancel()
    }

    func start() {
        guard let root, !isRunning else { return }
        errorMessage = nil
        duplicates = []
        items = []
        phase = .preparing
        task = Task { await run(root) }
    }

    private func run(_ root: URL) async {
        let children = self.children, model = self.model
        // 1. Modellen må være klar.
        guard LocalVisionClassifier.isLocalModel(model) else {
            fail(LocalVisionError.cloudModel(model).errorDescription); return
        }
        guard !children.isEmpty else {
            fail("Legg inn barna (navn og fødselsdato) under Innstillinger først."); return
        }
        if LocalVisionClassifier.usesMLX(model) {
            guard MLXWorker.isInstalled, MLXWorker.isModelDownloaded(model) else {
                fail("Den lokale AI-en (MLX) er ikke satt opp ennå. Gjør det under Innstillinger → Lokal AI."); return
            }
        } else {
            guard let installed = await LocalVisionClassifier.installedModels() else {
                fail(LocalVisionError.notRunning.errorDescription); return
            }
            guard installed.contains(where: { OllamaManager.sameModel($0, model) }) else {
                fail(LocalVisionError.modelMissing(model).errorDescription); return
            }
        }

        // 2. Løse filer og duplikater (tung disk-I/O utenfor hovedtråden).
        let prepared = await Task.detached(priority: .userInitiated) { () -> ([DumpItem], [(URL, URL)]) in
            let loose = DumpSorter.looseFiles(in: root)
            let index = DumpSorter.sortedIndex(in: root)
            var rest: [DumpItem] = [], dups: [(URL, URL)] = []
            for url in loose {
                if let match = DumpSorter.duplicate(of: url, index: index) { dups.append((url, match)); continue }
                rest.append(DumpItem(url: url, isVideo: DumpSorter.videoExts.contains(url.pathExtension.lowercased()),
                                     date: DumpSorter.captureDate(url)))
            }
            let guess = DumpSorter.guessMonth(from: rest.compactMap(\.date))
            for i in rest.indices where rest[i].date == nil { rest[i].guessedMonth = guess }
            return (rest, dups)
        }.value

        var undo: [DumpUndoStep] = []
        for (dup, match) in prepared.1 {
            let photo = Photo(url: dup, captureDate: Date(), fileSize: DumpSorter.fileSize(dup), modificationDate: Date())
            if let t = TrashService.trash([photo]).done.first {
                undo.append(.trashed(t))
                duplicates.append((dup.lastPathComponent, String(match.path.dropFirst(root.path.count + 1))))
            }
        }
        items = prepared.0
        focusedID = items.first?.id

        // 3. Spør modellen om én fil om gangen, og sorter det den er sikker på med en gang.
        let total = items.count
        phase = .classifying(done: 0, total: total)
        for i in items.indices {
            if Task.isCancelled { break }
            let item = items[i]
            do {
                let images: [CGImage]
                if item.isVideo {
                    images = await DumpSorter.videoFrames(item.url, maxPixel: 2048)
                } else {
                    images = await Task.detached { ImageLoader.cgImage(url: item.url, maxPixel: 2048).map { [$0] } ?? [] }.value
                }
                guard !images.isEmpty else {
                    items[i].status = .needsYou("Kunne ikke lese filen"); phase = .classifying(done: i + 1, total: total); continue
                }
                let v = try await LocalVisionClassifier.classifyCombined(images: images, date: item.date ?? item.guessedMonth,
                                                                         children: children, model: model)
                items[i].verdict = v
                if !v.confident {
                    items[i].status = .needsYou("Usikker" + (v.note.isEmpty ? "" : ": \(v.note)"))
                } else if item.date == nil {
                    items[i].status = .needsYou("Ukjent dato – gjettet \(monthText(item.guessedMonth))")
                } else {
                    undo += sortItem(at: i, root: root)
                }
            } catch {
                items[i].status = .needsYou(error.localizedDescription)
                if error is URLError || (error as? LocalVisionError).map({ if case .notRunning = $0 { true } else { false } }) == true {
                    errorMessage = error.localizedDescription
                    break
                }
            }
            phase = .classifying(done: i + 1, total: total)
        }
        if !undo.isEmpty { undoStack.append(undo) }
        phase = .finished
        focusedID = needsYou.first?.id
    }

    private func fail(_ message: String?) {
        errorMessage = message
        phase = .idle
    }

    func monthText(_ d: Date?) -> String {
        guard let d else { return "?" }
        let f = DateFormatter()
        f.locale = Locale(identifier: "nb_NO")
        f.dateFormat = "LLLL yyyy"
        return f.string(from: d)
    }

    /// Flytter/kopierer én fil etter reglene. Returnerer angre-stegene.
    private func sortItem(at i: Int, root: URL) -> [DumpUndoStep] {
        let item = items[i]
        guard let who = item.who else { return [] }
        guard let targets = DumpSorter.targets(for: item, who: who, root: root, children: children) else {
            items[i].status = .needsYou("Mangler dato"); return []
        }
        do {
            let steps = try DumpSorter.execute(targets, source: item.url)
            items[i].status = .sorted(targets.map { String($0.1.deletingLastPathComponent().path.dropFirst(root.path.count + 1)) })
            return steps
        } catch {
            items[i].status = .needsYou(error.localizedDescription)
            return []
        }
    }

    // MARK: - «Trenger deg»

    /// Setter hvem som er på bildet. Med `advance` (tastatur) flyttes markeringen til neste bilde
    /// som ikke er bestemt; med mus blir markeringen stående på bildet du klikket på.
    func set(_ who: Who?, for id: URL, advance: Bool = false) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].manual = who
        focusedID = id
        guard advance, who != nil else { return }
        let open = needsYou
        if let pos = open.firstIndex(where: { $0.id == id }) {
            focusedID = open[(pos + 1)...].first(where: { $0.manual == nil })?.id
                ?? open[(pos + 1)...].first?.id ?? id
        }
    }

    func setFocused(_ who: Who?, advance: Bool = true) {
        if let id = focusedID ?? needsYou.first?.id { set(who, for: id, advance: advance) }
    }

    func moveFocus(_ delta: Int) {
        let list = needsYou
        guard !list.isEmpty else { return }
        guard let pos = list.firstIndex(where: { $0.id == focusedID }) else { focusedID = list.first?.id; return }
        focusedID = list[max(0, min(list.count - 1, pos + delta))].id
    }

    /// Sorterer alle i «Trenger deg» som har fått et valg.
    func sortDecided() {
        guard let root else { return }
        var undo: [DumpUndoStep] = []
        for i in items.indices {
            guard case .needsYou = items[i].status, items[i].who != nil, items[i].manual != nil || items[i].date != nil else { continue }
            undo += sortItem(at: i, root: root)
        }
        if !undo.isEmpty { undoStack.append(undo) }
        focusedID = needsYou.first?.id
    }

    var decidedCount: Int { needsYou.filter { $0.manual != nil }.count }

    func undo() {
        guard let steps = undoStack.popLast(), let root else { return }
        let problems = DumpSorter.undo(steps)
        if !problems.isEmpty { errorMessage = "Noe kunne ikke angres:\n" + problems.joined(separator: "\n") }
        // Filer som er tilbake i roten, skal vurderes på nytt.
        let restored = Set(steps.compactMap { if case .moved(let from, _) = $0 { return from }; return nil })
        for i in items.indices where restored.contains(items[i].url) {
            items[i].status = .needsYou("Angret")
        }
        let trashedBack = Set(steps.compactMap { if case .trashed(let t) = $0 { return t.original.lastPathComponent }; return nil })
        duplicates.removeAll { trashedBack.contains($0.file) }
        _ = root
    }
}
