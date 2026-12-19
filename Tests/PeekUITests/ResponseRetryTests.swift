import PeekCore
import Synchronization
import Testing
@testable import PeekUI

@Test(arguments: [
    [], [.text("")], [.text("  "), .text("\n\t")], [.activity(AIActivity(id: "1", kind: .searchingWeb))],
] as [[AIStreamEvent]])
@MainActor func responseWithoutAnswerIsRetryable(events: [AIStreamEvent]) async throws {
    let session = makeSession(provider: TestProvider(respond: { _ in
        AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }))
    session.question = "Question"
    session.send()
    try await waitUntil { !session.isBusy }
    #expect(session.messages.map(\.role) == [.user])
    #expect(session.responseError?.contains("no answer") == true)
    #expect(session.canRetry)
    #expect(session.pendingSteps.isEmpty)
    #expect(session.liveStep == nil)
}

@Test @MainActor func retrySurvivesDraftChangesAndResendsOnlyTheOriginalRequest() async throws {
    let requests = Mutex<[AIRequest]>([])
    let session = makeSession(provider: TestProvider(respond: { request in
        let attempt = requests.withLock { $0.append(request); return $0.count }
        return AsyncThrowingStream { continuation in
            if attempt == 1 {
                continuation.finish(throwing: ProviderError.http(status: 500, body: "failure"))
            } else {
                continuation.yield(.text("    "))
                continuation.yield(.text("answer"))
                continuation.finish()
            }
        }
    }))
    session.beginCapture()
    try await waitUntil { !session.isBusy }
    let error = try #require(session.responseError)
    session.reportInputError("Invalid attachment")
    #expect(session.inputError == "Invalid attachment")
    #expect(session.responseError == error)
    #expect(session.canRetry)

    session.addAttachments([.text(name: "notes.txt", text: "For later")])
    session.question = "Next question"
    let draft = session.draft
    #expect(session.inputError == nil)
    #expect(session.responseError == error)
    #expect(session.canRetry)

    session.retry()
    try await waitUntil { !session.isBusy }
    let sent = requests.withLock { $0 }
    try #require(sent.count == 2)
    #expect(sent[0].messages == sent[1].messages)
    #expect(session.messages.last?.text == "    answer")
    #expect(session.responseError == nil)
    #expect(!session.canRetry)
    #expect(session.draft == draft)
    #expect(session.question == "Next question")
}
