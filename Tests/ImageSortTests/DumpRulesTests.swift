import Testing
import Foundation
@testable import ImageSort

@Suite struct DumpRulesTests {
    func d(_ y: Int, _ m: Int, _ day: Int) -> Date {
        DumpRules.calendar.date(from: DateComponents(year: y, month: m, day: day, hour: 14))!
    }
    /// Oppdiktede barn (ekte navn og fødselsdatoer lagres bare lokalt i appens innstillinger).
    var kids: [Child] {
        [Child(name: "Lille", birthDate: d(2023, 3, 10)), Child(name: "Stor", birthDate: d(2018, 6, 20))]
    }

    @Test func ageCountsBirthdays() {
        let lille = kids[0].birthDate, stor = kids[1].birthDate
        #expect(DumpRules.age(born: stor, on: d(2023, 6, 2)) == 4)
        #expect(DumpRules.age(born: stor, on: d(2023, 6, 19)) == 4)
        #expect(DumpRules.age(born: stor, on: d(2023, 6, 20)) == 5)
        #expect(DumpRules.age(born: lille, on: d(2024, 3, 10)) == 1)
        #expect(DumpRules.age(born: lille, on: d(2024, 3, 9)) == 0)
        #expect(DumpRules.ageText(born: lille, on: d(2024, 5, 15)) == "1 år og 2 måneder")
    }

    @Test func monthFolders() {
        #expect(DumpRules.monthFolder(d(2025, 8, 16)) == "08-august")
        #expect(DumpRules.monthFolder(d(2025, 12, 1)) == "12-desember")
    }

    @Test func singleChildMoves() {
        let ops = DumpRules.operations(who: .child("Stor"), date: d(2023, 6, 16), guessedMonth: nil, children: kids)
        #expect(ops == [.init(kind: .move, folder: "Stor/4år/06-juni")])
    }

    @Test func bothCopiesThenMovesToShared() {
        let ops = DumpRules.operations(who: .both, date: d(2023, 6, 20), guessedMonth: nil, children: kids)
        #expect(ops == [
            .init(kind: .copy, folder: "Lille/0år/06-juni"),
            .init(kind: .copy, folder: "Stor/5år/06-juni"),
            .init(kind: .move, folder: "Felles/2023/06-juni"),
        ])
    }

    @Test func otherAndUnknownDate() {
        #expect(DumpRules.operations(who: .other, date: d(2025, 9, 3), guessedMonth: nil, children: kids)
                == [.init(kind: .move, folder: "Annet/2025/09-september")])
        #expect(DumpRules.operations(who: .child("Lille"), date: nil, guessedMonth: d(2025, 8, 1), children: kids)
                == [.init(kind: .move, folder: "Lille/ukjent-dato/2025-08-august")])
        #expect(DumpRules.operations(who: .both, date: nil, guessedMonth: d(2025, 8, 1), children: kids)?.last
                == .init(kind: .move, folder: "Felles/ukjent-dato/2025-08-august"))
        #expect(DumpRules.operations(who: .other, date: nil, guessedMonth: nil, children: kids) == nil)
    }

    @Test func parsesModelAnswer() throws {
        let v = try LocalVisionClassifier.parse(#"{"Lille": true, "Stor": false, "sikker": true, "notat": "lite barn"}"#, children: kids)
        #expect(v == VisionVerdict(who: .child("Lille"), confident: true, note: "lite barn"))
        #expect(try LocalVisionClassifier.parse(#"{"Lille": true, "Stor": true, "sikker": false}"#, children: kids).who == .both)
        #expect(try LocalVisionClassifier.parse(#"x {"Lille": false, "Stor": false, "sikker": true} y"#, children: kids).who == .other)
        #expect(throws: LocalVisionError.self) { try LocalVisionClassifier.parse("nei", children: kids) }
    }

    @Test func matchesEstimatedAges() {
        let date = d(2023, 6, 25)   // Lille 0,3 år, Stor 5 år
        #expect(LocalVisionClassifier.matchAges([0.5], date: date, children: kids).who == .child("Lille"))
        #expect(LocalVisionClassifier.matchAges([5.5, 35], date: date, children: kids).who == .child("Stor"))
        #expect(LocalVisionClassifier.matchAges([0.8, 6], date: date, children: kids).who == .both)
        // Stor anslått for ung, men klart eldre enn Lille → begge.
        #expect(LocalVisionClassifier.matchAges([3.5, 6.5], date: date, children: kids).who == .both)
        // Samme barn anslått litt ulikt to ganger → fortsatt ett barn.
        #expect(LocalVisionClassifier.matchAges([0.5, 0.8], date: date, children: kids).who == .child("Lille"))
        #expect(LocalVisionClassifier.matchAges([], date: date, children: kids).who == .other)
    }

    @Test func refusesCloudModels() {
        #expect(LocalVisionClassifier.isLocalModel("qwen2.5vl:7b"))
        #expect(!LocalVisionClassifier.isLocalModel("qwen3-next:80b-cloud"))
        #expect(!LocalVisionClassifier.isLocalModel("gpt-oss:cloud"))
    }
}

@Suite struct DumpSorterFileTests {
    func tempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("dump-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Stor/4år/06-juni"), withIntermediateDirectories: true)
        return root
    }

    @Test func findsLooseFilesAndByteDuplicates() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("A".utf8).write(to: root.appendingPathComponent("Stor/4år/06-juni/gammel.jpg"))
        try Data("A".utf8).write(to: root.appendingPathComponent("20230616_120000.jpg"))   // duplikat
        try Data("B".utf8).write(to: root.appendingPathComponent("20230617_120000.jpg"))   // ny
        try Data("x".utf8).write(to: root.appendingPathComponent("notat.txt"))             // ikke media
        let loose = DumpSorter.looseFiles(in: root)
        #expect(loose.map(\.lastPathComponent) == ["20230616_120000.jpg", "20230617_120000.jpg"])
        let index = DumpSorter.sortedIndex(in: root)
        #expect(DumpSorter.duplicate(of: loose[0], index: index)?.lastPathComponent == "gammel.jpg")
        #expect(DumpSorter.duplicate(of: loose[1], index: index) == nil)
        #expect(DumpSorter.captureDate(loose[1]) != nil)
    }

    @Test func executeNeverOverwritesAndUndoRestores() throws {
        let root = try tempRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("bilde.jpg")
        try Data("ny".utf8).write(to: src)
        let a = root.appendingPathComponent("Lille/0år/06-juni/bilde.jpg")
        let b = root.appendingPathComponent("Felles/2023/06-juni/bilde.jpg")
        let steps = try DumpSorter.execute([(.copy, a), (.move, b)], source: src)
        #expect(FileManager.default.fileExists(atPath: a.path))
        #expect(FileManager.default.fileExists(atPath: b.path))
        #expect(!FileManager.default.fileExists(atPath: src.path))

        // Konflikt: samme navn finnes allerede → ingenting skjer.
        try Data("ny2".utf8).write(to: src)
        #expect(throws: DumpSorterError.self) { try DumpSorter.execute([(.move, b)], source: src) }
        #expect(try Data(contentsOf: b) == Data("ny".utf8))
        try FileManager.default.removeItem(at: src)

        #expect(DumpSorter.undo(steps).isEmpty)
        #expect(try Data(contentsOf: src) == Data("ny".utf8))
        #expect(!FileManager.default.fileExists(atPath: a.path))
        #expect(!FileManager.default.fileExists(atPath: b.path))
    }

    @Test func guessesMedianMonth() {
        let c = DumpRules.calendar
        let dates = [c.date(from: DateComponents(year: 2025, month: 7, day: 30))!,
                     c.date(from: DateComponents(year: 2025, month: 8, day: 2))!,
                     c.date(from: DateComponents(year: 2025, month: 8, day: 20))!]
        let g = DumpSorter.guessMonth(from: dates)!
        #expect(c.component(.month, from: g) == 8)
        #expect(DumpSorter.guessMonth(from: []) == nil)
    }
}

@Suite struct DumpChoiceTests {
    @MainActor func model() -> DumpViewModel {
        let m = DumpViewModel()
        m.items = (1...3).map {
            var i = DumpItem(url: URL(fileURLWithPath: "/tmp/\($0).jpg"), isVideo: false, date: Date())
            i.status = .needsYou("Usikker"); return i
        }
        return m
    }

    @Test @MainActor func mouseChoiceStaysOnClickedImage() {
        let m = model()
        m.focusedID = m.items[0].id
        m.set(.other, for: m.items[1].id)            // klikk på knapp under bilde 2
        #expect(m.items[1].manual == .other)
        #expect(m.items[0].manual == nil)
        #expect(m.focusedID == m.items[1].id)
    }

    @Test @MainActor func keyboardChoiceAdvancesToNextUndecided() {
        let m = model()
        m.focusedID = m.items[0].id
        m.setFocused(.both)
        #expect(m.items[0].manual == .both)
        #expect(m.focusedID == m.items[1].id)
        m.setFocused(nil, advance: false)            // ⌫ fjerner valget på bilde 2
        #expect(m.items[1].manual == nil)
        #expect(m.focusedID == m.items[1].id)
        #expect(m.decidedCount == 1)
    }
}
