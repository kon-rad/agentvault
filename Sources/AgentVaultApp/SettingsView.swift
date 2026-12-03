import AppKit
import ArgoSpeech
import SwiftUI
import UniformTypeIdentifiers
import AgentVaultCore

struct SettingsView: View {
    @ObservedObject var state: AppState

    // Embedding Provider state
    @State private var mode: EmbeddingDeploymentMode = .local
    @State private var endpointString: String = ""
    @State private var modelName: String = ""
    @State private var openAICompatible: Bool = false
    @State private var apiKey: String = ""
    @State private var machineAliases: [String: String] = [:]
    @State private var newMachineId: String = ""
    @State private var newMachineDisplayName: String = ""
    @State private var externalSources: [ExternalSourceConfig] = []

    // Voice & Command LLM state
    @State private var voiceLLMMode: EmbeddingDeploymentMode = .local
    @State private var voiceLLMProvider: VoiceLLMProviderKind = .ollama
    @State private var voiceLLMEndpoint: String = "http://127.0.0.1:11434/api/chat"
    @State private var voiceLLMModel: String = "qwen2.5:7b-instruct"
    @State private var voiceLLMApiKey: String = ""
    @State private var voiceLLMTimeout: Double = 15.0
    @State private var discoveredLocalModels: [DiscoveredLLMModel] = []
    @State private var isDiscoveringModels = false
    @State private var modelDiscoveryError: String?
    @State private var isTestingVoiceLLM = false
    @State private var voiceLLMTestMessage: String?
    @State private var voiceLLMTestSucceeded: Bool?

    // Speech-to-Text state
    @State private var voiceSTTEngine: VoiceSTTEngineKind = .appleOnDevice
    @State private var voiceSTTLocale: String = "en-US"
    @State private var voiceSTTModelPath: String = ""
    @State private var voiceSTTRemoteEndpoint: String = "https://api.openai.com/v1/audio/transcriptions"
    @State private var voiceSTTRemoteModel: String = "whisper-1"
    @State private var voiceSTTRemoteApiKey: String = ""
    @State private var voiceAutoStopOnSilence: Bool = true
    @State private var voiceSilenceTimeout: Double = 1.4
    @State private var appleSTTStatus: AppleSTTAssetStatus = .installed
    @State private var isDownloadingAppleSTT = false
    @State private var parakeetInstalledPath: String?
    @State private var localGGUFModels: [URL] = []
    @State private var isDownloadingParakeet = false
    @State private var sttStatusMessage: String?
    @State private var isMicTesting = false
    @State private var micTestLevel: Float = 0.0
    @State private var micTester = VoiceAudioRecorder()

    @State private var isTesting = false
    @State private var testStatusMessage: String?
    @State private var testSucceeded: Bool?
    @State private var saveBanner: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Settings")
                        .font(.title2.weight(.semibold))
                    Text("Configure your local or remote embedding provider, voice control LLM, and on-device speech recognition.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                // Vision Pro Companion Sync Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Apple Vision Pro Companion Sync", systemImage: "visionpro")
                            .font(.headline)
                        Spacer()
                        HStack(spacing: 6) {
                            Circle()
                                .fill(state.syncServerRunning ? Color.green : Color.secondary)
                                .frame(width: 8, height: 8)
                            Text(state.syncServerRunning ? "Running on :\(state.syncServerPort)" : "Stopped")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text("Serves a compact 30-day thin SQLite replica and on-demand full transcripts over local Wi-Fi (Bonjour) and Tailscale while AgentVault is open.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 16) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Pairing Code")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(state.syncPairingCode.isEmpty ? "------" : state.syncPairingCode)
                                .font(.system(.title3, design: .monospaced).weight(.semibold))
                                .textSelection(.enabled)
                        }
                        Divider().frame(height: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Tailscale Fallback")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text("Set this Mac's address on Vision Pro")
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button("New Code") {
                            state.regeneratePairingCode()
                        }
                        .controlSize(.small)
                        Button(state.syncServerRunning ? "Stop" : "Start") {
                            if state.syncServerRunning {
                                state.stopCompanionSyncServer()
                            } else {
                                state.startCompanionSyncServer()
                            }
                        }
                        .controlSize(.small)
                    }
                    if let err = state.syncServerError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
                .padding(16)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))

                // Embedding Provider Card
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Label("Embedding Provider", systemImage: "cpu")
                            .font(.headline)
                        Spacer()
                        Picker("Provider Mode", selection: $mode) {
                            ForEach(EmbeddingDeploymentMode.allCases) { m in
                                Text(m.displayName).tag(m)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 180)
                    }

                    // Quick Presets
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Quick Presets")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            if mode == .local {
                                presetButton("Ollama · nomic-embed-text") {
                                    endpointString = "http://127.0.0.1:11434/api/embed"
                                    modelName = "nomic-embed-text"
                                    openAICompatible = false
                                    apiKey = ""
                                }
                                presetButton("Ollama · bge-m3") {
                                    endpointString = "http://127.0.0.1:11434/api/embed"
                                    modelName = "bge-m3"
                                    openAICompatible = false
                                    apiKey = ""
                                }
                                presetButton("Ollama · e5-large") {
                                    endpointString = "http://127.0.0.1:11434/api/embed"
                                    modelName = "intfloat/multilingual-e5-large-instruct:latest"
                                    openAICompatible = false
                                    apiKey = ""
                                }
                                presetButton("Local MLX / LM Studio") {
                                    endpointString = "http://127.0.0.1:8080/v1/embeddings"
                                    modelName = "mlx-community/nomic-embed-text-v1.5"
                                    openAICompatible = true
                                    apiKey = ""
                                }
                            } else {
                                presetButton("OpenAI · text-embedding-3-small") {
                                    endpointString = "https://api.openai.com/v1/embeddings"
                                    modelName = "text-embedding-3-small"
                                    openAICompatible = true
                                }
                                presetButton("OpenAI · text-embedding-3-large") {
                                    endpointString = "https://api.openai.com/v1/embeddings"
                                    modelName = "text-embedding-3-large"
                                    openAICompatible = true
                                }
                                presetButton("OpenRouter · text-embedding-3-small") {
                                    endpointString = "https://openrouter.ai/api/v1/embeddings"
                                    modelName = "openai/text-embedding-3-small"
                                    openAICompatible = true
                                }
                            }
                        }
                    }

                    Divider()

                    // Form fields
                    Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                        GridRow {
                            Text("Endpoint URL")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(width: 130, alignment: .trailing)
                            TextField("http://127.0.0.1:11434/api/embed", text: $endpointString)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.callout, design: .monospaced))
                        }

                        GridRow {
                            Text("Model Name")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(width: 130, alignment: .trailing)
                            TextField("nomic-embed-text", text: $modelName)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.callout, design: .monospaced))
                        }

                        GridRow {
                            Text("API Format")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .frame(width: 130, alignment: .trailing)
                            Toggle("OpenAI-compatible (/v1/embeddings)", isOn: $openAICompatible)
                                .toggleStyle(.checkbox)
                        }

                        if mode == .remote || !apiKey.isEmpty {
                            GridRow {
                                Text("API Key")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 130, alignment: .trailing)
                                VStack(alignment: .leading, spacing: 4) {
                                    SecureField("sk-...", text: $apiKey)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(.callout, design: .monospaced))
                                    Text("Stored locally in config.yaml with 0600 permissions. Sent only as Authorization: Bearer to the configured endpoint.")
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }

                    if mode == .remote {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(.orange)
                            Text("Remote embeddings send pre-redacted, boilerplate-filtered prose chunks to your chosen endpoint. Secrets are stripped before storage.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                    }

                    Divider()

                    // Actions
                    HStack(spacing: 10) {
                        Button {
                            testConnection()
                        } label: {
                            HStack(spacing: 6) {
                                if isTesting {
                                    ProgressView().controlSize(.small)
                                }
                                Text(isTesting ? "Testing..." : "Test Connection")
                            }
                        }
                        .disabled(isTesting || URL(string: endpointString.trimmingCharacters(in: .whitespacesAndNewlines)) == nil || modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Save & Apply") {
                            saveConfig()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(URL(string: endpointString.trimmingCharacters(in: .whitespacesAndNewlines)) == nil || modelName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        if let msg = testStatusMessage {
                            Label(msg, systemImage: testSucceeded == true ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .font(.caption)
                                .foregroundStyle(testSucceeded == true ? .green : .red)
                                .lineLimit(2)
                        } else if let saved = saveBanner {
                            Label(saved, systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }

                        Spacer()
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // Voice & Command LLM Card
                voiceLLMCard

                // Speech-to-Text Card
                speechToTextCard

                // Machines Display Names Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("Machines", systemImage: "desktopcomputer")
                            .font(.headline)
                        Spacer()
                        Button("Save Machine Names") {
                            saveConfig()
                        }
                        .controlSize(.small)
                    }
                    Text("Map raw machine IDs recorded on sessions to friendly display names. Leave blank to show the raw ID.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    let allMachineIds = Array(Set(state.availableMachines).union(machineAliases.keys)).sorted()
                    if allMachineIds.isEmpty {
                        Text("No machines discovered yet. Run Sync to populate machine IDs.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                            ForEach(allMachineIds, id: \.self) { machId in
                                GridRow {
                                    Text(machId)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 130, alignment: .trailing)
                                    TextField(
                                        machId,
                                        text: Binding(
                                            get: { machineAliases[machId] ?? "" },
                                            set: { machineAliases[machId] = $0 }
                                        )
                                    )
                                    .textFieldStyle(.roundedBorder)
                                    .font(.callout)
                                }
                            }
                        }
                    }

                    Divider()

                    HStack(spacing: 8) {
                        TextField("Machine ID (e.g. build-box)", text: $newMachineId)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                            .frame(width: 180)
                        TextField("Display name (e.g. Linux Build Box)", text: $newMachineDisplayName)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        Button("Add") {
                            let id = newMachineId.trimmingCharacters(in: .whitespacesAndNewlines)
                            let label = newMachineDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !id.isEmpty, !label.isEmpty else { return }
                            machineAliases[id] = label
                            newMachineId = ""
                            newMachineDisplayName = ""
                            saveConfig()
                        }
                        .controlSize(.small)
                        .disabled(
                            newMachineId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || newMachineDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // External Source Adapters Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label("External Source Adapters", systemImage: "arrow.triangle.2.circlepath")
                            .font(.headline)
                        Spacer()
                        Button("Run Sync Now") {
                            Task { await state.syncNow(forceExternal: true) }
                        }
                        .controlSize(.small)
                        .disabled(state.isSyncing || externalSources.filter(\.enabled).isEmpty)
                    }
                    Text("Configure custom sync scripts (remote servers, databases, or custom harnesses) in config.yaml under external_sources. See docs/custom-adapters.md for the adapter contract.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if externalSources.isEmpty {
                        Text("No external_sources configured in config.yaml.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(externalSources.indices, id: \.self) { idx in
                            HStack(spacing: 10) {
                                Toggle("", isOn: Binding(
                                    get: { externalSources[idx].enabled },
                                    set: { newVal in
                                        externalSources[idx].enabled = newVal
                                        saveConfig()
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 8) {
                                        Text(externalSources[idx].name)
                                            .font(.callout.weight(.semibold))
                                        Text("every \(externalSources[idx].intervalSeconds)s")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(([externalSources[idx].command] + externalSources[idx].args).joined(separator: " "))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))

                // Vault Data & Config Files Card
                VStack(alignment: .leading, spacing: 10) {
                    Label("Vault Storage & Configuration Files", systemImage: "folder")
                        .font(.headline)

                    fileRow(label: "Config", path: VaultConfig.defaultConfigURL().path)
                    fileRow(label: "Pricing", path: PriceCatalog.defaultPricesURL().path)
                    fileRow(label: "Database", path: VaultDatabase.defaultDatabasePath())
                }
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .padding(20)
            .frame(maxWidth: 820, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            loadFromState()
            refreshLocalModels()
            refreshSTTStatuses()
        }
        .onDisappear {
            stopMicTest()
        }
    }

    // MARK: - Voice & Command LLM Card

    private var voiceLLMCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Voice & Command LLM", systemImage: "sparkles")
                    .font(.headline)
                Spacer()
                Picker("Voice LLM Mode", selection: $voiceLLMMode) {
                    ForEach(EmbeddingDeploymentMode.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 180)
                .onChange(of: voiceLLMMode) { _, newMode in
                    if newMode == .local && !voiceLLMProvider.isLocal {
                        voiceLLMProvider = .ollama
                        voiceLLMEndpoint = VoiceLLMProviderKind.ollama.defaultEndpoint.absoluteString
                        voiceLLMModel = VoiceLLMProviderKind.ollama.defaultModel
                        refreshLocalModels()
                    } else if newMode == .remote && voiceLLMProvider.isLocal {
                        voiceLLMProvider = .openAI
                        voiceLLMEndpoint = VoiceLLMProviderKind.openAI.defaultEndpoint.absoluteString
                        voiceLLMModel = VoiceLLMProviderKind.openAI.defaultModel
                    }
                }
            }

            // Quick Presets
            VStack(alignment: .leading, spacing: 6) {
                Text("Quick Presets")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 8) {
                    if voiceLLMMode == .local {
                        presetButton("Ollama · qwen2.5:7b") {
                            voiceLLMProvider = .ollama
                            voiceLLMEndpoint = "http://127.0.0.1:11434/api/chat"
                            voiceLLMModel = "qwen2.5:7b-instruct"
                            refreshLocalModels()
                        }
                        presetButton("Ollama · qwen3:8b") {
                            voiceLLMProvider = .ollama
                            voiceLLMEndpoint = "http://127.0.0.1:11434/api/chat"
                            voiceLLMModel = "qwen3:8b"
                            refreshLocalModels()
                        }
                        presetButton("Ollama · llama3.2:3b") {
                            voiceLLMProvider = .ollama
                            voiceLLMEndpoint = "http://127.0.0.1:11434/api/chat"
                            voiceLLMModel = "llama3.2:3b"
                            refreshLocalModels()
                        }
                        presetButton("MLX / LM Studio") {
                            voiceLLMProvider = .mlxOpenAICompat
                            voiceLLMEndpoint = "http://127.0.0.1:8080/v1/chat/completions"
                            voiceLLMModel = "mlx-community/Qwen2.5-7B-Instruct-4bit"
                            refreshLocalModels()
                        }
                    } else {
                        presetButton("OpenAI · gpt-4o-mini") {
                            voiceLLMProvider = .openAI
                            voiceLLMEndpoint = VoiceLLMProviderKind.openAI.defaultEndpoint.absoluteString
                            voiceLLMModel = "gpt-4o-mini"
                        }
                        presetButton("Anthropic · claude-haiku-4-5") {
                            voiceLLMProvider = .anthropic
                            voiceLLMEndpoint = VoiceLLMProviderKind.anthropic.defaultEndpoint.absoluteString
                            voiceLLMModel = "claude-haiku-4-5"
                        }
                        presetButton("Gemini · 2.5-flash") {
                            voiceLLMProvider = .gemini
                            voiceLLMEndpoint = VoiceLLMProviderKind.gemini.defaultEndpoint.absoluteString
                            voiceLLMModel = "gemini-2.5-flash"
                        }
                        presetButton("OpenRouter") {
                            voiceLLMProvider = .openRouter
                            voiceLLMEndpoint = VoiceLLMProviderKind.openRouter.defaultEndpoint.absoluteString
                            voiceLLMModel = "openai/gpt-4o-mini"
                        }
                    }
                }
            }

            Divider()

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("Provider")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    Picker("Provider", selection: $voiceLLMProvider) {
                        ForEach(VoiceLLMProviderKind.allCases.filter { voiceLLMMode == .local ? $0.isLocal : !$0.isLocal }) { p in
                            Text(p.displayName).tag(p)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 260, alignment: .leading)
                    .onChange(of: voiceLLMProvider) { _, newProvider in
                        voiceLLMEndpoint = newProvider.defaultEndpoint.absoluteString
                        if newProvider.isLocal {
                            refreshLocalModels()
                        }
                    }
                }

                GridRow {
                    Text("Endpoint URL")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    TextField("http://127.0.0.1:11434/api/chat", text: $voiceLLMEndpoint)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                }

                if voiceLLMMode == .local {
                    GridRow {
                        Text("Installed Models")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                if !discoveredLocalModels.isEmpty {
                                    Picker("Local Model", selection: Binding(
                                        get: {
                                            discoveredLocalModels.contains(where: { $0.name == voiceLLMModel })
                                                ? voiceLLMModel
                                                : "__custom__"
                                        },
                                        set: { chosen in
                                            if chosen != "__custom__" {
                                                voiceLLMModel = chosen
                                            }
                                        }
                                    )) {
                                        ForEach(discoveredLocalModels) { m in
                                            Text(m.displayLabel).tag(m.name)
                                        }
                                        Divider()
                                        Text("Custom...").tag("__custom__")
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: 340)
                                } else {
                                    Text(isDiscoveringModels ? "Querying local server..." : (modelDiscoveryError ?? "No models discovered yet"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Button {
                                    refreshLocalModels()
                                } label: {
                                    if isDiscoveringModels {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Label("Refresh", systemImage: "arrow.clockwise")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(isDiscoveringModels)
                            }
                            Text(voiceLLMProvider == .ollama
                                 ? "Auto-discovered from GET /api/tags on your Mac."
                                 : "Auto-discovered from GET /v1/models on your local server.")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                GridRow {
                    Text("Model Name")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    TextField("qwen2.5:7b-instruct", text: $voiceLLMModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                }

                if voiceLLMMode == .remote || !voiceLLMApiKey.isEmpty {
                    GridRow {
                        Text("API Key")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 4) {
                            SecureField("sk-...", text: $voiceLLMApiKey)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.callout, design: .monospaced))
                            Text("Stored locally in config.yaml (0600 permissions), matching embedding.api_key.")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }

                GridRow {
                    Text("Timeout")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    HStack(spacing: 10) {
                        Slider(value: $voiceLLMTimeout, in: 5...60, step: 1)
                            .frame(width: 180)
                        Text("\(Int(voiceLLMTimeout))s")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Divider()

            HStack(spacing: 10) {
                Button {
                    testVoiceLLM()
                } label: {
                    HStack(spacing: 6) {
                        if isTestingVoiceLLM {
                            ProgressView().controlSize(.small)
                        }
                        Text(isTestingVoiceLLM ? "Testing..." : "Test Voice LLM")
                    }
                }
                .disabled(isTestingVoiceLLM || URL(string: voiceLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)) == nil || voiceLLMModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Save Voice Settings") {
                    saveConfig()
                }
                .buttonStyle(.borderedProminent)

                if let msg = voiceLLMTestMessage {
                    Label(msg, systemImage: voiceLLMTestSucceeded == true ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(voiceLLMTestSucceeded == true ? .green : .red)
                        .lineLimit(2)
                }

                Spacer()
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Speech-to-Text Card

    private var speechToTextCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Speech-to-Text (ArgoSpeech)", systemImage: "waveform.and.mic")
                    .font(.headline)
                Spacer()
                Text("Push-to-Talk: ⌥Space  ·  Toggle: ⌘⇧V")
                    .font(.caption2.monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .foregroundStyle(.secondary)
            }

            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text("STT Engine")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    Picker("STT Engine", selection: $voiceSTTEngine) {
                        ForEach(VoiceSTTEngineKind.allCases) { e in
                            Text(e.displayName).tag(e)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 300, alignment: .leading)
                    .onChange(of: voiceSTTEngine) { _, _ in
                        refreshSTTStatuses()
                    }
                }

                GridRow {
                    Text("Locale")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    HStack(spacing: 10) {
                        Picker("Locale", selection: $voiceSTTLocale) {
                            Text("English (US) · en-US").tag("en-US")
                            Text("English (UK) · en-GB").tag("en-GB")
                            Text("German · de-DE").tag("de-DE")
                            Text("Spanish · es-ES").tag("es-ES")
                            Text("French · fr-FR").tag("fr-FR")
                            Text("Japanese · ja-JP").tag("ja-JP")
                        }
                        .labelsHidden()
                        .frame(width: 210)
                        .onChange(of: voiceSTTLocale) { _, _ in
                            refreshSTTStatuses()
                        }

                        if voiceSTTEngine == .appleOnDevice {
                            Text(appleSTTStatus.label)
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((appleSTTStatus == .installed ? Color.green : Color.orange).opacity(0.16), in: Capsule())
                                .foregroundStyle(appleSTTStatus == .installed ? .green : .orange)

                            if appleSTTStatus == .downloadable {
                                Button {
                                    downloadAppleSTTAssets()
                                } label: {
                                    if isDownloadingAppleSTT {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Text("Download")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(isDownloadingAppleSTT)
                            }
                        }
                    }
                }

                if voiceSTTEngine == .parakeetLocal {
                    GridRow {
                        Text("Managed Parakeet")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        HStack(spacing: 10) {
                            if let installed = parakeetInstalledPath {
                                Label("Installed (\(URL(fileURLWithPath: installed).lastPathComponent))", systemImage: "checkmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.green)
                            } else {
                                Text("parakeet-unified-en-0.6b-Q4_K_M.gguf (477 MB, SHA-256 verified)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Button {
                                    downloadParakeetModel()
                                } label: {
                                    if isDownloadingParakeet {
                                        ProgressView().controlSize(.small)
                                    } else {
                                        Text("Download 477 MB")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(isDownloadingParakeet)
                            }
                        }
                    }

                    GridRow {
                        Text("Local GGUF File")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                TextField("Optional custom .gguf path on disk", text: $voiceSTTModelPath)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(.caption, design: .monospaced))
                                Button("Choose Local Model File...") {
                                    chooseLocalGGUFFile()
                                }
                                .controlSize(.small)
                            }
                            if !localGGUFModels.isEmpty {
                                HStack(spacing: 6) {
                                    Text("Detected:")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    ForEach(localGGUFModels, id: \.path) { url in
                                        Button(url.lastPathComponent) {
                                            voiceSTTModelPath = url.path
                                        }
                                        .controlSize(.mini)
                                    }
                                }
                            }
                        }
                    }
                }

                if voiceSTTEngine == .remoteWhisper {
                    GridRow {
                        Text("Whisper Endpoint")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        TextField("https://api.openai.com/v1/audio/transcriptions", text: $voiceSTTRemoteEndpoint)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.callout, design: .monospaced))
                    }
                    GridRow {
                        Text("Whisper Model")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        TextField("whisper-1", text: $voiceSTTRemoteModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.callout, design: .monospaced))
                    }
                    GridRow {
                        Text("Whisper API Key")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .frame(width: 130, alignment: .trailing)
                        SecureField("sk-...", text: $voiceSTTRemoteApiKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.callout, design: .monospaced))
                    }
                }

                GridRow {
                    Text("Silence Auto-Stop")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    HStack(spacing: 12) {
                        Toggle("Auto-stop after silence", isOn: $voiceAutoStopOnSilence)
                            .toggleStyle(.checkbox)
                        if voiceAutoStopOnSilence {
                            Slider(value: $voiceSilenceTimeout, in: 0.8...2.5, step: 0.1)
                                .frame(width: 140)
                            Text(String(format: "%.1fs", voiceSilenceTimeout))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                GridRow {
                    Text("Microphone Test")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    HStack(spacing: 10) {
                        Button(isMicTesting ? "Stop Mic Test" : "Test Microphone") {
                            toggleMicTest()
                        }
                        .controlSize(.small)
                        ProgressView(value: Double(micTestLevel), total: 1.0)
                            .tint(micTestLevel > 0.65 ? .orange : .green)
                            .frame(width: 180)
                    }
                }

                GridRow {
                    Text("Custom Vocabulary")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .trailing)
                    Text("ArgoSpeech aliases active: claude-code (clawed), codex (code x), hermes (herms), pi-agent (pie agent), agy (antigravity) + \(state.availableProjects.count) projects")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let sttStatusMessage {
                Text(sttStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func presetButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .controlSize(.small)
    }

    private func fileRow(label: String, path: String) -> some View {
        HStack {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 75, alignment: .leading)
            Text(path)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button("Reveal") {
                UIFormat.revealInFinder(path: path)
            }
            .controlSize(.small)
        }
    }

    private func loadFromState() {
        let cfg = state.vaultConfig
        mode = cfg.embeddingMode
        endpointString = cfg.embeddingEndpoint.absoluteString
        modelName = cfg.embeddingModel
        openAICompatible = cfg.embeddingOpenAICompatible
        apiKey = cfg.embeddingApiKey ?? ""
        machineAliases = cfg.machines
        externalSources = cfg.externalSources

        let v = cfg.voice
        voiceLLMMode = v.llmMode
        voiceLLMProvider = v.llmProvider
        voiceLLMEndpoint = v.llmEndpoint.absoluteString
        voiceLLMModel = v.llmModel
        voiceLLMApiKey = v.llmApiKey ?? ""
        voiceLLMTimeout = v.llmTimeoutSeconds

        voiceSTTEngine = v.sttEngine
        voiceSTTLocale = v.sttLocale
        voiceSTTModelPath = v.sttModelPath ?? ""
        voiceSTTRemoteEndpoint = v.sttRemoteEndpoint.absoluteString
        voiceSTTRemoteModel = v.sttRemoteModel
        voiceSTTRemoteApiKey = v.sttRemoteApiKey ?? ""
        voiceAutoStopOnSilence = v.autoStopOnSilence
        voiceSilenceTimeout = v.silenceTimeoutSeconds
    }

    private func buildVoiceConfig() -> VoiceConfig {
        let llmURL = URL(string: voiceLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? voiceLLMProvider.defaultEndpoint
        let sttURL = URL(string: voiceSTTRemoteEndpoint.trimmingCharacters(in: .whitespacesAndNewlines))
            ?? URL(string: "https://api.openai.com/v1/audio/transcriptions")!
        let trimmedLLMModel = voiceLLMModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLLMKey = voiceLLMApiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSTTPath = voiceSTTModelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSTTKey = voiceSTTRemoteApiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        return VoiceConfig(
            sttEngine: voiceSTTEngine,
            sttLocale: voiceSTTLocale,
            sttModelPath: trimmedSTTPath.isEmpty ? nil : trimmedSTTPath,
            sttRemoteEndpoint: sttURL,
            sttRemoteModel: voiceSTTRemoteModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "whisper-1" : voiceSTTRemoteModel.trimmingCharacters(in: .whitespacesAndNewlines),
            sttRemoteApiKey: trimmedSTTKey.isEmpty ? nil : trimmedSTTKey,
            autoStopOnSilence: voiceAutoStopOnSilence,
            silenceTimeoutSeconds: voiceSilenceTimeout,
            llmMode: voiceLLMMode,
            llmProvider: voiceLLMProvider,
            llmEndpoint: llmURL,
            llmModel: trimmedLLMModel.isEmpty ? voiceLLMProvider.defaultModel : trimmedLLMModel,
            llmApiKey: trimmedLLMKey.isEmpty ? nil : trimmedLLMKey,
            llmTemperature: 0.0,
            llmTimeoutSeconds: voiceLLMTimeout
        )
    }

    private func buildConfig() -> VaultConfig? {
        let trimmedURL = endpointString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL), !trimmedModel.isEmpty else { return nil }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMachines = machineAliases
            .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !$0.value.isEmpty }
        return VaultConfig(
            embeddingMode: mode,
            embeddingEndpoint: url,
            embeddingModel: trimmedModel,
            embeddingOpenAICompatible: openAICompatible,
            embeddingApiKey: trimmedKey.isEmpty ? nil : trimmedKey,
            machines: cleanMachines,
            externalSources: externalSources,
            voice: buildVoiceConfig()
        )
    }

    private func refreshLocalModels() {
        guard voiceLLMMode == .local,
              let url = URL(string: voiceLLMEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return
        }
        isDiscoveringModels = true
        modelDiscoveryError = nil
        let provider = voiceLLMProvider
        Task {
            do {
                let found = try await VoiceLLMClient.discoverLocalModels(provider: provider, endpoint: url)
                discoveredLocalModels = found
                if found.isEmpty {
                    modelDiscoveryError = "No models returned by local server"
                }
            } catch {
                discoveredLocalModels = []
                modelDiscoveryError = error.localizedDescription
            }
            isDiscoveringModels = false
        }
    }

    private func testVoiceLLM() {
        let vCfg = buildVoiceConfig()
        isTestingVoiceLLM = true
        voiceLLMTestMessage = nil
        voiceLLMTestSucceeded = nil
        let client = VoiceLLMClient(config: vCfg)
        let ctx = VoiceContextSnapshot(
            currentTimeIso: ISO8601DateFormatter().string(from: Date()),
            activeTab: "overview",
            availableHarnesses: state.availableHarnesses,
            availableMachines: state.availableMachines,
            machineDisplayNames: state.vaultConfig.machines,
            availableProjects: state.availableProjects,
            availableModels: state.availableModels
        )
        Task {
            do {
                let res = try await client.translate(
                    transcript: "Switch to timeline and show only claude-code for the last 7 days",
                    context: ctx,
                    allowFastPath: false
                )
                voiceLLMTestSucceeded = true
                voiceLLMTestMessage = "Valid JSON in \(res.latencyMs) ms (\(res.response.commands.count) ops)"
            } catch {
                voiceLLMTestSucceeded = false
                voiceLLMTestMessage = error.localizedDescription
            }
            isTestingVoiceLLM = false
        }
    }

    private func refreshSTTStatuses() {
        let locale = voiceSTTLocale
        let customPath = voiceSTTModelPath.isEmpty ? nil : voiceSTTModelPath
        localGGUFModels = VoiceSTTBridge.discoverLocalGGUFModels(customPath: customPath)
        Task {
            appleSTTStatus = await VoiceSTTBridge.checkAppleDictationStatus(locale: locale)
            parakeetInstalledPath = await VoiceSTTBridge.parakeetInstalledURL()?.path
        }
    }

    private func downloadAppleSTTAssets() {
        isDownloadingAppleSTT = true
        sttStatusMessage = "Downloading Apple on-device dictation assets..."
        let locale = voiceSTTLocale
        Task {
            do {
                appleSTTStatus = try await VoiceSTTBridge.downloadAppleDictationAssets(locale: locale)
                sttStatusMessage = "Apple On-Device dictation ready for \(locale)."
            } catch {
                sttStatusMessage = "Download failed: \(error.localizedDescription)"
            }
            isDownloadingAppleSTT = false
        }
    }

    private func downloadParakeetModel() {
        isDownloadingParakeet = true
        sttStatusMessage = "Downloading Parakeet 0.6B GGUF (477 MB) and verifying SHA-256..."
        Task {
            do {
                let url = try await VoiceSTTBridge.installParakeetModel()
                parakeetInstalledPath = url.path
                voiceSTTModelPath = url.path
                localGGUFModels = VoiceSTTBridge.discoverLocalGGUFModels(customPath: url.path)
                sttStatusMessage = "Verified & installed \(url.lastPathComponent)."
            } catch {
                sttStatusMessage = "Parakeet download failed: \(error.localizedDescription)"
            }
            isDownloadingParakeet = false
        }
    }

    private func chooseLocalGGUFFile() {
        let panel = NSOpenPanel()
        panel.title = "Choose Local Speech Model (.gguf)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let ggufType = UTType(filenameExtension: "gguf") {
            panel.allowedContentTypes = [ggufType, .data]
        }
        if panel.runModal() == .OK, let url = panel.url {
            voiceSTTModelPath = url.path
            localGGUFModels = VoiceSTTBridge.discoverLocalGGUFModels(customPath: url.path)
            saveConfig()
        }
    }

    private func toggleMicTest() {
        if isMicTesting {
            stopMicTest()
        } else {
            Task {
                let granted = await VoiceAudioRecorder.requestMicrophonePermission()
                guard granted else {
                    sttStatusMessage = VoiceAudioRecorderError.permissionDenied.localizedDescription
                    return
                }
                do {
                    isMicTesting = true
                    try micTester.start(
                        autoStopOnSilence: false,
                        silenceTimeoutSeconds: 5.0,
                        onLevel: { lvl in
                            Task { @MainActor in
                                micTestLevel = lvl
                            }
                        },
                        onPCMChunk: nil,
                        onSilenceAutoStop: {}
                    )
                } catch {
                    isMicTesting = false
                    sttStatusMessage = error.localizedDescription
                }
            }
        }
    }

    private func stopMicTest() {
        guard isMicTesting else { return }
        micTester.cancel()
        isMicTesting = false
        micTestLevel = 0
    }

    private func testConnection() {
        guard let cfg = buildConfig() else { return }
        isTesting = true
        testStatusMessage = nil
        testSucceeded = nil
        let client = LocalEmbeddingClient(config: cfg.embeddingConfig)
        let start = Date()
        Task {
            do {
                let vecs = try await client.embed(texts: ["AgentVault embedding connection test"])
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                let dims = vecs.first?.count ?? 0
                testSucceeded = true
                testStatusMessage = "Connected · \(dims)d vector in \(ms) ms"
            } catch {
                testSucceeded = false
                testStatusMessage = error.localizedDescription
            }
            isTesting = false
        }
    }

    private func saveConfig() {
        guard let cfg = buildConfig() else { return }
        do {
            try state.updateVaultConfig(cfg)
            saveBanner = "Saved to config.yaml and applied"
            testStatusMessage = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                saveBanner = nil
            }
        } catch {
            testSucceeded = false
            testStatusMessage = "Save failed: \(error.localizedDescription)"
        }
    }
}
