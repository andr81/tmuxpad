import Foundation
import Testing
import TmuxPadCore
@testable import TmuxPad

@MainActor
struct PaneTextModelTests {
    @Test func loadsText() async {
        let model = PaneTextModel { "$ ls\nREADME.md" }
        #expect(model.text == nil)
        await model.reload()
        #expect(model.text == "$ ls\nREADME.md")
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    /// Ошибка «Обновить» не стирает уже показанный текст.
    @Test func failedReloadKeepsText() async {
        let fail = FailSwitch()
        let model = PaneTextModel {
            if fail.on {
                throw HostError.noSession
            }
            return "old"
        }
        await model.reload()
        fail.on = true
        await model.reload()
        #expect(model.text == "old")
        #expect(model.errorMessage == userText(HostError.noSession))
    }

    /// Скрипт версии 3 не знает `capture`: `usage` с кодом 2.
    @Test func oldScriptAsksToUpdate() async {
        let model = PaneTextModel { throw HostError.badRequest("usage: tmuxpad-host.sh version | list") }
        await model.reload()
        #expect(model.text == nil)
        #expect(model.errorMessage?.contains("Подготовить сервер") == true)
    }

    @Test func otherBadRequestIsShownAsIs() {
        let error = HostError.badRequest("bad session name: x")
        #expect(PaneTextModel.message(for: error) == userText(error))
    }

    @Test func captureWithoutServerThrows() async throws {
        let env = try AppEnvironment.inMemory()
        await #expect(throws: AppError.serverMissing) {
            try await env.actions.capture(OpenSessionKey(serverID: UUID(), name: "api"))
        }
    }
}

@MainActor
private final class FailSwitch {
    var on = false
}
