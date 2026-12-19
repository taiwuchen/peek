import Foundation
import Observation
import PeekCore

@MainActor @Observable
final class SettingsModel {
    let providers: [any AIProvider]
    var settings: AppSettings { didSet { store.save(settings); onChange?() } }
    /// Called after every settings change is saved.
    @ObservationIgnored var onChange: (() -> Void)?
    private(set) var availability: [ProviderID: ProviderAvailability] = [:]
    private(set) var models: [AIModel] = []
    private(set) var loadingProvider: ProviderID?
    var isLoadingModels: Bool { loadingProvider != nil }
    var errorMessage: String?
    @ObservationIgnored private let store: any SettingsStore
    @ObservationIgnored private let credentials: any CredentialStore
    @ObservationIgnored private var modelGeneration = UUID()

    init(providers: [any AIProvider], store: any SettingsStore, credentials: any CredentialStore) {
        self.providers = providers
        self.store = store
        self.credentials = credentials
        settings = store.load()
    }

    @discardableResult
    func addMode(name: String, prompt: String, waitsForContext: Bool = false) -> Bool {
        let mode = PromptMode(name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                              prompt: prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                              waitsForContext: waitsForContext)
        guard isUsable(mode) else { return false }
        var updated = settings
        updated.modes.append(mode)
        updated.selectedModeID = mode.id
        settings = updated
        return true
    }

    @discardableResult
    func updateMode(_ mode: PromptMode) -> Bool {
        guard let index = settings.modes.firstIndex(where: { $0.id == mode.id }) else { return false }
        let updated = PromptMode(id: mode.id, name: mode.name.trimmingCharacters(in: .whitespacesAndNewlines),
                                 prompt: mode.prompt.trimmingCharacters(in: .whitespacesAndNewlines),
                                 waitsForContext: mode.waitsForContext)
        guard isUsable(updated) else { return false }
        settings.modes[index] = updated
        return true
    }

    func canDeleteMode(id: UUID) -> Bool {
        settings.modes.contains { $0.id == id }
            && settings.modes.contains { $0.id != id && isUsable($0) }
    }

    @discardableResult
    func deleteMode(id: UUID) -> Bool {
        guard canDeleteMode(id: id) else { return false }
        var updated = settings
        updated.modes.removeAll { $0.id == id }
        if updated.selectedModeID == id {
            updated.selectedModeID = updated.modes.first(where: isUsable)?.id
        }
        settings = updated
        return true
    }

    private func isUsable(_ mode: PromptMode) -> Bool {
        !mode.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !mode.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func refreshAvailability() async {
        for provider in providers {
            let status = await provider.availability()
            guard !Task.isCancelled else { return }
            availability[provider.id] = status
        }
    }

    func loadModels(for selection: ProviderID? = nil) async {
        // A background refresh must not supersede an explicit provider switch.
        guard !Task.isCancelled, selection != nil || !isLoadingModels else { return }
        let id = selection ?? settings.provider
        guard let provider = providers.first(where: { $0.id == id }) else { return }
        let token = UUID()
        modelGeneration = token
        errorMessage = nil
        loadingProvider = id
        defer { if modelGeneration == token { loadingProvider = nil } }
        do {
            let result = try await provider.models().filter { !$0.id.isEmpty }
            guard modelGeneration == token, !Task.isCancelled else { return }
            guard let first = result.first else {
                errorMessage = "No models available for \(provider.displayName)."
                return
            }
            models = result
            var updated = settings
            updated.provider = id
            if !result.contains(where: { $0.id == updated.model }) { updated.model = first.id }
            if updated != settings { settings = updated }
        } catch {
            guard modelGeneration == token, !Task.isCancelled else { return }
            errorMessage = providerErrorMessage(error)
        }
    }

    func selectModel(_ id: String) {
        guard !isLoadingModels, models.contains(where: { $0.id == id }) else { return }
        settings.model = id
    }

    func saveKey(_ value: String, for id: ProviderID) {
        do {
            try credentials.setAPIKey(value.isEmpty ? nil : value, for: id)
            errorMessage = nil
        } catch {
            errorMessage = "Could not save the API key to Keychain. Please try again."
        }
    }
}

extension ProviderID {
    var isAPI: Bool { self == .anthropicAPI || self == .openAIAPI || self == .geminiAPI }
}

extension ProviderAvailability {
    var label: String {
        switch self {
        case .ready: "Ready"
        case .needsAPIKey: "Needs API key"
        case .cliNotInstalled: "CLI not installed"
        case .cliNotLoggedIn: "Not logged in"
        case .unavailable(let reason): reason
        }
    }
}
