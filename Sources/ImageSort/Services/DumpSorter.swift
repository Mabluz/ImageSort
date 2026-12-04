import Foundation
import AVFoundation
import CoreGraphics

/// En løs fil i roten av dump-mappen.
struct DumpItem: Identifiable, Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case waiting
        case needsYou(String)
        case sorted([String])
        case failed(String)
    }

    var url: URL
    var isVideo: Bool
    var date: Date?
    var guessedMonth: Date?
    var verdict: VisionVerdict?
    /// Brukerens eget valg (T/H/B/A) overstyrer modellen.
    var manual: Who?
    var status: Status = .waiting

    var id: URL { url }
    var fileName: String { url.lastPathComponent }
    var who: Who? { manual ?? verdict?.who }
}

/// Én utført filoperasjon, for angre.
enum DumpUndoStep: Sendable {
    /// Original flyttet fra `from` til `to`.
    case moved(from: URL, to: URL)
    /// Kopi laget på `at` (angres ved å legge kopien i Papirkurven).
    case copied(at: URL)
    /// Duplikat lagt i Papirkurven.
    case trashed(TrashedItem)
}

enum DumpSorterError: LocalizedError {
    case exists(String)
    var errorDescription: String? {
        switch self { case .exists(let p): return "Finnes allerede: \(p)" }
    }
}

/// Filoperasjonene for «Sorter dump». Rører bare løse filer i roten, overskriver aldri og sletter aldri for godt.
enum DumpSorter {
    static let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif"]
    static let videoExts: Set<String> = ["mp4", "mov", "m4v"]

    static func isMedia(_ url: URL) -> Bool {
        let e = url.pathExtension.lowercased()
        return imageExts.contains(e) || videoExts.contains(e)
    }

    /// Løse mediefiler rett i roten (ikke undermapper).
    static func looseFiles(in root: URL) -> [URL] {
        let list = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                                 options: [.skipsHiddenFiles])) ?? []
        return list.filter { url in
            isMedia(url) && ((try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Alle filer som allerede er sortert (i undermappene), gruppert på størrelse.
    static func sortedIndex(in root: URL) -> [Int64: [URL]] {
        var index: [Int64: [URL]] = [:]
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        let subdirs = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                                     options: [.skipsHiddenFiles])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        for dir in subdirs {
            let e = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
            while let url = e?.nextObject() as? URL {
                guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true, let size = v.fileSize else { continue }
                index[Int64(size), default: []].append(url)
            }
        }
        return index
    }

    static func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
    }

    /// Sortert fil som er byte for byte lik `url`, om noen.
    static func duplicate(of url: URL, index: [Int64: [URL]]) -> URL? {
        let size = fileSize(url)
        return index[size]?.first { FileManager.default.contentsEqual(atPath: url.path, andPath: $0.path) }
    }

    /// Opptaksdato: filnavn (telefonbilder/video) først, ellers EXIF. Filsystemdatoer brukes aldri (Dropbox endrer dem).
    static func captureDate(_ url: URL) -> Date? {
        if let d = FolderScanner.dateFromFileName(url.lastPathComponent) { return d }
        if imageExts.contains(url.pathExtension.lowercased()) { return FolderScanner.captureDate(of: url) }
        return nil
    }

    /// Gjettet måned for filer uten dato: medianen av de daterte filene i samme opplasting.
    static func guessMonth(from dates: [Date]) -> Date? {
        guard !dates.isEmpty else { return nil }
        let median = dates.sorted()[dates.count / 2]
        let c = DumpRules.calendar.dateComponents([.year, .month], from: median)
        return DumpRules.calendar.date(from: DateComponents(year: c.year, month: c.month, day: 1, hour: 12))
    }

    /// To enkeltbilder fra en video (ca. 1 s og 4 s inn), som i skill-et.
    static func videoFrames(_ url: URL, maxPixel: Int = LocalVisionClassifier.maxPixel) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        let times = [1.0, 4.0].map { min($0, max(0, duration - 0.1)) }
        var frames: [CGImage] = []
        for t in Set(times).sorted() {
            if let (img, _) = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) { frames.append(img) }
        }
        return frames
    }

    /// Absolutte mål for en fil, eller nil hvis dato/gjetning mangler.
    static func targets(for item: DumpItem, who: Who, root: URL, children: [Child]) -> [(DumpRules.Operation.Kind, URL)]? {
        guard let ops = DumpRules.operations(who: who, date: item.date, guessedMonth: item.guessedMonth, children: children) else { return nil }
        return ops.map { ($0.kind, root.appendingPathComponent($0.folder, isDirectory: true).appendingPathComponent(item.fileName)) }
    }

    /// Utfører kopier og til slutt flytting. Ruller tilbake hvis noe feiler underveis. Overskriver aldri.
    static func execute(_ targets: [(DumpRules.Operation.Kind, URL)], source: URL) throws -> [DumpUndoStep] {
        let fm = FileManager.default
        if let existing = targets.first(where: { fm.fileExists(atPath: $0.1.path) }) {
            throw DumpSorterError.exists(existing.1.deletingLastPathComponent().lastPathComponent + "/" + existing.1.lastPathComponent)
        }
        var steps: [DumpUndoStep] = []
        do {
            for (kind, dest) in targets {
                try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                switch kind {
                case .copy:
                    try fm.copyItem(at: source, to: dest)
                    steps.append(.copied(at: dest))
                case .move:
                    try fm.moveItem(at: source, to: dest)
                    steps.append(.moved(from: source, to: dest))
                }
            }
        } catch {
            undo(steps)
            throw error
        }
        return steps
    }

    /// Angrer i omvendt rekkefølge. Kopier legges i Papirkurven, aldri slettet for godt.
    @discardableResult
    static func undo(_ steps: [DumpUndoStep]) -> [String] {
        var problems: [String] = []
        for step in steps.reversed() {
            do {
                switch step {
                case .moved(let from, let to):
                    guard !FileManager.default.fileExists(atPath: from.path) else {
                        problems.append(from.lastPathComponent + " finnes allerede i dump"); continue
                    }
                    try FileManager.default.moveItem(at: to, to: from)
                case .copied(let at):
                    try FileManager.default.trashItem(at: at, resultingItemURL: nil)
                case .trashed(let item):
                    if TrashService.restore([item]).isEmpty { problems.append(item.original.lastPathComponent) }
                }
            } catch {
                problems.append(error.localizedDescription)
            }
        }
        return problems
    }
}
