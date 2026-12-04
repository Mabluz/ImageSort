import SwiftUI

struct SettingsView: View {
    @AppStorage(Settings.claudeModelKey) private var claudeModel = Settings.defaultModel
    @AppStorage(Settings.preselectKey) private var preselect = true
    @AppStorage(Settings.blurKey) private var blur = Ranking.defaultBlurThreshold
    @State private var claudeStatus: Bool?

    var body: some View {
        Form {
            Section("Gruppering") {
                GroupingSliders()
                Toggle("Velg det foreslåtte bildet automatisk", isOn: $preselect)
            }

            Section("Enkeltbilder") {
                LabeledContent("Uskarphet") {
                    VStack(alignment: .leading) {
                        Slider(value: $blur, in: 40...300, step: 10) {
                            EmptyView()
                        } minimumValueLabel: { Text("Mild").font(.caption) } maximumValueLabel: { Text("Streng").font(.caption) }
                        Text("Enkeltbilder med skarphet under \(Int(blur)) havner i «Sannsynligvis dårlige». Strengere gir flere forslag.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            ChildrenSection()
            LocalAISection()

            Section("Claude") {
                Picker("Modell", selection: $claudeModel) {
                    Text("Sonnet (anbefalt)").tag("sonnet")
                    Text("Opus (best, tregere)").tag("opus")
                    Text("Haiku (raskest)").tag("haiku")
                }
                LabeledContent("Claude Code") {
                    switch claudeStatus {
                    case .none: ProgressView().controlSize(.small)
                    case .some(true): Label("Funnet", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .some(false): Label("Ikke installert", systemImage: "xmark.circle.fill").foregroundStyle(.red)
                    }
                }
                Text("«Spør Claude» bruker Claude Code på Macen din, og dermed Claude-abonnementet ditt. Små kopier av bildene i gruppen sendes til Claude. Selve sorteringen skjer lokalt uten Claude.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .task { claudeStatus = await ClaudeAdvisor.isAvailable() }
    }
}

/// Status og knapper for den lokale bildemodellen som brukes til «Sorter dump».
/// Standard er MLX (Apples rammeverk, raskest på M-brikker); Ollama kan velges som alternativ.
struct LocalAISection: View {
    @State private var mlx = MLXManager.shared
    @State private var ollama = OllamaManager.shared
    @AppStorage(Settings.localModelKey) private var model = LocalVisionClassifier.defaultModel

    private var usesMLX: Bool { LocalVisionClassifier.usesMLX(model) }

    var body: some View {
        Section("Lokal AI") {
            Picker("Bildemodell", selection: $model) {
                Text("Qwen3-VL 8B med MLX (anbefalt)").tag(MLXWorker.defaultModel)
                Text("Qwen3-VL 8B med Ollama (tregere)").tag("qwen3-vl:8b-instruct")
            }
            .onChange(of: model) { recheck() }

            LabeledContent("Status") {
                HStack(spacing: 6) {
                    Image(systemName: isReady ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .foregroundStyle(isReady ? .green : .orange)
                    Text(statusText)
                }
            }

            if let busy = usesMLX ? mlx.busy : ollama.busy {
                VStack(alignment: .leading, spacing: 4) {
                    if let p = usesMLX ? mlx.progress : ollama.progress { ProgressView(value: p) }
                    else { ProgressView().controlSize(.small) }
                    Text(busy).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                HStack {
                    if usesMLX { mlxButtons } else { ollamaButtons }
                    Spacer()
                    Button { recheck() } label: { Image(systemName: "arrow.clockwise") }.help("Sjekk på nytt")
                }
            }
            if let e = usesMLX ? mlx.error : ollama.error {
                Text(e).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            Text("Brukes av «Sorter dump» til å se hvem som er på bildene. Modellen kjører helt på Macen; ingen bilder sendes ut. Første oppsett laster ned ca. 7 GB.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { recheck() }
    }

    private func recheck() {
        if usesMLX { mlx.refresh(model: model) } else { Task { await ollama.refresh() } }
    }

    private var isReady: Bool { usesMLX ? mlx.state == .ready : ollama.state == .ready }

    @ViewBuilder private var mlxButtons: some View {
        switch mlx.state {
        case .checking: EmptyView()
        case .notInstalled:
            Button("Installer lokal AI") { Task { await mlx.install(model: model) } }.buttonStyle(.borderedProminent)
        case .modelMissing:
            Button("Last ned modellen") { Task { await mlx.downloadModel(model) } }.buttonStyle(.borderedProminent)
        case .ready:
            Button("Oppdater MLX") { Task { await mlx.install(model: model) } }
        }
    }

    @ViewBuilder private var ollamaButtons: some View {
        switch ollama.state {
        case .checking: EmptyView()
        case .notInstalled:
            Button(ollama.hasBrew ? "Installer Ollama" : "Last ned Ollama …") { Task { await ollama.install() } }
                .buttonStyle(.borderedProminent)
        case .notRunning:
            Button("Start Ollama") { Task { await ollama.start() } }.buttonStyle(.borderedProminent)
        case .modelMissing:
            Button("Last ned modellen") { Task { await ollama.pullModel() } }.buttonStyle(.borderedProminent)
        case .ready:
            Button("Oppdater modellen") { Task { await ollama.pullModel() } }
        }
        if ollama.state == .ready || ollama.state == .modelMissing {
            Button("Oppdater Ollama") { Task { await ollama.upgrade() } }
        }
    }

    private var statusText: String {
        if usesMLX {
            switch mlx.state {
            case .checking: return "Sjekker …"
            case .notInstalled: return "Ikke installert"
            case .modelMissing: return "Installert, men modellen er ikke lastet ned"
            case .ready: return "Klar (kjører med MLX på Macen)"
            }
        }
        let v = ollama.version.map { " (v\($0))" } ?? ""
        switch ollama.state {
        case .checking: return "Sjekker …"
        case .notInstalled: return "Ollama er ikke installert"
        case .notRunning: return "Ollama er installert, men kjører ikke"
        case .modelMissing: return "Ollama kjører\(v), men modellen mangler"
        case .ready: return "Klar: Ollama kjører\(v) med \(model)"
        }
    }
}

/// Barna som «Sorter dump» skiller mellom. Lagres bare lokalt på Macen.
struct ChildrenSection: View {
    @State private var children: [Child] = Settings.children

    var body: some View {
        Section("Barn (Sorter dump)") {
            ForEach($children) { $child in
                HStack {
                    TextField("Navn", text: $child.name).frame(maxWidth: 160)
                    DatePicker("Født", selection: $child.birthDate, displayedComponents: .date)
                    Spacer()
                    Button(role: .destructive) {
                        children.removeAll { $0.id == child.id }
                    } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless)
                }
            }
            Button {
                children.append(Child(name: "", birthDate: Date()))
            } label: { Label("Legg til barn", systemImage: "plus") }
            Text("Navnet blir mappenavnet (f.eks. «Ola/3år/08-august»). Barna skilles på alder på opptaksdatoen, ikke ansikt. Lagres bare på denne Macen.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onChange(of: children) {
            Settings.children = children.filter { !$0.name.trimmingCharacters(in: .whitespaces).isEmpty }
        }
    }
}
