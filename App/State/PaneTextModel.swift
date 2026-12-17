import Foundation
import Observation
import TmuxPadCore

/// Лист «Выделить текст» (§3.5): текст pane через `capture`. При «Обновить» прежний текст
/// остаётся на экране, пока не придёт новый.
@MainActor
@Observable
final class PaneTextModel {
    /// `nil` — текст ещё ни разу не пришёл.
    private(set) var text: String?
    private(set) var isLoading = false
    private(set) var errorMessage: String?

    private let fetch: @MainActor () async throws -> String

    /// `fetch` — `SessionActions.capture` для сессии.
    init(fetch: @escaping @MainActor () async throws -> String) {
        self.fetch = fetch
    }

    /// Повторный вызов во время загрузки ничего не делает.
    func reload() async {
        guard !isLoading else {
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            text = try await fetch()
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Скрипт старше версии 4 не знает `capture` и отвечает `usage` с кодом 2.
    static func message(for error: Error) -> String {
        if case let HostError.badRequest(message) = error, message.hasPrefix("usage:") {
            return "Скрипт на сервере устарел. Обновите его: Настройки → сервер → «Подготовить сервер»."
        }
        return userText(error)
    }
}
