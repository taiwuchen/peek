import Foundation
import Observation
import PeekCore

@MainActor @Observable
final class AskSession {
    let providers: [any AIProvider]
    var question = ""
    private(set) var messages: [AIMessage] = []
    /// Attachments waiting in the composer until the user sends.
    private(set) var draft: [Capture] = []
    /// Mode whose prompt the draft is sent with, fixed when the draft starts.
    private var draftMode: PromptMode?
    /// Text the user typed alongside a mode prompt, keyed by user message id, for display.
    private(set) var addedContext: [UUID: String] = [:]
    private(set) var responseNotes: [UUID: String] = [:]
    private(set) var inputError: String?
    private(set) var responseError: String?
    private(set) var needsScreenRecordingPermission = false
    private(set) var isStreaming = false
    /// Tool calls per assistant message, in the order the provider made them.
    private(set) var steps: [UUID: [AIActivity]] = [:]
    /// Tool call still running, shown in the status line until answer text resumes.
    private(set) var liveStep: AIActivity?
    private(set) var isCapturing = false
    // Follow-ups and retries resend the entire conversation to its original provider.
    let providerID: ProviderID
    let model: String
    private(set) var modes: [PromptMode]
    private var defaultMode: PromptMode?
    var selectedMode: PromptMode? { draftMode ?? defaultMode }
    var onPresent: (() -> Void)?
    var onCaptureCancelled: (() -> Void)?
    var onSettingsChange: (() -> Void)?
    @ObservationIgnored private let regionCapturer: any ScreenRegionCapturer
    @ObservationIgnored private let settingsStore: any SettingsStore
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    private var retryUserID: UUID?
    private var responseID: UUID?

    var isBusy: Bool { isCapturing || isStreaming }
    var canRetry: Bool { retryUserID != nil && !isBusy }
    var canSend: Bool {
        !isBusy && (!draft.isEmpty || !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    /// Steps of the response being streamed, which can come before any answer text.
    var pendingSteps: [AIActivity] { responseID.flatMap { steps[$0] } ?? [] }
    var latestCapture: Capture? { draft.last ?? messages.last(where: { !$0.captures.isEmpty })?.captures.last }

    init(regionCapturer: any ScreenRegionCapturer, providers: [any AIProvider], settingsStore: any SettingsStore) {
        self.regionCapturer = regionCapturer
        self.providers = providers
        self.settingsStore = settingsStore
        let settings = settingsStore.load()
        providerID = settings.provider
        model = settings.model
        modes = settings.modes
        defaultMode = settings.selectedMode
    }

    func refreshSettings() {
        let settings = settingsStore.load()
        modes = settings.modes
        defaultMode = settings.selectedMode
    }

    func selectMode(_ id: UUID?) {
        guard !isBusy else { return }
        var settings = settingsStore.load()
        guard let mode = settings.modes.first(where: { $0.id == id }) else { return }
        settings.selectedModeID = mode.id
        settingsStore.save(settings)
        modes = settings.modes
        defaultMode = mode
        if draftMode != nil { draftMode = mode }
        onSettingsChange?()
    }

    func beginCapture() {
        guard !isBusy else { return }
        guard let mode = activeMode() else { return }
        let token = UUID()
        generation = token
        isCapturing = true
        task = Task { [weak self] in
            guard let self else { return }
            do {
                let capture = try await regionCapturer.captureRegion()
                guard generation == token, !Task.isCancelled else { return }
                isCapturing = false
                if mode.waitsForContext {
                    task = nil
                    addToDraft([capture], mode: mode)
                    return
                }
                appendAttachments([capture], prompt: mode.messageText())
                onPresent?()
                await stream(token: token)
            } catch {
                guard generation == token, !Task.isCancelled else { return }
                isCapturing = false
                task = nil
                switch error {
                case CaptureError.cancelled, is CancellationError:
                    onCaptureCancelled?()
                    return
                case CaptureError.screenRecordingPermissionDenied:
                    needsScreenRecordingPermission = true
                    inputError = "Allow Screen Recording access so Peek can capture a screen region."
                case CaptureError.failed(let detail):
                    reportInputError(detail)
                default:
                    reportInputError(error.localizedDescription)
                }
                onPresent?()
            }
        }
    }

    /// Holds pasted, dropped, or picked attachments in the draft until the user sends.
    func addAttachments(_ contents: [Capture.Content]) {
        guard !contents.isEmpty else { return }
        let captures = contents.map { Capture(content: $0, anchor: nil, sourceBundleID: nil) }
        if let draftMode { return addToDraft(captures, mode: draftMode) }
        guard let mode = activeMode() else { return }
        addToDraft(captures, mode: mode)
    }

    func removeDraftAttachment(at index: Int) {
        guard draft.indices.contains(index) else { return }
        draft.remove(at: index)
        if draft.isEmpty { draftMode = nil }
    }

    private func addToDraft(_ captures: [Capture], mode: PromptMode) {
        draftMode = draftMode ?? mode
        draft += captures
        inputError = nil
        needsScreenRecordingPermission = false
        onPresent?()
    }

    func reportInputError(_ text: String) {
        inputError = text
        needsScreenRecordingPermission = false
    }

    private func activeMode() -> PromptMode? {
        refreshSettings()
        guard let mode = defaultMode, mode.isUsable else {
            reportInputError("Add a named mode in Settings before capturing a screenshot or attaching files.")
            onPresent?()
            return nil
        }
        return mode
    }

    private func appendAttachments(_ captures: [Capture], prompt: String) {
        messages.append(AIMessage(role: .user, text: prompt, captures: captures))
        retryUserID = messages.last?.id
        responseID = nil
        inputError = nil
        needsScreenRecordingPermission = false
    }

    func send() {
        guard canSend else { return }
        let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        refreshSettings()
        if let mode = draftMode {
            let message = AIMessage(role: .user, text: mode.messageText(context: text), captures: draft)
            messages.append(message)
            if !text.isEmpty { addedContext[message.id] = text }
            draft = []
            draftMode = nil
        } else {
            messages.append(AIMessage(role: .user, text: text))
        }
        question = ""
        inputError = nil
        needsScreenRecordingPermission = false
        retryUserID = messages.last?.id
        responseID = nil
        startResponse()
    }

    func retry() {
        guard canRetry else { return }
        startResponse()
    }

    func stop() {
        guard isBusy else { return }
        let wasStreaming = isStreaming
        invalidateOperation()
        if wasStreaming {
            responseError = "Response stopped."
            if let responseID { responseNotes[responseID] = "Stopped" }
        }
    }

    /// Abandons in-flight work when the conversation window closes.
    func cancel() {
        invalidateOperation()
    }

    private func invalidateOperation() {
        generation = UUID()
        task?.cancel()
        task = nil
        isStreaming = false
        liveStep = nil
        isCapturing = false
    }

    private func startResponse() {
        let token = UUID()
        generation = token
        isStreaming = true
        task = Task { [weak self] in await self?.stream(token: token) }
    }

    private func stream(token: UUID) async {
        guard generation == token, !Task.isCancelled,
              let userIndex = messages.firstIndex(where: { $0.id == retryUserID }) else { return }
        isStreaming = true
        responseError = nil
        defer {
            if generation == token {
                isStreaming = false
                liveStep = nil
                task = nil
            }
        }
        guard let provider = providers.first(where: { $0.id == providerID }), !model.isEmpty else {
            responseError = "Choose and configure a provider in Settings."
            return
        }
        let request = AIRequest(messages: Array(messages[...userIndex]), model: model)
        let assistantID = responseID ?? UUID()
        responseID = assistantID
        messages.removeAll { $0.id == assistantID }
        responseNotes[assistantID] = nil
        steps[assistantID] = nil
        do {
            var leadingWhitespace = ""
            for try await event in provider.stream(request) {
                guard generation == token, !Task.isCancelled else { return }
                switch event {
                case .activity(let next):
                    record(next, for: assistantID)
                case .text(var delta):
                    if let index = messages.firstIndex(where: { $0.id == assistantID }) {
                        // Text after a tool call starts a new paragraph.
                        if liveStep != nil, !messages[index].text.isEmpty { delta = "\n\n" + delta }
                        liveStep = nil
                        messages[index].text += delta
                    } else if delta.allSatisfy(\.isWhitespace) {
                        leadingWhitespace += delta
                    } else {
                        liveStep = nil
                        messages.append(AIMessage(id: assistantID, role: .assistant, text: leadingWhitespace + delta))
                    }
                }
            }
            guard generation == token, !Task.isCancelled else { return }
            guard messages.last?.id == assistantID else {
                steps[assistantID] = nil
                responseError = "The provider returned no answer. Please try again."
                return
            }
            retryUserID = nil
            responseID = nil
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            if error is CancellationError || (error as? ProviderError) == .cancelled {
                responseError = "Response stopped."
                responseNotes[assistantID] = "Stopped"
            } else {
                responseError = providerErrorMessage(error)
                responseNotes[assistantID] = "Incomplete response"
            }
        }
    }

    /// Adds a new tool call as the live step, or fills in the detail of one already listed.
    private func record(_ step: AIActivity, for assistantID: UUID) {
        var list = steps[assistantID] ?? []
        if let index = list.firstIndex(where: { $0.id == step.id }) {
            list[index] = AIActivity(id: step.id, kind: step.kind, detail: step.detail ?? list[index].detail)
            if liveStep?.id == step.id { liveStep = list[index] }
        } else {
            list.append(step)
            liveStep = step
        }
        steps[assistantID] = list
    }
}

private extension PromptMode {
    func messageText(context: String = "") -> String {
        guard hasPrompt else { return context }
        return context.isEmpty ? prompt : prompt + "\n\n" + context
    }
}

func providerErrorMessage(_ error: any Error) -> String {
    switch error {
    case ProviderError.notAvailable: "This provider is not available. Configure it in Settings."
    case ProviderError.imagesNotSupported: "This provider cannot read images. Choose another provider."
    case ProviderError.http(let status, _): "The provider returned an HTTP \(status) error. Try again or check Settings."
    case ProviderError.processFailed(let code, _): "The provider CLI exited with code \(code). Check its installation and login in Settings."
    case ProviderError.malformedResponse: "The provider returned an unreadable response. Please try again."
    default: error.localizedDescription
    }
}
