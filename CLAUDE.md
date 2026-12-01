# Meepo — Project Rules

## Custom Commands

- `/plan` — планирование перед реализацией (исследование → архитектура → фазы)
- `/investigate` — структурированная отладка бага (root cause → fix → verify)
- `/simplify` — code review: reuse, quality, efficiency (встроен)
- `/qa` — QA-тестирование через браузер/симулятор
- `/security` — аудит безопасности (OWASP)
- `/deliver` — проверка, тесты, коммит, push, CI, деплой (только по явной просьбе; не `/ship` — тот встроен в Claude Code и перекрывает команду проекта)
- `/retro` — ретроспектива сессии
- `/sync` — актуализация memory
- `/updates` — проверка обновлений Claude Code / Anthropic

Subagents: `code-reviewer`, `security-auditor`.

## Workflow

**Think → Plan → Build → Review → Ship**

1. Перед большой задачей: `/plan`
2. Реализация по фазам
3. После кода: `/simplify` или `code-reviewer`
4. Если баг: `/investigate`
5. Перед push: `/deliver`
6. В конце дня: `/retro`

## Spec

Полное ТЗ: [`SPEC.md`](SPEC.md). Модули собираются строго по порядку (раздел 6), каждый: `/plan` → подтверждение → реализация → `/qa` → `/deliver` → `/sync`.

## Stack

- Swift + SwiftUI, macOS 14+ (`MenuBarExtra` для строки меню)
- SwiftTerm — встроенные терминалы
- SQLite через GRDB
- Локальный HTTP-сервер на `127.0.0.1` (Network.framework) — приём событий хуков
- WidgetKit — виджет (последний модуль)
- Внешние CLI: `claude`, `git`, `gh`, `ssh`, `docker`

## Build

Проект описан в `project.yml` (XcodeGen); `Meepo.xcodeproj` генерируется и не коммитится.

- Генерация: `xcodegen generate` (после изменения `project.yml` или добавления файлов)
- Сборка: `xcodebuild -project Meepo.xcodeproj -scheme Meepo -skipPackagePluginValidation -derivedDataPath .build/check build`
- Тесты: `xcodebuild -project Meepo.xcodeproj -scheme Meepo -destination 'platform=macOS,arch=arm64' -skipPackagePluginValidation -derivedDataPath .build/check test`
- `-derivedDataPath .build/check` обязателен: рабочий meepo пользователя запускается из DerivedData Debug, сборка туда подменяет его
- Рабочий meepo: `scripts/install.sh` — сборка в `.build/install`, копия в `~/Applications/Meepo.app` (на неё ведёт Dock), перезапуск. Из DerivedData не запускать: его чистят целиком
- Перед push (и как check проекта в meepo): `scripts/check.sh` — тесты мода и ключевые классы, ~20 с; весь набор — перед релизом
- Evals скиллов мода: `Meepo/Resources/MeepoMod/evals/README.md`
- `-skipPackagePluginValidation` — у SwiftTerm build-плагин (генерирует build info); в Xcode GUI нажать «Trust & Enable»
- SwiftTerm содержит Metal-шейдеры: один раз `xcodebuild -downloadComponent MetalToolchain`
- `claude` запускается через `$SHELL -l -i -c` — чтобы подхватить PATH из `.zshrc` (nvm)
- База: `~/.meepo/meepo.sqlite` (миграции в `Meepo/Storage/AppDatabase.swift`)
- Цвета — только через `Meepo/Design/Tokens.swift`

## Deploy

- Для себя: `scripts/install.sh`. Запущенный Meepo сам ставит сборку по RESTART в status bar (ждёт работающих агентов, сессии возвращаются). Из терминала вне Meepo — `MEEPO_INSTALL_NOW=1 scripts/install.sh`
- Релиз для всех — только по явной просьбе: сначала dry run `release.yml` (workflow_dispatch), потом тег `vX.Y.Z`

## Направление (30.11.2026, обсуждается — код ещё не начат)

- Пользователь Meepo — инженер (как автор: AI engineer, держит бэкенд), ведущий много проектов параллельно. Не позиционировать «для продуктовых людей/фаундеров» — отвергнуто. «Все сессии в одном окне» уже есть у Anthropic desktop, cmux, Conductor — не фишка.
- Боли, вокруг которых строим: (1) вернулся после обеда/переключения — за 30 с видно, что в каждой сессии и что правда сделано (проверено: тесты/CI/закоммичено), а не «Claude сказал готово»; (2) дорожка задачи до конца: код → push → CI → деплой → проверка на проде → ответ просившему, со следующим шагом-кнопкой; (3) проверка после деплоя как человек (Playwright + логи docker + сравнение с прошлым деплоем «не стало хуже»).
- Тяжёлое не на Mac: проверки после деплоя — последний шаг CI на сервере пользователя (свой раннер + docker), Meepo только показывает отчёт. Сначала замерить, сколько ест сам Meepo (`LagLog`).
- Открытый вопрос к пользователю: раннер — GitHub Actions или GitLab CI, деплой через `docker compose`? Архитектуру фаз отдать `frontier` (только чтение).

## Conventions

- Коммиты на английском: feat/fix/chore prefix; коммит/push — только по явной просьбе
- UI на английском (решение 2026-09-23); шрифты — `Fonts` в `Meepo/Design/Tokens.swift`: TT Commons (или системный), JetBrains Mono для цифр и кода. Подписи в обычном регистре, без капса и разрядки, веса 400–500 (unslop, 2026-12-01). Общение с пользователем — по-русски
- Следуй правилам из `~/.claude/CLAUDE.md` (simplicity, surgical changes)
