import SwiftUI

/// Eget vindu for «Sorter dump».
struct DumpView: View {
    @Environment(DumpViewModel.self) private var dump
    @State private var ollama = OllamaManager.shared
    @State private var mlx = MLXManager.shared
    @AppStorage(Settings.localModelKey) private var model = LocalVisionClassifier.defaultModel

    private var aiState: (ready: Bool, checking: Bool) {
        if LocalVisionClassifier.usesMLX(model) { return (mlx.state == .ready, mlx.state == .checking) }
        return (ollama.state == .ready, ollama.state == .checking)
    }
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .frame(minWidth: 760, minHeight: 520)
        .onGeometryChange(for: Int.self) { max(1, Int(($0.size.width - 32 + 12) / (220 + 12))) } action: { columnsGuess = $0 }
        .background(Color(nsColor: .windowBackgroundColor))
        .focusable()
        .focusEffectDisabled()
        .focused($focused)
        .onAppear { focused = true }
        .onKeyPress(phases: .down) { press in handleKey(press) }
        .task {
            if LocalVisionClassifier.usesMLX(model) { mlx.refresh(model: model) } else { await ollama.refresh() }
        }
        .alert("Noe gikk galt", isPresented: Binding(get: { dump.errorMessage != nil },
                                                     set: { if !$0 { dump.errorMessage = nil } })) {
            Button("OK") { dump.errorMessage = nil }
        } message: { Text(dump.errorMessage ?? "") }
    }

    // MARK: Topp

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "tray.and.arrow.down").font(.title2).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(dump.root?.lastPathComponent ?? "Ingen dump-mappe valgt").font(.headline)
                    Text(dump.root?.path ?? "Velg mappen der nye bilder havner").font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                Button("Endre …") { dump.chooseFolder() }.disabled(dump.isRunning)
                Spacer()
                if dump.canUndo {
                    Button { dump.undo() } label: { Label("Angre", systemImage: "arrow.uturn.backward") }
                        .help("Angre siste sortering (⌘Z)")
                }
                if dump.isRunning {
                    Button("Stopp") { dump.cancel() }
                } else {
                    Button { dump.start() } label: { Label("Sorter dump", systemImage: "wand.and.stars") }
                        .buttonStyle(.borderedProminent)
                        .disabled(dump.root == nil || !aiState.ready || dump.children.isEmpty)
                }
            }
            HStack(spacing: 6) {
                ollamaBadge
                Text(childrenLine).font(.caption).foregroundStyle(.secondary)
            }
            if case .classifying(let done, let total) = dump.phase, total > 0 {
                ProgressView(value: Double(done), total: Double(total)) {
                    Text("Ser på bildene lokalt … \(done) av \(total)").font(.caption)
                }
            } else if dump.phase == .preparing {
                ProgressView { Text("Leter etter nye filer og duplikater …").font(.caption) }
            }
        }
        .padding(16)
    }

    private var childrenLine: String {
        let now = Date()
        return dump.children.map { "\($0.name) \(DumpRules.age(born: $0.birthDate, on: now)) år" }.joined(separator: " · ")
    }

    @ViewBuilder private var ollamaBadge: some View {
        if dump.children.isEmpty {
            HStack(spacing: 6) {
                Label("Ingen barn lagt inn", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                SettingsLink { Text("Legg inn i Innstillinger …").font(.caption) }
            }
        } else if aiState.ready {
            Label("Lokal AI klar", systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(.green)
        } else if aiState.checking {
            Label("Sjekker lokal AI …", systemImage: "hourglass").font(.caption).foregroundStyle(.secondary)
        } else {
            HStack(spacing: 6) {
                Label("Lokal AI er ikke satt opp", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                SettingsLink { Text("Ordne i Innstillinger …").font(.caption) }
            }
        }
    }

    // MARK: Innhold

    @ViewBuilder private var content: some View {
        switch dump.phase {
        case .idle where dump.items.isEmpty:
            ContentUnavailableView {
                Label("Sorter nye bilder", systemImage: "person.2.crop.square.stack")
            } description: {
                Text("Løse bilder og videoer i dump-mappen sorteres i barnas mapper, Felles og Annet etter alder og måned. Alt skjer på Macen. Det appen er sikker på, sorteres med en gang. Resten legges fram for deg her.")
            }
        default:
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        summarySection
                        if !dump.needsYou.isEmpty { needsYouSection }
                    }
                    .padding(16)
                }
                .onChange(of: dump.focusedID) {
                    if let id = dump.focusedID {
                        withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
        }
    }

    private var summarySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            if dump.phase == .finished && dump.items.isEmpty && dump.duplicates.isEmpty {
                Label("Ingen nye filer i dump-mappen.", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            }
            if !dump.summary.isEmpty {
                Text("Sortert: \(dump.sorted.count) filer").font(.headline)
                ForEach(dump.summary, id: \.folder) { row in
                    Text("\(row.count) → \(row.folder)").font(.callout.monospacedDigit())
                }
            }
            if !dump.duplicates.isEmpty {
                Text("Duplikater lagt i Papirkurven: \(dump.duplicates.count)").font(.headline).padding(.top, 4)
                ForEach(dump.duplicates, id: \.file) { d in
                    Text("\(d.file) (finnes i \(d.sortedAs))").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var needsYouSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Trenger deg (\(dump.needsYou.count))").font(.headline)
                Spacer()
                Button("Sorter \(dump.decidedCount) valgte") { dump.sortDecided() }
                    .buttonStyle(.borderedProminent)
                    .disabled(dump.decidedCount == 0 || dump.isRunning)
                    .keyboardShortcut(.return, modifiers: [])
            }
            Text("Klikk på en knapp under bildet, eller bruk tastaturet på det markerte bildet: \(keyHelp) (hopper til neste) · ←/→ ↑/↓ for å bla · ⌫ fjerner valget · Enter sorterer de valgte. Dobbeltklikk på bildet åpner filen.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                ForEach(dump.needsYou) { item in
                    DumpCell(item: item, focused: item.id == dump.focusedID, choices: choices,
                             onChoose: { who in dump.set(who, for: item.id); focused = true },
                             onFocus: { dump.focusedID = item.id; focused = true })
                        .id(item.id)
                }
            }
        }
    }

    /// Valgene med hurtigtast: første bokstav i hvert barns navn, B for begge, A for annet.
    var choices: [(key: Character, who: Who)] {
        dump.children.map { (Character($0.name.prefix(1).lowercased()), Who.child($0.name)) }
            + [("b", .both), ("a", .other)]
    }

    private var keyHelp: String {
        choices.map { "\(String($0.key).uppercased()) = \($0.who.label)" }.joined(separator: ", ")
    }

    /// Omtrent antall kolonner i rutenettet (for ↑/↓).
    @State private var columnsGuess = 3

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        if press.modifiers.contains(.command) {
            if press.characters == "z", dump.canUndo { dump.undo(); return .handled }
            return .ignored
        }
        switch press.key {
        case .leftArrow: dump.moveFocus(-1); return .handled
        case .rightArrow: dump.moveFocus(1); return .handled
        case .upArrow: dump.moveFocus(-columnsGuess); return .handled
        case .downArrow: dump.moveFocus(columnsGuess); return .handled
        case .delete, .deleteForward: dump.setFocused(nil, advance: false); return .handled
        default: break
        }
        if let c = press.characters.lowercased().first, let choice = choices.first(where: { $0.key == c }) {
            dump.setFocused(choice.who)
            return .handled
        }
        return .ignored
    }
}

struct DumpCell: View {
    let item: DumpItem
    let focused: Bool
    let choices: [(key: Character, who: Who)]
    let onChoose: (Who) -> Void
    let onFocus: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Group {
                    if item.isVideo {
                        VideoThumb(url: item.url)
                    } else {
                        ThumbnailView(url: item.url, maxPixel: 400)
                    }
                }
                .frame(height: 160)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
                // Klikk-områdene gjelder bare bildet, så de ikke stjeler klikk fra knappene under.
                .onTapGesture(count: 2) { NSWorkspace.shared.open(item.url) }
                .onTapGesture { onFocus() }
                if let who = item.manual {
                    Label(who.label, systemImage: "checkmark.circle.fill")
                        .font(.callout.bold()).padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.green, in: Capsule()).foregroundStyle(.white).padding(6)
                        .allowsHitTesting(false)
                }
            }
            Text(item.fileName).font(.caption).lineLimit(1).truncationMode(.middle)
            if case .needsYou(let why) = item.status {
                Text(why).font(.caption2).foregroundStyle(.orange).lineLimit(2)
            }
            if let v = item.verdict {
                Text("Forslag: \(v.who.label)").font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                ForEach(choices, id: \.key) { c in
                    let chosen = item.manual == c.who
                    Button { onChoose(c.who) } label: {
                        VStack(spacing: 0) {
                            Text(c.who.label).font(.caption.weight(chosen ? .bold : .regular)).lineLimit(1)
                            Text(String(c.key).uppercased()).font(.system(size: 9)).foregroundStyle(chosen ? .white.opacity(0.8) : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(chosen ? .green : Color.secondary.opacity(0.35))
                    .controlSize(.small)
                    .help("\(c.who.label) (tast \(String(c.key).uppercased()))")
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10).fill(item.manual != nil ? Color.green.opacity(0.10) : Color.secondary.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(focused ? Color.accentColor : (item.manual != nil ? Color.green.opacity(0.6) : .clear), lineWidth: focused ? 3 : 1.5))
    }
}

/// Miniatyr av en video (første enkeltbilde).
struct VideoThumb: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                Color.secondary.opacity(0.15)
            }
            Image(systemName: "play.circle.fill").font(.largeTitle).foregroundStyle(.white.opacity(0.9)).shadow(radius: 3)
        }
        .task(id: url) {
            if let cg = await DumpSorter.videoFrames(url, maxPixel: 400).first {
                image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }
}
