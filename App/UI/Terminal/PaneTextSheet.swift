import SwiftUI
import TmuxPadCore
import UIKit

/// «Выделить текст» из `[⋯]` (§3.5): текст pane из `capture` с системным выделением, кнопки
/// «Скопировать всё», «Поделиться» и «Обновить». Под tmux у SwiftTerm только экран, поэтому
/// текст с историей берётся с сервера.
struct PaneTextSheet: View {
    let key: OpenSessionKey

    @Environment(\.appEnvironment) private var env
    @Environment(\.dismiss) private var dismiss
    @Environment(TerminalAppearance.self) private var appearance
    @State private var model: PaneTextModel?
    @State private var copied = false

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(key.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
        .task {
            guard model == nil, let actions = env?.actions else {
                return
            }
            let key = key
            let model = PaneTextModel { try await actions.capture(key) }
            self.model = model
            await model.reload()
        }
    }

    @ViewBuilder
    private var content: some View {
        if let text = model?.text {
            if text.isEmpty {
                ContentUnavailableView("Пусто", systemImage: "text.alignleft", description: Text("В сессии нет текста."))
            } else {
                SelectableText(text: text, font: appearance.font.uiFont(size: appearance.fontSize))
                    .ignoresSafeArea(edges: .bottom)
            }
        } else if let message = model?.errorMessage {
            ContentUnavailableView {
                Label("Не удалось получить текст", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Повторить") { reload() }
            }
        } else {
            ProgressView()
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Готово") { dismiss() }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if model?.isLoading == true, model?.text != nil {
                ProgressView()
            } else {
                Button("Обновить", systemImage: "arrow.clockwise") { reload() }
                    .disabled(model == nil)
            }
            if let text = model?.text, !text.isEmpty {
                ShareLink(item: text)
                Button(copied ? "Скопировано" : "Скопировать всё", systemImage: copied ? "checkmark" : "doc.on.doc") {
                    UIPasteboard.general.string = text
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                }
            }
        }
        if let message = model?.errorMessage, model?.text != nil {
            // ошибка «Обновить» при уже показанном тексте: текст остаётся, причина — внизу
            ToolbarItem(placement: .bottomBar) {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func reload() {
        guard let model else {
            return
        }
        Task { await model.reload() }
    }
}

/// `UITextView` только для чтения: системное выделение, лупа и меню «Скопировать»/«Поделиться».
/// Новый текст прокручивается в конец: последнее в pane — внизу.
private struct SelectableText: UIViewRepresentable {
    let text: String
    let font: UIFont

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.alwaysBounceVertical = true
        view.dataDetectorTypes = []
        view.autocorrectionType = .no
        view.backgroundColor = .systemBackground
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 24, right: 8)
        view.accessibilityIdentifier = "paneText"
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if view.font != font {
            view.font = font
        }
        guard view.text != text else {
            return
        }
        view.text = text
        view.font = font
        // до первой раскладки размер текста неизвестен
        DispatchQueue.main.async {
            view.layoutIfNeeded()
            view.scrollRangeToVisible(NSRange(location: (view.text as NSString).length, length: 0))
        }
    }
}
