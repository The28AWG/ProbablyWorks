# Открытые задачи по агенту ProbablyWorks

Здесь остались только незакрытые вопросы. Завершённые задачи удалены из
рабочего списка: их описание, решения и проверки есть в истории git по этому
файлу. ID стабильны и не переиспользуются.

Статусы: **в работе**, **todo**, **частично**.

## Сводка

| ID | Приоритет | Статус | Тема |
|---|---|---|---|
| PW-017 | P1 | частично | Release, подпись и интеграционные проверки демона |
| PW-018 | P1 | частично | Семантический поиск по истории и файлам |
| PW-023 | P1 | частично | Подпись Android и имена приложений |
| PW-024 | P2 | частично | Временные исключения после обновления Flutter 3.50 |
| PW-025 | P2 | todo | Убрать dependency_overrides для equatable |
| PW-026 | P2 | частично | Динамический манифест возможностей устройства |
| PW-027 | P2 | todo | Разделение native/web приложения по пакетам |
| PW-028 | P2 | частично | Версии API OpenRouter и Decisions |

## P1

### PW-017. Release, подпись и интеграционные проверки демона

**Статус:** частично. Ядро, headless-демон, HTTP API, удалённый клиент, профили,
планировщик и упаковка уже есть. Открыты release- и интеграционные проверки.
Web выпускается отдельной статической сборкой, а также в дистрибутиве
«сервер + web»; статика не встраивается в бинарник.

**Открытые вопросы.**
- Snap-пакет не собран и не установлен на реальной системе: локальная сборка
  блокируется Ubuntu Pro, classic-режим требует ручной проверки Snap Store.
- Windows EXE и macOS DMG собираются в CI, но для публичного релиза нет
  подписи Authenticode и notarization macOS.
- Windows Credential Manager для демона подключён через FFI, но не проверен
  на реальной Windows-машине.
- Встроенного TLS нет. Нужно проверить инструкцию с SSH-туннелем, Caddy и
  nginx: SSE, таймауты, токен.
- Нет интеграционного теста планировщика после перезапуска демона. Сам прогон
  очереди настоящим агентом покрыт тестом `chat_session_e2e_test`; запуск
  демона без выполнения хода проверяется отдельно.
- Фоновый запускатель планировщика на Android и iOS (`workmanager`) не проверен
  на реальном устройстве: нужны сборка, выдача разрешений и ручная проверка
  доставки фоновой задачи.

**Критерии приёмки.**
- Пакет устанавливается и запускается на целевой ОС, подпись проверена.
- Планировщик выполняет отложенную задачу с настоящим агентом после
  перезапуска демона.
- Удалённое подключение описано и проверено без ослабления политики.
- Статический web-архив работает на хостинге без rewrite; bundled-вариант
  отдаёт web и API с одного origin, а `/api/**` остаётся под токеном.
- В bundled-дистрибутиве `server/` и `web/` лежат отдельно.

**Ссылки:** [DAEMON.md](DAEMON.md), [SECURITY.md](SECURITY.md),
[PACKAGING.md](PACKAGING.md), [SERVER_WEB.md](../web/SERVER_WEB.md).

### PW-018. Семантический поиск по истории и файлам

**Статус:** частично. FTS-поиск по всем чатам и проектам, `chat_history_search`
с `scope=chat|project|all` и саммари проекта уже работают.

**Открытый вопрос.** Как добавить поиск по смыслу, а не только по точным
словам: embeddings, хранение векторов и инкрементальная индексация.

**Решение:** семантический поиск отложен. Пути решения и рекомендуемая
последовательность собраны в [SEMANTIC_SEARCH.md](SEMANTIC_SEARCH.md).

**Что сделать.**
- Выбрать модель эмбеддингов и формат хранения векторов.
- Индексировать историю и файлы проекта инкрементально.
- Добавить поиск по смыслу в API и UI, не заменяя FTS.

**Критерии приёмки.**
- Агент находит решение из другого чата проекта по смыслу, а не только по
  совпадению слов.
- Индекс обновляется при новых сообщениях и правках, удаление чата очищает
  его векторы.
- Память и поиск не раздувают system prompt без ограничений.

**Файлы:** `packages/pw_agent/lib/agent/memory/`,
`packages/pw_agent/lib/core/data/chat_repository.dart`,
`docs/agent/SEMANTIC_SEARCH.md`.

### PW-023. Подпись Android и имена приложений

**Статус:** частично. Дополняет PW-017: там учтены Windows Authenticode и
notarization macOS, но не Android и не пользовательские имена.

**Сделано.**
- Release-подпись Android читается из `key.properties`, который CI создаёт из
  секретов; debug-ключ остаётся только как fallback без секретов, и такой APK
  в релиз не попадает.
- Отображаемые имена приведены к бренду `ProbablyWorks` (см.
  [IDENTITY_SPECIFICATION.md](../ui/IDENTITY_SPECIFICATION.md)): метка Android,
  ресурсы и имя окна Windows, имя окна Linux, `PRODUCT_NAME` и copyright
  macOS, `CFBundleName`/`CFBundleDisplayName` iOS. Имена пакетов используют
  слаг `probably-works`.

**Проблема.** Осталось подтвердить сборки и настроить секреты. Сборка с
настоящим ключом ещё не проверялась, а упаковку и имена нельзя проверить без
целевой ОС: кросс-компиляции нет. Имена, которые Fastforge выводит из `name` в
`pubspec.yaml` (`probably_works`), — каталог установки Windows, исполняемый
файл Linux и каталог AppImage — остаются техническими и видимыми для
пользователя.

**Что сделать.**
- Завести в репозитории секреты `ANDROID_KEYSTORE_BASE64`,
  `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS`, `ANDROID_KEY_PASSWORD`.
- Собрать release-APK, EXE и DMG и проверить имя в свойствах и в видимой
  части, а также подпись APK.
- Решить, приводить ли к бренду имена, выводимые Fastforge из `name` в
  `pubspec.yaml` (каталог установки Windows, исполняемый файл Linux, AppDir).
  Смена `name` — крупный рефакторинг импортов; делать только при явной
  необходимости.

**Критерии приёмки.**
- APK, EXE и DMG показывают правильное имя; в отображаемых метаданных нет
  `probably_works`.
- Release-APK подписан не debug-ключом; ключ и пароль не лежат в репозитории.
- PW-017 и PW-023 не противоречат друг другу по охвату платформ.

**Файлы:** `android/app/build.gradle.kts`,
`android/app/src/main/AndroidManifest.xml`, `windows/runner/Runner.rc`,
`windows/runner/main.cpp`, `windows/CMakeLists.txt`,
`linux/runner/my_application.cc`, `macos/Runner/Configs/AppInfo.xcconfig`,
`macos/packaging/dmg/make_config.yaml`, `ios/Runner/Info.plist`,
`tool/ci/check_bundle.dart`.

## P2

### PW-024. Временные исключения после обновления Flutter 3.50

**Статус:** частично. Каталог `**/l10n/generated/**` больше не исключён:
`flutter gen-l10n` в 3.50.2 генерирует делегаты `material_ui`, и
`flutter analyze` проходит без исключения. Осталась совместимость с
`markdown_widget`, который ещё собран на `package:flutter/material.dart`.

**Проблема.** `lib/app/locale/app_localization_delegates.dart` оставляет
`flutter_l10n.GlobalMaterialLocalizations.delegate` с `ignore`: он нужен
legacy-виджетам `package:flutter/material.dart`, в частности `SelectionArea`
внутри `markdown_widget 2.3.2+8`. По той же причине
`packages/app_ui/lib/src/widgets/app_markdown.dart` импортирует
`package:flutter/material.dart` и использует `MaterialUiCompatibilityBridge`
для чернил ссылок и картинок.

Отдельно `test/app/ui/read_file_view_test.dart` держит `GoldenFonts.load()` в
`setUpAll`: в Flutter 3.50 загрузка шрифта внутри `testWidgets` оставляет
отложенный кадр переразметки, и проверка инвариантов падает с «An animation is
still running even after the widget tree was disposed».

**Что сделать.**
- Когда `markdown_widget` перейдёт на `material_ui`, убрать legacy-импорт,
  `MaterialUiCompatibilityBridge`, отдельный legacy-делегат и связанные
  `ignore`.
- После исправления поведения загрузки шрифтов во Flutter вернуть
  `GoldenFonts.load()` в сами тесты либо оставить `setUpAll`, если он станет
  общим правилом, и удалить ссылку на эту задачу.

**Критерии приёмки.**
- В коде нет `ignore: deprecated_member_use` для legacy Material и
  `MaterialUiCompatibilityBridge`.
- `flutter analyze`, DCM и `flutter test` проходят без этих исключений.

**Файлы:** `analysis_options.yaml`,
`lib/app/locale/app_localization_delegates.dart`,
`packages/app_ui/lib/src/widgets/app_markdown.dart`,
`test/app/ui/read_file_view_test.dart`.

### PW-025. Убрать dependency_overrides для equatable

**Статус:** todo. Введено вместе с переходом на `equatable 3.0.0`.

**Проблема.** `xterm2 5.5.0` объявляет зависимость `equatable ^2.0.3`, но не
импортирует её. Чтобы использовать актуальный `equatable 3.0.0`, в корневом
`pubspec.yaml` добавлен `dependency_overrides: equatable: 3.0.0`. Override
обходит ограничение пакета: если будущий `xterm2` начнёт использовать
удалённый в 3.0.0 API, сборка сломается на компиляции.

Ломающие изменения `equatable 3.0.0` проект не затрагивают: `EquatableMixin`
нигде не используется, `EquatableConfig.stringify` не настраивается, а
сравнение классов по-прежнему учитывает `runtimeType`. Тесты проходят, но
override остаётся временным обходом, а не нормой.

**Что сделать.**
- Следить за релизами `xterm2`: когда он разрешит `equatable ^3.0.0` или
  удалит неиспользуемую зависимость, убрать `dependency_overrides`.
- При необходимости предложить пакету удалить неиспользуемый `equatable`.
- После удаления вернуть обычные ограничения `equatable: ^3.0.0` и проверить
  `flutter pub get`, `flutter analyze`, DCM и тесты.

**Альтернатива.** Взять `xterm2` за основу собственного форка терминального
пакета. Оригинальный `xterm` не обновлялся около двух лет, а полный набор
изменений `xterm2` относительно него не проверен независимо. Свой форк
позволяет убрать неиспользуемый `equatable`, зафиксировать исходный коммит и
контролировать состав патчей. Цена — сопровождение пакета: сравнить `xterm2` с
`xterm`, сохранить историю изменений, перенести тесты терминала и проверить
форк на всех целевых платформах. Пока форк не готов, действует текущий
`dependency_overrides`.

**Критерии приёмки.**
- В `pubspec.yaml` нет `dependency_overrides` для `equatable`.
- `flutter pub get` разрешает зависимости без override.
- `dart run tool/ci/check_dependencies.dart` не показывает override.
- Тесты и сборки проходят.

**Файлы:** `pubspec.yaml`, `pubspec.lock`,
`packages/pw_agent/pubspec.yaml`, `docs/agent/DEPENDENCIES.md`.

### PW-026. Динамический манифест возможностей устройства

**Статус:** частично. Манифест возможностей устройства реализован: клиент
присылает `capabilities` в рукопожатии, сервер хранит их в сессии и реестре
устройств, учитывает в push, SSE, REST-снимках чата и входящих и при
подтверждениях. Добавлены `capabilitiesRevision`, `PUT /client/capabilities`,
монотонная проверка ревизии, объединение живых сессий для адресного push и
перечитывание открытых карточек по смене ревизии. Осталось подключить
источники, которых пока нет в интерфейсе: камеру, локальный PTY и реальный
предел payload. Микрофон уже подключён к динамическому манифесту.

**Сделано для микрофона.** `MicrophoneMonitor` проверяет разрешение и список
входных устройств при старте, возврате окна и раз в четыре секунды. Изменение
сразу уходит в `DeviceCapabilities.voice`: новые клиенты получают манифест в
рукопожатии, уже подключённые — через `PUT /client/capabilities`. При
отключении микрофона во время записи `AudioRouteChangeMode.stop` завершает
поток, а интерфейс показывает ошибку. Камера и локальный PTY по-прежнему не
подключены.

**Что осталось.** Механика динамического манифеста готова: `capabilitiesRevision`
монотонно обновляется через `PUT /api/v1/client/capabilities`, сервер хранит
ревизию в сессии и записи устройства, публикует снимок присутствия, объединяет
живые сессии для адресного push и перечитывает открытые карточки по смене
ревизии. Микрофон подключён к этой схеме через `MicrophoneMonitor`.

Открыты только источники, которых пока нет в интерфейсе:

- **Камера.** `DeviceCapabilities.camera` всегда `false`: поверхности съёмки
  ещё нет. Когда появится, клиент должен объявлять возможность только после
  выдачи разрешения и при доступной камере, а при отзыве — снимать её тем же
  `PUT /client/capabilities`.
- **Локальный PTY/терминал.** `terminal` объявлен статически в
  `DeviceCapabilities.desktop`, но локальный терминал есть не везде (iOS —
  только виртуальный Host). Когда поверхность появится, возможность должна
  следовать за фактической доступностью PTY, а не за типом платформы.
- **`maxPayload`.** Сейчас это константа транспорта push. При появлении
  реальных ограничений платформы (браузер, фоновая доставка) значение должно
  приходить из них и обновляться вместе с остальным манифестом.

**Критерии приёмки.**
- Выдача и отзыв разрешения на камеру во время открытого чата меняет
  `capabilities` в `GET /client/sessions` и в `clientSessionsChanged` без
  reload, а устаревшая ревизия не откатывает манифест.
- Появление и потеря локального PTY так же меняют `terminal`; устройство без
  `terminal` не получает терминальные действия в адресных операциях.
- Значение `maxPayload` соответствует фактическому лимиту платформы, а не
  только константе push-транспорта.
- Существующие тесты ревизии, presence, push, SSE и двух сессий одного
  устройства продолжают проходить вместе с новыми источниками.

**Не входит.** E1 (запрос агента к конкретному устройству), C7 (companion
upload) и C9 (mirror mode). Полная политика подтверждений реализована
отдельно и здесь не меняется: эта задача только доставляет и обновляет
манифест, а не модель безопасности.

**Файлы:** `packages/pw_agent/lib/agent/domain/device_capabilities.dart`,
`packages/pw_agent/lib/agent/api/client_session_api.dart`,
`packages/pw_agent/lib/core/data/client_device_repository.dart`,
`packages/pw_agent/lib/core/notify/push_service.dart`,
`packages/pw_server/lib/src/api/client_session.dart`,
`packages/pw_server/lib/src/api/api_server.dart`,
`packages/pw_server/lib/src/daemon/push_app_notifier.dart`,
`packages/pw_client/lib/src/remote_agent_api.dart`,
`lib/core/platform/client_info.dart`,
`lib/features/chat/presentation/bloc/chat_bloc.dart`,
`lib/features/chat/presentation/widgets/chat_attention_dock.dart`,
`docs/agent/DAEMON.md`, `docs/agent/MULTI_VIEW.md`.

**Ссылки:** [MULTI_VIEW.md](MULTI_VIEW.md), разделы «Манифест возможностей
устройства» и «Присутствие и уведомления»; [DAEMON.md](DAEMON.md), раздел о
рукопожатии.

### PW-027. Разделение native/web приложения по пакетам

**Статус:** todo. Это большая архитектурная задача, а не точечная правка
зависимостей.

**Проблема.** Native- и web-entry points сейчас живут в одном Flutter-пакете с
общим `pubspec.yaml`: `lib/main.dart`, `lib/main_web.dart` и
`lib/main_web_hosted.dart`. Pub не поддерживает зависимости, зависящие от
платформы или entry point, поэтому `sherpa_onnx`, нужный встроенному агенту и
демону, попадает в граф web-клиента. Flutter регистрирует плагины по графу
пакетов, а не по фактическим импортам: `.flutter-plugins-dependencies` содержит
`sherpa_onnx_web`, сгенерированный `web_plugin_registrant.dart` импортирует его,
а в `build/web/assets/packages/sherpa_onnx_web` лежит около 16 МБ, включая
`sherpa-onnx-wasm-web.wasm`.

Код при этом tree-shaking вырезает: `main.dart.js` web-сборки не содержит
`sherpa_onnx_web`, а web-диктовка использует сервер, а не локальный рантайм.
Но ассеты, регистрация плагина и сам факт native-only зависимости в web-графе
остаются.

**Промежуточный обход.** `tool/package/package_web.dart` и
`package_server_web.dart` копируют готовый `build/web` целиком, поэтому
технически могут не включать `build/web/assets/packages/sherpa_onnx_web` в архив.
Вырезать регистрацию плагина из кода не требуется: `SherpaOnnxWeb.registerWith`
пустой и уже удаляется tree-shaking'ом. Но `AssetManifest.bin` продолжит
ссылаться на отсутствующие файлы, а зависимость останется в web-графе. Это
допустимо только как временное уменьшение релизного артефакта до PW-027, а не
как замена разделению пакетов. `tool/ci/check_bundle.dart` сейчас проверяет
только native-бандлы; после разделения ему нужна отдельная web-проверка.

**Что сделать.**
- Вынести общий UI и платформенно-независимые фичи в отдельный Flutter-пакет
  без native-only зависимостей, например `app_core`.
- Сделать отдельные entry point-пакеты с собственными `pubspec.yaml`: web без
  `sherpa_onnx` и native (desktop/mobile) с локальной диктовкой.
- Перенести `SpeechService`, `LocalSpeechApi`, `SpeechWorker`,
  `SpeechModelStore` и зависимость `sherpa_onnx` в native-only пакет, например
  `pw_speech`. В `pw_agent` оставить `SpeechApi` и домен, чтобы web и удалённый
  клиент не тянули реализацию.
- Обновить bootstrap, DI, Fastforge-упаковку и проверки bundle под новую
  структуру.
- Добавить проверку, что web-артефакт не содержит native-only плагинов и
  нативных библиотек, а native/server-сборки по-прежнему содержат
  `sherpa_onnx`.

**Критерии приёмки.**
- Web-сборка не содержит `sherpa_onnx_web` в `.flutter-plugins-dependencies`,
  `web_plugin_registrant.dart` и `build/web/assets`; в `main.dart.js` нет кода
  локального распознавания.
- Native desktop/mobile и headless-демон по-прежнему распознают речь локально
  через `sherpa_onnx`.
- Общий UI и бизнес-логика не дублируются между native- и web-пакетами.
- `flutter analyze`, DCM, тесты и сборки всех целевых платформ проходят.
- Проверка bundle падает, если native-only плагин снова попал в web, и
  проходит для native/server.

**Не входит.** Замена sherpa-onnx, изменение протокола диктовки и перенос
распознавания в браузер.

**Файлы:** `pubspec.yaml`, `packages/pw_agent/pubspec.yaml`,
`lib/main.dart`, `lib/main_web.dart`, `lib/main_web_hosted.dart`,
`lib/app/bootstrap/`, `lib/app/di/`, `packages/pw_agent/lib/agent/speech/`,
`packages/pw_server/lib/src/daemon/daemon.dart`, `tool/package/`,
`tool/ci/check_bundle.dart`.

**Ссылки:** [DICTATION.md](DICTATION.md), [DAEMON.md](DAEMON.md),
[PACKAGING.md](PACKAGING.md), [DEPENDENCIES.md](DEPENDENCIES.md).

### PW-028. Версии API OpenRouter и Decisions

**Статус:** частично. Обычный чат идёт по `/api/v1/chat/completions`, Decisions —
по `/api/alpha/decisions`. Вызов Decisions собран через сгенерированный
`AlphaDecisionsResource`, для него берётся клиент с корневым `baseUrl`, потому
что путь `/api/alpha/...` уже содержит версию API. Тест
`openrouter_decision_test.dart` фиксирует текущий адрес и формат ответа.
Добавлен ручной скрипт `tool/ci/check_openrouter_api.dart`, который сверяет
актуальный `openapi.json` с этими маршрутами.

**Проблема.** OpenRouter версионирует API в пути: `v1` и `alpha` — это версии,
а не разные хосты. Сгенерированный клиент берёт `baseUrl` из конструктора и не
учитывает operation-level server из OpenAPI. Если OpenRouter сменит версию
(`alpha` → другую), перенесёт Decisions на другой путь или изменит сервер
операции, наш код продолжит ходить по старому адресу. Сейчас это проявится как
`404`/`400` от decide-модели: Auto молча откатится на эвристику, а тест не
заметит внешнее изменение, потому что проверяет только текущий путь.

**Что сделать.**
- Использовать ручной скрипт `tool/ci/check_openrouter_api.dart`: он скачивает
  `https://openrouter.ai/openapi.json` и сверяет `/chat/completions` на
  `/api/v1` и `/api/alpha/decisions` с operation server `https://openrouter.ai`.
  Скрипт ничего не тратит и не требует ключа.
- Запускать скрипт вручную при обновлении пакета `openrouter`, перед релизом
  или при изменении интеграции. В CI и `tool/ci/check_local.sh` его не
  включать: внешний API и сеть не должны блокировать каждый коммит.
- При расхождении обновить провайдер, тест `openrouter_decision_test.dart` и
  [LLM_PROVIDERS.md](LLM_PROVIDERS.md), затем саму проверку и этот раздел.
- Хранить поддерживаемую версию API и корень хоста в одном месте, чтобы
  обновление было одной правкой, а не поиском строк по провайдеру.
- Уточнить диагностику: при `404`/`410` от Decisions писать в журнал явное
  предупреждение о возможной смене версии API, а не только общую ошибку
  провайдера.
- Проверять обратную совместимость: при недоступном Decisions Auto обязан
  продолжать работать на детерминированной эвристике.

**Критерии приёмки.**
- Скрипт возвращает `0`, пока OpenRouter отдаёт ожидаемые `/chat/completions`
  на `/api/v1` и `/api/alpha/decisions` на корне хоста, и `1` с понятным
  сообщением при смене пути или версии.
- Скрипт не вызывается из CI и `check_local.sh`; проверка остаётся ручной, как
  обновление зависимостей.
- Смена версии API требует правки в одном месте и обновления теста и
  документации, а не нескольких независимых строк в провайдере.
- Недоступный Decisions не ломает ход: Auto переходит на эвристику, а журнал
  содержит предупреждение о возможной смене версии.
- Обычный чат и Decisions по-прежнему используют один API-ключ и настройки
  провайдера.

**Файлы:** `tool/ci/check_openrouter_api.dart`,
`packages/pw_agent/lib/providers/ai/openrouter/openrouter_llm_provider.dart`,
`packages/pw_agent/lib/agent/loop/auto_model.dart`,
`packages/pw_agent/test/providers/ai/openrouter_decision_test.dart`,
`docs/agent/LLM_PROVIDERS.md`.

**Ссылки:** [LLM_PROVIDERS.md](LLM_PROVIDERS.md), раздел «Decide-модель»;
[OpenRouter OpenAPI](https://openrouter.ai/openapi.json).
