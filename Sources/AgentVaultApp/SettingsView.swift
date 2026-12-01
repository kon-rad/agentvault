import SwiftUI
import AgentVaultCore

struct SettingsView: View {
    @ObservedObject var state: AppState

    @State private var mode: EmbeddingDeploymentMode = .local
    @State private var endpointString: String = ""
    @State private var modelName: String = ""
    @State private var openAICompatible: Bool = false
    @State private var apiKey: String = ""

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
                    Text("Configure your local or remote embedding provider for hybrid semantic search.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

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
        .onAppear(perform: loadFromState)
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
    }

    private func buildConfig() -> VaultConfig? {
        let trimmedURL = endpointString.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmedURL), !trimmedModel.isEmpty else { return nil }
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return VaultConfig(
            embeddingMode: mode,
            embeddingEndpoint: url,
            embeddingModel: trimmedModel,
            embeddingOpenAICompatible: openAICompatible,
            embeddingApiKey: trimmedKey.isEmpty ? nil : trimmedKey
        )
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
