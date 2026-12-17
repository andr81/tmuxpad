# App Review notes (version 1.0)

Демо-сервер: AWS 617004614687, eu-west-1, VPC tmuxpad-review (теги Project=tmuxpad), только входящий 22, исходящий трафик закрыт. Пользователь с неугадываемым именем (оно есть только в заметках для ревьюера) пускается с любым SSH-ключом (AuthorizedKeysCommand); cron раз в 10 минут восстанавливает демо-проект.

```
TmuxPad is an SSH client for tmux sessions on the user's own Linux server. For the review we run a demo server: no password and no server-side setup are needed. The interface is in Russian; English meanings are in brackets.

1. On the welcome screen tap «Пропустить» (Skip).
2. Tap «Настройки» (Settings) at the bottom of the sidebar → «Ключи» (Keys) → «+» → «Создать» (Create), then «Создать» again.
3. Go back to «Настройки» → «Серверы» (Servers) → «+». Fill in: «Название» (Name): demo, «Адрес» (Address): 52.214.242.118, «Пользователь» (User): <demo user> (type it exactly). Leave the other fields as they are and tap «Сохранить» (Save).
4. Open the server and tap «Подготовить сервер» (Prepare server). When asked about the host key, tap «Доверять» (Trust). The checklist shows a warning for claude: the demo server has no AI agent installed, this is expected.
5. Close the settings, tap «+» (New session) in the sidebar, choose the project «demo», type any session name and tap «Создать» (Create). A terminal opens: a shell inside tmux on the server.
6. Terminal menu «⋯»: «Вставить» (Paste) pastes the clipboard into the terminal; «Выделить текст» (Select text) shows the session text to select, copy or share.

The demo server accepts any SSH key for the user "<demo user>", so the key created in step 2 works. The server is isolated and has no outbound network access.
```
