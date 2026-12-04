import Foundation

/// Et barn som bilder sorteres etter.
struct Child: Codable, Equatable, Hashable, Sendable, Identifiable {
    var id = UUID()
    var name: String
    var birthDate: Date
}

/// Hvem som er på et bilde (samme kategorier som `dump/CLAUDE.md`).
enum Who: Equatable, Hashable, Sendable {
    case child(String)
    case both
    case other

    var label: String {
        switch self {
        case .child(let n): return n
        case .both: return "Begge"
        case .other: return "Annet"
        }
    }
}

/// Reglene for mappestrukturen i dump (Swift-port av `sorter.py`).
enum DumpRules {
    static let months = ["januar", "februar", "mars", "april", "mai", "juni", "juli", "august",
                         "september", "oktober", "november", "desember"]

    static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }

    /// Fylte år på dagen `date`.
    static func age(born: Date, on date: Date) -> Int {
        let c = calendar
        let b = c.dateComponents([.year, .month, .day], from: born)
        let d = c.dateComponents([.year, .month, .day], from: date)
        var years = d.year! - b.year!
        if (d.month!, d.day!) < (b.month!, b.day!) { years -= 1 }
        return years
    }

    /// Alder i måneder (til prompten: «1 år og 2 måneder»).
    static func ageMonths(born: Date, on date: Date) -> Int {
        max(0, calendar.dateComponents([.month], from: born, to: date).month ?? 0)
    }

    static func ageText(born: Date, on date: Date) -> String {
        let m = ageMonths(born: born, on: date)
        if m < 12 { return "\(m) måneder" }
        let y = m / 12, r = m % 12
        return r == 0 ? "\(y) år" : "\(y) år og \(r) måneder"
    }

    static func monthFolder(_ date: Date) -> String {
        let m = calendar.component(.month, from: date)
        return String(format: "%02d-%@", m, months[m - 1])
    }

    struct Operation: Equatable, Sendable {
        enum Kind: Equatable, Sendable { case move, copy }
        var kind: Kind
        /// Relativ målmappe under dump, f.eks. `Ola/1år/08-august`.
        var folder: String
    }

    /// Hvilke flyttinger/kopier en fil skal gjennom. Originalen flyttes alltid sist.
    /// `date` er opptaksdato; er den nil brukes `guessedMonth` og `ukjent-dato`.
    static func operations(who: Who, date: Date?, guessedMonth: Date?, children: [Child]) -> [Operation]? {
        func childFolder(_ name: String) -> String? {
            if let date {
                guard let c = children.first(where: { $0.name == name }) else { return nil }
                return "\(name)/\(age(born: c.birthDate, on: date))år/\(monthFolder(date))"
            }
            guard let g = guessedMonth else { return nil }
            return "\(name)/\(unknownSub(g))"
        }
        func shared(_ top: String) -> String? {
            if let date { return "\(top)/\(calendar.component(.year, from: date))/\(monthFolder(date))" }
            guard let g = guessedMonth else { return nil }
            return "\(top)/\(unknownSub(g))"
        }
        switch who {
        case .child(let name):
            return childFolder(name).map { [Operation(kind: .move, folder: $0)] }
        case .both:
            var ops: [Operation] = []
            for c in children {
                guard let f = childFolder(c.name) else { return nil }
                ops.append(Operation(kind: .copy, folder: f))
            }
            guard let f = shared("Felles") else { return nil }
            return ops + [Operation(kind: .move, folder: f)]
        case .other:
            return shared("Annet").map { [Operation(kind: .move, folder: $0)] }
        }
    }

    static func unknownSub(_ guess: Date) -> String {
        "ukjent-dato/\(calendar.component(.year, from: guess))-\(monthFolder(guess))"
    }
}
