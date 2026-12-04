import Testing
import Foundation
@testable import ImageSort

@Suite struct DumpRulesTests {
    let kids = Settings.defaultChildren
    func d(_ y: Int, _ m: Int, _ day: Int) -> Date {
        DumpRules.calendar.date(from: DateComponents(year: y, month: m, day: day, hour: 14))!
    }

    @Test func ageCountsBirthdays() {
        let haakon = kids[1].birthDate, thomas = kids[0].birthDate
        #expect(DumpRules.age(born: haakon, on: d(2025, 8, 2)) == 5)
        #expect(DumpRules.age(born: haakon, on: d(2025, 8, 18)) == 5)
        #expect(DumpRules.age(born: haakon, on: d(2025, 8, 19)) == 6)
        #expect(DumpRules.age(born: thomas, on: d(2025, 8, 1)) == 1)
        #expect(DumpRules.age(born: thomas, on: d(2025, 7, 31)) == 0)
        #expect(DumpRules.ageText(born: thomas, on: d(2025, 10, 5)) == "1 år og 2 måneder")
    }

    @Test func monthFolders() {
        #expect(DumpRules.monthFolder(d(2025, 8, 16)) == "08-august")
        #expect(DumpRules.monthFolder(d(2025, 12, 1)) == "12-desember")
    }

    @Test func singleChildMoves() {
        let ops = DumpRules.operations(who: .child("Håkon"), date: d(2025, 8, 16), guessedMonth: nil, children: kids)
        #expect(ops == [.init(kind: .move, folder: "Håkon/5år/08-august")])
    }

    @Test func bothCopiesThenMovesToShared() {
        let ops = DumpRules.operations(who: .both, date: d(2025, 8, 20), guessedMonth: nil, children: kids)
        #expect(ops == [
            .init(kind: .copy, folder: "Thomas/1år/08-august"),
            .init(kind: .copy, folder: "Håkon/6år/08-august"),
            .init(kind: .move, folder: "Felles/2025/08-august"),
        ])
    }

    @Test func otherAndUnknownDate() {
        #expect(DumpRules.operations(who: .other, date: d(2025, 9, 3), guessedMonth: nil, children: kids)
                == [.init(kind: .move, folder: "Annet/2025/09-september")])
        #expect(DumpRules.operations(who: .child("Thomas"), date: nil, guessedMonth: d(2025, 8, 1), children: kids)
                == [.init(kind: .move, folder: "Thomas/ukjent-dato/2025-08-august")])
        #expect(DumpRules.operations(who: .both, date: nil, guessedMonth: d(2025, 8, 1), children: kids)?.last
                == .init(kind: .move, folder: "Felles/ukjent-dato/2025-08-august"))
        #expect(DumpRules.operations(who: .other, date: nil, guessedMonth: nil, children: kids) == nil)
    }

    @Test func parsesModelAnswer() throws {
        let v = try LocalVisionClassifier.parse(#"{"Thomas": true, "Håkon": false, "sikker": true, "notat": "lite barn"}"#, children: kids)
        #expect(v == VisionVerdict(who: .child("Thomas"), confident: true, note: "lite barn"))
        #expect(try LocalVisionClassifier.parse(#"{"Thomas": true, "Håkon": true, "sikker": false}"#, children: kids).who == .both)
        #expect(try LocalVisionClassifier.parse(#"x {"Thomas": false, "Håkon": false, "sikker": true} y"#, children: kids).who == .other)
        #expect(throws: LocalVisionError.self) { try LocalVisionClassifier.parse("nei", children: kids) }
    }

    @Test func refusesCloudModels() {
        #expect(LocalVisionClassifier.isLocalModel("qwen2.5vl:7b"))
        #expect(!LocalVisionClassifier.isLocalModel("qwen3-next:80b-cloud"))
        #expect(!LocalVisionClassifier.isLocalModel("gpt-oss:cloud"))
    }
}
