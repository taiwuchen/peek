import AppKit
import Foundation
import PeekCore
import Synchronization
import Testing
@testable import PeekUI

struct Region: ScreenRegionCapturer {
    var capture = Capture(content: .image(Data([1, 2, 3])), anchor: nil, sourceBundleID: "test.app")
    func captureRegion() async throws -> Capture { capture }
}

private actor ControlledRegion: ScreenRegionCapturer {
    private var continuation: CheckedContinuation<Capture, Error>?
    var isWaiting: Bool { continuation != nil }
    func captureRegion() async throws -> Capture {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }
    func finish(_ result: Result<Capture, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

struct TestProvider: AIProvider {
    var id: ProviderID = .anthropicAPI
    var displayName: String = "Test"
    var supportsImages: Bool = true
    var listModels: @Sendable () async throws -> [AIModel] = { [AIModel(id: "test-model", displayName: "Test model")] }
    var respond: @Sendable (AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> = { request in
        AsyncThrowingStream { continuation in
            continuation.yield(.text("Answer: " + (request.messages.last?.text ?? "")))
            continuation.finish()
        }
    }
    func availability() async -> ProviderAvailability { .ready }
    func models() async throws -> [AIModel] { try await listModels() }
    func stream(_ request: AIRequest) -> AsyncThrowingStream<AIStreamEvent, Error> { respond(request) }
}

@MainActor
func waitUntil(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(3)
    while !(await condition()) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
    #expect(await condition())
}

@MainActor
func makeSession(provider: TestProvider = TestProvider(), region: any ScreenRegionCapturer = Region(),
                 settings: AppSettings = AppSettings()) -> AskSession {
    let defaults = UserDefaults(suiteName: "PeekUITests.\(UUID())")!
    let store = UserDefaultsSettingsStore(defaults: defaults)
    store.save(settings)
    return AskSession(regionCapturer: region, providers: [provider], settingsStore: store)
}

@Test @MainActor func captureAutomaticallySendsSelectedModeAndFollowUpsCarryHistory() async throws {
    let requests = Mutex<[AIRequest]>([])
    let mode = PromptMode(name: "Translate", prompt: "Translate this into French")
    let session = makeSession(provider: TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Translated answer")); $0.finish() }
    }), settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.map(\.text) == [mode.prompt, "Translated answer"])
    #expect(session.messages.first?.captures == [Region().capture])
    let originalHistory = session.messages
    session.question = "What does the last word mean?"
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = requests.withLock { $0 }
    #expect(sent.count == 2)
    #expect(Array(sent[1].messages.dropLast()) == originalHistory)
    #expect(sent[1].messages.last?.text == "What does the last word mean?")
    #expect(session.messages.count == 4)
    #expect(session.question.isEmpty)
}

@Test @MainActor func providerAndModelStayWithTheConversationAcrossRetriesAndFollowUps() async throws {
    let store = UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: "PeekUITests.\(UUID())")!)
    store.save(AppSettings(provider: .anthropicAPI, model: "original"))
    let requests = Mutex<[AIRequest]>([])
    let original = TestProvider(id: .anthropicAPI, respond: { request in
        let attempt = requests.withLock { $0.append(request); return $0.count }
        return AsyncThrowingStream {
            if attempt == 1 {
                $0.finish(throwing: ProviderError.http(status: 500, body: "failure"))
            } else {
                $0.yield(.text("Answer"))
                $0.finish()
            }
        }
    })
    let newRequests = Mutex<[AIRequest]>([])
    let replacement = TestProvider(id: .openAIAPI, respond: { request in
        newRequests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Answer")); $0.finish() }
    })
    let providers = [original, replacement]
    let session = AskSession(regionCapturer: Region(), providers: providers, settingsStore: store)
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.canRetry)
    store.save(AppSettings(provider: .openAIAPI, model: "replacement"))
    session.refreshSettings()
    session.retry()
    try await waitUntil { !session.isBusy }
    session.question = "Follow up"
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = requests.withLock { $0 }
    #expect(sent.map(\.model) == ["original", "original", "original"])
    #expect(sent.last?.messages.first?.captures == [Region().capture])
    #expect(newRequests.withLock { $0.isEmpty })

    let next = AskSession(regionCapturer: Region(), providers: providers, settingsStore: store)
    next.beginCapture()
    try await waitUntil { !next.isBusy }
    #expect(newRequests.withLock { $0.map(\.model) } == ["replacement"])
}

@Test @MainActor func additionalScreenshotRetainsEarlierScreenshotAndAnswers() async throws {
    let requests = Mutex<[AIRequest]>([])
    let session = makeSession(provider: TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Answer")); $0.finish() }
    }))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    let original = session.messages
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(Array(session.messages.prefix(2)) == original)
    #expect(session.messages.flatMap(\.captures).count == 2)
    #expect(session.messages.count == 4)
    let sent = requests.withLock { $0 }
    #expect(sent.last?.messages.count == 3)
    #expect(sent.last?.messages.flatMap(\.captures).count == 2)
}

@Test @MainActor func toolStepsKeepTheirOrderAndLiveStepEndsWhenTextResumes() async throws {
    let (stream, continuation) = AsyncThrowingStream<AIStreamEvent, Error>.makeStream()
    let session = makeSession(provider: TestProvider(respond: { _ in stream }))
    session.beginCapture()
    try await waitUntil { session.isStreaming }
    continuation.yield(.activity(AIActivity(id: "a", kind: .searchingWeb)))
    continuation.yield(.activity(AIActivity(id: "b", kind: .readingFiles, detail: "notes.txt")))
    continuation.yield(.activity(AIActivity(id: "a", kind: .searchingWeb, detail: "swift")))
    try await waitUntil { session.pendingSteps.first?.detail == "swift" }
    #expect(session.pendingSteps.map(\.id) == ["a", "b"])
    #expect(session.liveStep?.id == "b")
    continuation.yield(.text("Let me search."))
    try await waitUntil { session.liveStep == nil }
    continuation.yield(.activity(AIActivity(id: "c", kind: .searchingWeb)))
    try await waitUntil { session.liveStep?.id == "c" }
    continuation.yield(.text("Found it."))
    continuation.finish()
    try await waitUntil { !session.isStreaming }
    let answer = try #require(session.messages.last)
    #expect(answer.text == "Let me search.\n\nFound it.")
    #expect(session.steps[answer.id]?.map(\.id) == ["a", "b", "c"])
    #expect(session.liveStep == nil)
}

@Test @MainActor func streamingRejectsOverlappingSubmitsAndCapturesAndStopRetainsPartialAnswer() async throws {
    let (stream, continuation) = AsyncThrowingStream<AIStreamEvent, Error>.makeStream()
    let cancelled = Mutex(false)
    continuation.onTermination = { reason in
        if case .cancelled = reason { cancelled.withLock { $0 = true } }
    }
    let session = makeSession(provider: TestProvider(respond: { _ in stream }))
    session.beginCapture()
    try await waitUntil { session.isStreaming }
    continuation.yield(.text("First"))
    try await waitUntil { session.messages.last?.text == "First" }
    session.question = "Follow up"
    session.send()
    session.beginCapture()
    #expect(session.messages.count == 2)
    #expect(session.question == "Follow up")
    session.stop()
    continuation.yield(.text(" stale"))
    try await waitUntil { cancelled.withLock { $0 } }
    #expect(session.messages.last?.text == "First")
    #expect(session.responseNotes[session.messages.last!.id] == "Stopped")
    #expect(session.canRetry)
    #expect(!session.isBusy)
}

@Test @MainActor func retryReplacesOnlyIncompleteAnswerWithoutDuplicatingUserTurn() async throws {
    let requests = Mutex<[AIRequest]>([])
    let session = makeSession(provider: TestProvider(respond: { request in
        let attempt = requests.withLock { $0.append(request); return $0.count }
        return AsyncThrowingStream {
            if attempt == 2 {
                $0.yield(.text("Incomplete"))
                $0.finish(throwing: ProviderError.http(status: 500, body: "failure"))
            } else {
                $0.yield(.text("Complete"))
                $0.finish()
            }
        }
    }))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    let original = session.messages
    session.question = "Follow up"
    session.send()
    try await waitUntil { !session.isBusy }
    #expect(session.canRetry)
    let failedID = try #require(session.messages.last?.id)
    #expect(session.responseNotes[failedID] == "Incomplete response")
    session.retry()
    try await waitUntil { !session.isBusy }
    let sent = requests.withLock { $0 }
    #expect(sent[1].messages == sent[2].messages)
    #expect(Array(session.messages.prefix(2)) == original)
    #expect(session.messages.count == 4)
    #expect(session.messages.last?.text == "Complete")
    #expect(session.messages.last?.id == failedID)
    #expect(session.responseNotes[failedID] == nil)
    #expect(!session.canRetry)
}

@Test @MainActor func cancelledAndFailedCapturesPreserveHistoryAndDraft() async throws {
    let region = ControlledRegion()
    let session = makeSession(region: region)
    session.beginCapture()
    try await waitUntil { await region.isWaiting }
    await region.finish(.success(Region().capture))
    try await waitUntil { !session.isBusy }
    let history = session.messages
    session.question = "Draft follow up"
    session.beginCapture()
    try await waitUntil { await region.isWaiting }
    await region.finish(.failure(CaptureError.cancelled))
    try await waitUntil { !session.isBusy }
    #expect(session.messages == history)
    #expect(session.inputError == nil)
    session.beginCapture()
    try await waitUntil { await region.isWaiting }
    await region.finish(.failure(CaptureError.screenRecordingPermissionDenied))
    try await waitUntil { !session.isBusy }
    #expect(session.messages == history)
    #expect(session.question == "Draft follow up")
    #expect(session.needsScreenRecordingPermission)
    #expect(session.inputError?.contains("Screen Recording") == true)
}

@Test @MainActor func cancelledInitialCaptureDoesNotPresentPanel() async throws {
    let region = ControlledRegion()
    let session = makeSession(region: region)
    var presented = false
    session.onPresent = { presented = true }
    session.beginCapture()
    try await waitUntil { await region.isWaiting }
    await region.finish(.failure(CaptureError.cancelled))
    try await waitUntil { !session.isBusy }
    #expect(!presented)
    #expect(session.messages.isEmpty)
    #expect(session.inputError == nil)
}

@Test @MainActor func cancelStopsStreamKeepsPartialAnswerAndIgnoresLateDeltas() async throws {
    let (stream, continuation) = AsyncThrowingStream<AIStreamEvent, Error>.makeStream()
    let cancelled = Mutex(false)
    continuation.onTermination = { reason in
        if case .cancelled = reason { cancelled.withLock { $0 = true } }
    }
    let session = makeSession(provider: TestProvider(respond: { _ in stream }))
    session.beginCapture()
    try await waitUntil { session.isStreaming }
    continuation.yield(.text("Old answer"))
    try await waitUntil { session.messages.count == 2 }
    session.cancel()
    #expect(!session.isBusy)
    continuation.yield(.text(" stale"))
    try await waitUntil { cancelled.withLock { $0 } }
    try await Task.sleep(for: .milliseconds(10))
    #expect(session.messages.last?.text == "Old answer")
}

@Test @MainActor func cancelAndStopIgnoreCaptureThatCompletesAfterCancellation() async throws {
    for cancel in [false, true] {
        let region = ControlledRegion()
        let session = makeSession(region: region)
        var presented = false
        session.onPresent = { presented = true }
        session.beginCapture()
        try await waitUntil { await region.isWaiting }
        if cancel { session.cancel() } else { session.stop() }
        await region.finish(.success(Region().capture))
        try await Task.sleep(for: .milliseconds(10))
        #expect(session.messages.isEmpty)
        #expect(!session.isBusy)
        #expect(!presented)
    }
}

@Test @MainActor func modeSelectionPersistsAndReloadsSettingsBeforeCapture() async throws {
    let defaults = UserDefaults(suiteName: "PeekUIModes.\(UUID())")!
    let store = UserDefaultsSettingsStore(defaults: defaults)
    let explain = PromptMode(name: "Explain", prompt: "Explain this")
    let translate = PromptMode(name: "Translate", prompt: "Translate this")
    store.save(AppSettings(modes: [explain, translate], selectedModeID: explain.id))
    let session = AskSession(regionCapturer: Region(), providers: [TestProvider()], settingsStore: store)
    session.selectMode(translate.id)
    #expect(store.load().selectedModeID == translate.id)
    var settings = store.load()
    settings.modes[1].prompt = "Translate into French"
    store.save(settings)
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.first?.text == "Translate into French")
    #expect(session.modes[1].prompt == "Translate into French")
}

@Test @MainActor func missingModeShowsSettingsActionWithoutCapturing() {
    let session = makeSession(settings: AppSettings(modes: []))
    session.beginCapture()
    #expect(!session.isBusy)
    #expect(session.messages.isEmpty)
    #expect(session.inputError?.contains("Add a named mode in Settings") == true)
}

@Test @MainActor func panelPersistsOnEscapeAndDeactivationAndPreservesPosition() async throws {
    let session = makeSession()
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    let history = session.messages
    let panel = AnswerPanel(session: session, openSettings: {})
    var closed = 0
    panel.onClose = { closed += 1 }
    defer { panel.close() }
    #expect(!panel.styleMask.contains(.titled))
    #expect(panel.standardWindowButton(.closeButton) == nil)
    #expect(panel.styleMask.contains(.resizable))
    #expect(!panel.hidesOnDeactivate)
    panel.present(anchor: nil)
    panel.setFrameOrigin(CGPoint(x: 70, y: 80))
    let movedFrame = panel.frame
    panel.cancelOperation(nil)
    panel.resignKey()
    #expect(panel.isVisible)
    #expect(session.messages == history)
    panel.present(anchor: CGRect(x: 900, y: 500, width: 100, height: 100))
    #expect(panel.frame == movedFrame)
    panel.close()
    #expect(!panel.isVisible)
    #expect(closed == 1)
    #expect(session.messages == history)
}

@Test @MainActor func eachCaptureOpensItsOwnWindowAndCancelledCapturesLeaveNone() async throws {
    let region = ControlledRegion()
    let defaults = UserDefaults(suiteName: "PeekUIController.\(UUID())")!
    let store = UserDefaultsSettingsStore(defaults: defaults)
    store.save(AppSettings())
    let continuations = Mutex<[AsyncThrowingStream<AIStreamEvent, Error>.Continuation]>([])
    let controller = AppController(regionCapturer: region, providers: [TestProvider(respond: { _ in
        AsyncThrowingStream { continuation in continuations.withLock { $0.append(continuation) } }
    })], settingsStore: store, credentials: InMemoryCredentialStore())
    defer { controller.conversations.forEach { $0.close() } }
    controller.askRegion()
    controller.askRegion()
    #expect(controller.conversations.count == 1)
    try await waitUntil { await region.isWaiting }
    await region.finish(.failure(CaptureError.cancelled))
    try await waitUntil { controller.conversations.isEmpty }

    controller.askRegion()
    try await waitUntil { await region.isWaiting }
    await region.finish(.success(Region().capture))
    let first = try #require(controller.conversations.first)
    try await waitUntil { first.isVisible && first.session.isStreaming }

    controller.askRegion()
    #expect(controller.conversations.count == 2)
    try await waitUntil { await region.isWaiting }
    await region.finish(.success(Region().capture))
    let second = try #require(controller.conversations.last)
    try await waitUntil { second.isVisible }
    #expect(second !== first)
    #expect(second.session !== first.session)
    #expect(first.session.isStreaming)

    first.close()
    #expect(controller.conversations == [second])
    continuations.withLock { $0.forEach { $0.finish() } }
}

@Test @MainActor func importedScreenshotsWaitInDraftAndSendWithModePromptAndText() async throws {
    let requests = Mutex<[AIRequest]>([])
    let mode = PromptMode(name: "Translate", prompt: "Translate this into French")
    let session = makeSession(provider: TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Translated answer")); $0.finish() }
    }), settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    let history = session.messages
    let images = [Data([4, 5, 6]), Data([7, 8, 9])]
    session.addAttachments(images.map(Capture.Content.image))
    #expect(session.messages == history)
    #expect(session.draft.map(\.content) == images.map(Capture.Content.image))
    #expect(!session.isBusy)
    #expect(requests.withLock { $0.count } == 1)
    session.question = "My next question"
    session.send()
    try await waitUntil { !session.isBusy }
    #expect(Array(session.messages.prefix(2)) == history)
    #expect(session.messages.count == 4)
    #expect(session.messages[2].text == mode.prompt + "\n\nMy next question")
    #expect(session.messages[2].captures.map(\.content) == images.map(Capture.Content.image))
    #expect(session.draft.isEmpty)
    #expect(session.question.isEmpty)
    let sent = requests.withLock { $0 }
    #expect(sent.count == 2)
    #expect(Array(sent[1].messages.prefix(2)) == history)
    #expect(sent[1].messages.flatMap(\.captures).count == 3)
    #expect(sent[1].messages.last?.text == mode.prompt + "\n\nMy next question")
}

@Test @MainActor func screenshotImportWhileStreamingFillsDraftAndRejectsInvalidMode() async throws {
    let (stream, continuation) = AsyncThrowingStream<AIStreamEvent, Error>.makeStream()
    defer { continuation.finish() }
    let session = makeSession(provider: TestProvider(respond: { _ in stream }))
    session.beginCapture()
    try await waitUntil { session.isStreaming }
    continuation.yield(.text("Partial"))
    try await waitUntil { session.messages.last?.text == "Partial" }
    let history = session.messages
    session.addAttachments([.image(Data([2]))])
    #expect(session.messages == history)
    #expect(session.draft.map(\.content) == [.image(Data([2]))])
    #expect(session.inputError == nil)
    #expect(session.isStreaming)
    #expect(!session.canSend)
    session.stop()
    let invalid = makeSession(settings: AppSettings(modes: []))
    invalid.addAttachments([.image(Data([1]))])
    #expect(invalid.messages.isEmpty)
    #expect(invalid.draft.isEmpty)
    #expect(!invalid.isBusy)
    #expect(invalid.inputError?.contains("named mode") == true)
}

@Test @MainActor func pastedImagesWithoutCaptureSendAsOneMessageWithModePrompt() async throws {
    let requests = Mutex<[AIRequest]>([])
    let mode = PromptMode(name: "Explain", prompt: "Explain this")
    let session = makeSession(provider: TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Answer")); $0.finish() }
    }), settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.addAttachments([.image(Data([1]))])
    session.addAttachments([.image(Data([2]))])
    #expect(session.messages.isEmpty)
    #expect(session.draft.count == 2)
    #expect(requests.withLock { $0.isEmpty })
    session.question = "Compare them"
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = try #require(requests.withLock { $0.first })
    #expect(requests.withLock { $0.count } == 1)
    #expect(sent.messages.count == 1)
    #expect(sent.messages.last?.text == "Explain this\n\nCompare them")
    #expect(sent.messages.last?.captures.map(\.content) == [.image(Data([1])), .image(Data([2]))])
    #expect(session.messages.count == 2)
    #expect(session.draft.isEmpty)
}

@Test @MainActor func blankModeNameCannotCapture() {
    let mode = PromptMode(name: " \n", prompt: "Explain")
    let session = makeSession(settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.beginCapture()
    #expect(!session.isBusy)
    #expect(session.messages.isEmpty)
    #expect(session.inputError?.contains("named mode") == true)
}

@Test(arguments: ["", " \n\t"]) @MainActor
func blankPromptAutomaticallySendsOnlyTheScreenshot(prompt: String) async throws {
    let mode = PromptMode(name: "Screenshot", prompt: prompt)
    let session = makeSession(settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.inputError == nil)
    #expect(session.draft.isEmpty)
    #expect(session.messages.map(\.role) == [.user, .assistant])
    #expect(session.messages.first?.text == "")
    #expect(session.messages.first?.captures == [Region().capture])
}

@Test(arguments: ["", "Focus on the error"]) @MainActor
func blankPromptWaitsForContextAndSendsOnlyTypedText(context: String) async throws {
    let mode = PromptMode(name: "Screenshot", prompt: " \n", waitsForContext: true)
    let session = makeSession(settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.isEmpty)
    #expect(session.draft == [Region().capture])
    #expect(session.canSend)
    session.question = "  \(context)  "
    session.send()
    try await waitUntil { !session.isBusy }
    let user = try #require(session.messages.first)
    #expect(user.text == context)
    #expect(user.captures == [Region().capture])
    #expect(session.addedContext[user.id] == (context.isEmpty ? nil : context))
    #expect(session.draft.isEmpty)
}

@Test @MainActor func zeroDeltaFailureDoesNotSendEmptyAssistantInNextRequest() async throws {
    let requests = Mutex<[AIRequest]>([])
    let session = makeSession(provider: TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.finish(throwing: ProviderError.malformedResponse("Empty")) }
    }))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.count == 1)
    session.question = "Follow up"
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = requests.withLock { $0 }
    #expect(sent.count == 2)
    #expect(sent[1].messages.count == 2)
    #expect(sent[1].messages.allSatisfy { $0.role == .user })
    #expect(sent[1].messages.first?.captures == [Region().capture])
}

@Test @MainActor func waitingModeHoldsCaptureUntilSendWithPromptTextAndAttachments() async throws {
    let requests = Mutex<[AIRequest]>([])
    let mode = PromptMode(name: "Explain", prompt: "Explain this", waitsForContext: true)
    let session = makeSession(provider: TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Answer")); $0.finish() }
    }), settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    var presented = 0
    session.onPresent = { presented += 1 }
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.isEmpty)
    #expect(session.draft == [Region().capture])
    #expect(session.latestCapture == Region().capture)
    #expect(presented == 1)
    #expect(session.canSend)
    let notes = Capture.Content.text(name: "notes.txt", text: "Context")
    session.addAttachments([.image(Data([4])), notes])
    session.removeDraftAttachment(at: 1)
    #expect(session.draft.map(\.content) == [Region().capture.content, notes])
    #expect(requests.withLock { $0.isEmpty })
    let draft = session.draft
    session.removeDraftAttachment(at: 1)
    session.removeDraftAttachment(at: 0)
    session.question = "Only text"
    #expect(session.canSend)
    session.addAttachments(draft.map(\.content))
    session.question = "  Focus on the error  "
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = try #require(requests.withLock { $0.first })
    let user = try #require(sent.messages.last)
    #expect(user.text == "Explain this\n\nFocus on the error")
    #expect(user.captures.map(\.content) == [Region().capture.content, notes])
    #expect(session.addedContext[user.id] == "Focus on the error")
    #expect(session.draft.isEmpty)
    #expect(session.question.isEmpty)
    #expect(session.messages.count == 2)
}

@Test @MainActor func waitingModeHoldsAttachmentsAddedWhileStreamingAndSendsPromptAlone() async throws {
    let (stream, continuation) = AsyncThrowingStream<AIStreamEvent, Error>.makeStream()
    let requests = Mutex<[AIRequest]>([])
    let mode = PromptMode(name: "Explain", prompt: "Explain this", waitsForContext: true)
    let session = makeSession(provider: TestProvider(respond: { request in
        let count = requests.withLock { $0.append(request); return $0.count }
        return count == 1 ? stream : AsyncThrowingStream { $0.yield(.text("Second")); $0.finish() }
    }), settings: AppSettings(modes: [mode], selectedModeID: mode.id))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    session.send()
    try await waitUntil { session.isStreaming }
    session.addAttachments([.image(Data([5]))])
    #expect(session.draft.count == 1)
    #expect(session.inputError == nil)
    #expect(!session.canSend)
    continuation.yield(.text("First"))
    continuation.finish()
    try await waitUntil { !session.isBusy }
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = requests.withLock { $0 }
    #expect(sent.count == 2)
    #expect(sent[0].messages.last?.text == "Explain this")
    #expect(sent[1].messages.last?.text == "Explain this")
    #expect(sent[1].messages.last?.captures.map(\.content) == [.image(Data([5]))])
    #expect(session.addedContext.isEmpty)
}

@Test @MainActor func pendingDraftKeepsItsModeWhenAnotherConversationChangesSelection() async throws {
    let requests = Mutex<[AIRequest]>([])
    let review = PromptMode(name: "Review", prompt: "Review this", waitsForContext: true)
    let translate = PromptMode(name: "Translate", prompt: "Translate this")
    let store = UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: "PeekUITests.\(UUID())")!)
    store.save(AppSettings(modes: [review, translate], selectedModeID: review.id))
    let session = AskSession(regionCapturer: Region(), providers: [TestProvider(respond: { request in
        requests.withLock { $0.append(request) }
        return AsyncThrowingStream { $0.yield(.text("Answer")); $0.finish() }
    })], settingsStore: store)
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    var settings = store.load()
    settings.selectedModeID = translate.id
    store.save(settings)
    session.refreshSettings()
    #expect(session.selectedMode == review)
    session.addAttachments([.image(Data([6]))])
    #expect(session.draft.count == 2)
    #expect(requests.withLock { $0.isEmpty })
    session.send()
    try await waitUntil { !session.isBusy }
    let sent = try #require(requests.withLock { $0.first })
    #expect(sent.messages.last?.text == "Review this")
    #expect(sent.messages.last?.captures.count == 2)
    #expect(session.selectedMode == translate)
}

@Test @MainActor func draftDisplaysOriginalModeThroughEditsAndDeletionUntilExplicitlyChanged() async throws {
    let review = PromptMode(name: "Review", prompt: "Review this")
    let translate = PromptMode(name: "Translate", prompt: "Translate this")
    let store = UserDefaultsSettingsStore(defaults: UserDefaults(suiteName: "PeekUITests.\(UUID())")!)
    var settings = AppSettings(modes: [review, translate], selectedModeID: review.id)
    store.save(settings)
    let session = AskSession(regionCapturer: Region(), providers: [TestProvider()], settingsStore: store)
    session.addAttachments([.image(Data([1]))])
    settings.modes[0].name = "Summarize"
    settings.modes[0].prompt = "Summarize this"
    store.save(settings)
    session.refreshSettings()
    #expect(session.selectedMode == review)

    settings.modes = [translate]
    settings.selectedModeID = translate.id
    store.save(settings)
    session.refreshSettings()
    #expect(session.selectedMode == review)
    #expect(session.modes == [translate])
    session.selectMode(translate.id)
    #expect(session.selectedMode == translate)
    session.send()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.first?.text == translate.prompt)
}
