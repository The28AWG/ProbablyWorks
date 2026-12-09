# Headless-демон и HTTP API

Демон запускает агент без Flutter-интерфейса, владеет базой и отдаёт локальный
HTTP API. Клиент по-прежнему работает с агентом напрямую и **не зависит** от
пакета API.

## Пакеты

```
packages/pw_agent   # агент, БД, Host, провайдеры; чистый Dart
packages/pw_client  # HTTP/SSE клиент AgentApi для удалённых профилей
packages/pw_server  # HTTP API и headless-запуск поверх pw_agent; чистый Dart
```

Зависимости направлены только вниз:

```
Flutter-клиент ──► pw_agent
pw_server    ──► pw_agent
```

Flutter-части (keyring, уведомления, тема, `path_provider`) остаются в клиенте.
Демон подставляет headless-реализации через `get_it` до
`configureAgentDependencies()`.

## Запуск

```bash
dart run packages/pw_server/bin/pw_server.dart --print-token
```

Полезные аргументы:

- `--data-dir <path>` — каталог данных; по умолчанию тот же, что у клиента;
- `--port <port>` — порт API (по умолчанию `7787`, `0` — выбрать свободный);
- `--bind <address>` — адрес (по умолчанию `127.0.0.1`);
- `--web-dir <path>` — отдавать статическую web-сборку из каталога;
- `--companion-url <url>` — публичный адрес страницы «Добавить с телефона»
  (по умолчанию берётся из `PROBABLY_WORKS_COMPANION_URL`, иначе клиент
  строит ссылку из своего адреса агента);
- `--print-token` — напечатать токен один раз;
- `--rotate-token` — выпустить новый токен и напечатать его.

Демон и embedded-GUI не могут одновременно владеть одной базой: single-instance
lock остаётся общим. Поэтому на desktop GUI сначала ищет демон, а при его
отсутствии запускает сервис сам (см. ниже). Для работы «при закрытом окне»
пользователь закрывает GUI, а не демон.

## API

HTTP API разделён по доменам. `ApiServer` принимает соединение, проверяет
токен, CORS, лимиты и пишет журнал; `ApiRouter` выбирает доменный модуль из
`packages/pw_server/lib/src/api/routes/`, а общие сессии, SSE и ответы живут в `ApiKernel`.
Доменные помощники (устройства, handoff, companion, терминал) вынесены в
`packages/pw_server/lib/src/api/support/`, поэтому маршруты не зависят друг от друга.

Все endpoint'ы, кроме `/api/v1/health`, `GET /companion`, `GET /handoff` и
публичных маршрутов `/api/v1/companion/*` и `/api/v1/handoff/{claim,status,chat,approvals/*}`,
требуют `Authorization: Bearer <token>`.
Компаньон вместо токена предъявляет короткоживущий секрет окна, который
хранится только во фрагменте ссылки и заголовке `X-Companion-Grant`. Гостевой
экран сначала обменивает секрет на capability и дальше присылает её в
`X-Handoff-Grant`; клиентской сессии у него нет.

Все метки времени в JSON — ISO-8601 в UTC с суффиксом `Z`. Клиент хранит
их как UTC и переводит в локальную зону только при отображении.

```
GET    /api/v1/health
GET    /api/v1/client/probe         проверка демона и токена без сессии
POST   /api/v1/client/handshake
PUT    /api/v1/client/session       heartbeat и присутствие
PUT    /api/v1/client/capabilities  обновить манифест возможностей устройства
DELETE /api/v1/client/session
DELETE /api/v1/client/sessions/{id} убрать другое подключение по fingerprint
GET    /api/v1/client/sessions
GET    /api/v1/client/handoffs     снимок запросов и владения чатами
POST   /api/v1/client/handoff      попросить другой экран продолжить чат или рабочую область
POST   /api/v1/client/handoff/{id}/accept  подтвердить перенос
POST   /api/v1/client/handoff/{id}/decline отклонить перенос
DELETE /api/v1/client/handoff/{id} отменить запрос или передачу
GET    /api/v1/client/device-requests  снимок запросов агента этому устройству
POST   /api/v1/client/device-requests  создать адресный запрос агента к устройству
POST   /api/v1/client/device-requests/{id}/accept  подтвердить запрос на устройстве
POST   /api/v1/client/device-requests/{id}/decline отклонить запрос на устройстве
GET    /api/v1/client/devices        реестр устройств: имя и последняя активность
PATCH  /api/v1/client/devices/{id}   переименовать устройство
PUT    /api/v1/client/devices/{id}/approval-policy  политика подтверждений устройства
PUT    /api/v1/client/devices/{id}/control  сделать устройство основным
DELETE /api/v1/client/devices/{id}/control  снять ручной выбор
PUT    /api/v1/client/devices/trust  требовать ли доверенное устройство
POST   /api/v1/client/devices/self/pair  поставить ключ текущему устройству
DELETE /api/v1/client/devices/{id}/trust  отозвать доверие устройства
POST   /api/v1/client/trust/recover   снять требование одноразовым ключом
DELETE /api/v1/client/devices/{id}/sessions  убрать остальные экраны устройства
POST   /api/v1/client/pairing/start  открыть окно сопряжения и получить код
POST   /api/v1/client/pairing/claim  погасить код и получить ключ устройства
DELETE /api/v1/client/pairing/{id}   отменить окно сопряжения
POST   /api/v1/client/companion/grants  открыть окно «Добавить с телефона»
DELETE /api/v1/client/companion/grants/{id}  закрыть окно загрузки
POST   /api/v1/client/handoff/guest  открыть гостевую ссылку на один чат
POST   /api/v1/client/handoff/guest/{id}/confirm  подтвердить код с чужого экрана
DELETE /api/v1/client/handoff/guest/{id}  закрыть гостевой доступ
GET    /companion                    лёгкая страница для телефона (без токена)
POST   /api/v1/companion/claim       проверить секрет из QR
POST   /api/v1/companion/upload      добавить файл в черновик
POST   /api/v1/companion/text        добавить текст или диктовку в черновик
POST   /api/v1/companion/deposit     положить контекст цитатой в выбранный чат
POST   /api/v1/companion/complete    закрыть окно со страницы телефона
GET    /handoff                      лёгкая страница гостевого экрана (без токена)
POST   /api/v1/handoff/claim         проверить секрет и получить код
POST   /api/v1/handoff/status        опрос: ожидает, подтверждён или закрыт
GET    /api/v1/handoff/chat          снимок одного чата по capability
PUT    /api/v1/handoff/approvals/{id}  решение по карточке (только allowOnce/deny)
GET    /api/v1/client/devices/{id}/push     push-политика и наличие токена
PUT    /api/v1/client/devices/{id}/push     зарегистрировать токен устройства
PATCH  /api/v1/client/devices/{id}/push     политика и тихие часы устройства
DELETE /api/v1/client/devices/{id}/push     отозвать push-токен устройства
POST   /api/v1/client/devices/{id}/push/test  тест только этого устройства
GET    /api/v1/hosts
PUT    /api/v1/hosts/{id}
DELETE /api/v1/hosts/{id}
POST   /api/v1/hosts/{id}/test
GET    /api/v1/hosts/{id}/files?path=...  один каталог Host для выбора рабочей папки
PUT    /api/v1/hosts/{id}/trust
GET    /api/v1/chats
POST   /api/v1/chats                 {"hostId": "local"}
GET    /api/v1/chats/{id}
PUT    /api/v1/chats/{id}
PATCH  /api/v1/chats/{id}            точечные метаданные и expectedRevision
DELETE /api/v1/chats/{id}            удалить чат и его субагентов
GET    /api/v1/chats/{id}/host-handoff?targetHostId=...  проверка переноса
POST   /api/v1/chats/{id}/host-handoff {"targetHostId":"...","targetWorkspace":"..."}

PUT    /api/v1/chats/{id}/presence   зарегистрировать карточки после перезапуска
PUT    /api/v1/chats/{id}/turn       продолжить ход после лимита шагов или паузы
DELETE /api/v1/chats/{id}/turn       остановить текущий ход
POST   /api/v1/chats/{id}/turn/pause поставить ход на паузу на границе шага
DELETE /api/v1/chats/{id}/turn/recovery отказаться от хода после падения демона
POST   /api/v1/chats/{id}/forks      форк чата
GET    /api/v1/chats/{id}/side-chats список боковых веток
POST   /api/v1/chats/{id}/side-chats {"messageId": "...", "title": "..."}
POST   /api/v1/chats/{id}/regenerations
POST   /api/v1/chats/{id}/compactions
PATCH  /api/v1/chats/{id}/messages/{messageId}
DELETE /api/v1/chats/{id}/messages/{messageId}/following
PUT    /api/v1/chats/{id}/draft            {"text": "...", "attachments": [...], "revision": 1}
GET    /api/v1/chats/{id}/draft/crdt       состояние текста для совместного набора
PUT    /api/v1/chats/{id}/draft/crdt       {"state": {...}} слияние состояния
PUT    /api/v1/chats/{id}/draft/presence   {"offset": 12, "selectionEnd": 15}
DELETE /api/v1/chats/{id}/draft/presence   убрать курсор окна
PUT    /api/v1/chats/{id}/message-edits    {"edits": {...}, "revision": 1}
PUT    /api/v1/chats/{id}/read             {"seq": 42, "expectedRevision": 3}
GET    /api/v1/chats/{id}/session    очередь, ревизия, turnSnapshot и пауза
GET    /api/v1/chats/{id}/usage      расход по чату
PUT    /api/v1/chats/{id}/budget     дневной лимит чата
GET    /api/v1/chats/{id}/project    проект чата
GET    /api/v1/chats/{id}/scheduled-tasks  сколько задач ещё не сработало
PATCH  /api/v1/chats/{id}/queue/{itemId}   {"expectedRevision": 3, "position": 0}
DELETE /api/v1/chats/{id}/queue/{itemId}?expectedRevision=3&undoable=false
       (undoable=false — правка: элемент вернётся в поле ввода, а не в журнал undo)

GET    /api/v1/actions               короткий журнал отмен
POST   /api/v1/actions/{id}/undo     отменить удаление, элемент очереди или настройку
GET    /api/v1/attention             входящие
GET    /api/v1/attention/digest      дайджест «пока вас не было»
PUT    /api/v1/attention/{chatId}/snooze   {"until": "2026-11-28T09:00:00Z"}
DELETE /api/v1/attention/{chatId}/snooze   снять напоминание
PUT    /api/v1/attention/pause             {"until": "2026-11-28T08:00:00Z", "reason": "overnight"}
DELETE /api/v1/attention/pause             включить уведомления раньше срока
DELETE /api/v1/attention/{chatId}    убрать проблемное завершение хода

GET    /api/v1/agent/overview        пульт: активные ходы, очередь, решения и расход

GET    /api/v1/chats/{id}/messages
POST   /api/v1/chats/{id}/messages   {"text": "...", "sendNow": false, "kind": "steer|queue", "clientMessageId": "..."}
GET    /api/v1/chats/{id}/runs
GET    /api/v1/chats/{id}/runs/{runId}/claim       текущий владелец терминала
POST   /api/v1/chats/{id}/runs/{runId}/claim       {"kind": "terminal", "expectedGeneration": 0, "request": false}
DELETE /api/v1/chats/{id}/runs/{runId}/claim       {"expectedGeneration": 1, "handoffToRequester": true}
GET    /api/v1/chats/{id}/runs/{runId}/terminal    поток вывода PTY
POST   /api/v1/chats/{id}/runs/{runId}/terminal/input  {"data": "base64", "expectedGeneration": 1}
POST   /api/v1/chats/{id}/runs/{runId}/terminal/resize {"columns": 100, "rows": 30, "expectedGeneration": 1}
GET    /api/v1/chats/{id}/events     Server-Sent Events по чату

`clientMessageId` необязателен и уникален в пределах чата. Повтор запроса с
тем же значением после сетевого таймаута не создаёт второе сообщение и не
запускает второй ход: сервер проверяет уже записанный идентификатор. Один и
тот же идентификатор в разных чатах обозначает разные действия.

`kind` необязателен: `steer` вливает сообщение в текущий ход на ближайшей
границе шага, `queue` не трогает текущий шаг и попадает в контекст после
финального ответа. Без поля и с неизвестным значением используется `steer`;
`sendNow: true` всегда прерывает шаг и ставит элемент первым.
`POST /chats/{id}/turn/pause` отвечает `202` и не ждёт самого шага: завершение
приходит событием `turnFinished` с `end: "paused"`. `pauseRequested` в ответе
показывает, принят ли запрос: без идущего хода он `false`. Повторная пауза и
пауза без хода безопасны. `PUT /chats/{id}/turn` продолжает и паузу, и лимит
шагов без нового сообщения. `GET /chats/{id}/session` отдаёт `paused` и
`pauseRequested`, а `turnSnapshot` — те же поля.

После падения демона незавершённый ход не запускается сам: в `turnSnapshot`
появляется `recovery` со статусом `interrupted`, счётчиками очереди и
ожидающих карточек и подписью источника. `PUT /chats/{id}/turn` в этом
состоянии продолжает ход: завершённые результаты инструментов берутся из
журнала намерений, а начатые опасные вызовы не повторяются. `DELETE
/chats/{id}/turn/recovery` закрывает незавершённые вызовы как невыполненные,
удаляет чекпоинт и снимает проблему из входящих.

Терминал запуска — общий ресурс со своим lease. `GET .../claim` и поле `claim`
в `GET /chats/{id}/runs` отдают `runId`, `kind`, `generation`, владельца,
список ожидающих, признаки `ownedByCurrent`/`requestedByCurrent` и `terminal`
(есть ли живой PTY). Свободный
терминал забирает `POST .../claim` с `expectedGeneration`; занятый возвращает
`409 run_claimed`. Тот же запрос с `request: true` добавляет экран в очередь
ожидающих и не отбирает ввод. `DELETE .../claim` с `handoffToRequester: true`
передаёт управление первому ожидающему, без поля — освобождает ресурс;
устаревшее поколение получает `409 run_claim_conflict`. Ввод и размер
принимаются только от владельца и продлевают lease; чужой экран получает
`409 run_not_owned`. Поток `GET .../terminal` может читать любой экран с
манифестом `terminal`: он присылает `terminalOutput` с base64-чанками и ровно
один `terminalClosed` — с кодом выхода или с `error: true`, если канал
оборвался, — после чего поток закрывается. Чтение не открывает ввод. Lease
живёт две минуты без продления и освобождается при закрытии сессии или
завершении запуска.

PUT    /api/v1/approvals/{id}/decision         {"action": "allowOnce|allowTurn|allowChat|deny"}
PUT    /api/v1/approvals/{id}/draft            {"text": "...", "expectedRevision": 1}
PUT    /api/v1/questions/{id}/answer           {"answer": "..."}
PUT    /api/v1/questions/{id}/draft            {"text": "...", "expectedRevision": 1}
PUT    /api/v1/edit-file-changes/{id}/decision {"choice": "rollbackAndContinue|continueWithoutRollback|cancel"}

GET    /api/v1/push
PUT    /api/v1/push                           {"enabled": true, "relayUrl": "...", "token": "...", "expectedRevision": 1}
POST   /api/v1/push/test
GET    /api/v1/settings
PUT    /api/v1/settings/{key}                 {"value": "..." | null}
PUT    /api/v1/settings                      {"values": {"key": "...", "key2": null}}
       (несколько ключей одним действием: журнал undo хранит общий снимок)
PUT    /api/v1/settings/pinned                {"pinnedModels": ["..."]}
PUT    /api/v1/settings/steps                 {"group": true, "expandWhileActive": true, "thoughts": "...", "tools": "..."}
PUT    /api/v1/settings/limits                {"limits": {...}}
PUT    /api/v1/settings/denylist              {"denylist": ["..."]}
PUT    /api/v1/settings/security-profile      {"profile": "{...}"}
POST   /api/v1/providers/{id}/key            {"key": "..."}
DELETE /api/v1/providers/{id}/key
GET    /api/v1/providers
GET    /api/v1/providers/{id}
PUT    /api/v1/providers/{id}                {"enabled": true, "baseUrl": "..."}
POST   /api/v1/providers/{id}/check
GET    /api/v1/models
POST   /api/v1/models/refresh
POST   /api/v1/models/remember                {"ids": ["..."]}
GET    /api/v1/models/runtime
POST   /api/v1/models/runtime/load            {"model": "llamacpp:..."}
POST   /api/v1/models/runtime/unload          {"model": "llamacpp:..."}
GET    /api/v1/models/files
POST   /api/v1/models/files/install
POST   /api/v1/models/files/import            {"path": "..."}
POST   /api/v1/models/files/cancel            {"id": "..."}
POST   /api/v1/models/files/clear
PUT    /api/v1/models/files/auto-unload       {"minutes": 30}
PATCH  /api/v1/models/files/{id}
DELETE /api/v1/models/files/{id}
GET    /api/v1/speech
POST   /api/v1/speech/hugging-face            {"repo": "owner/repo"}
POST   /api/v1/speech/models                  манифест модели из Hugging Face
POST   /api/v1/speech/models/{id}/validate    202: проверка запущена; результат в GET /api/v1/speech
POST   /api/v1/speech/models/{id}/install
POST   /api/v1/speech/models/{id}/cancel
DELETE /api/v1/speech/models/{id}
PUT    /api/v1/speech/model                   {"id": "vosk-ru-streaming"}
POST   /api/v1/speech/transcribe?model=...&sampleRate=16000  тело — PCM16LE mono
POST   /api/v1/speech/edit                    {"text": "...", "transcript": "...", "decisions": [], "previousText": "..."}
GET    /api/v1/speech/stream?model=...&sampleRate=16000      WebSocket: hello/ready, затем PCM16 и JSON-события

GET    /api/v1/data/usage
POST   /api/v1/data/history/clear             {"olderThanDays": 30}
POST   /api/v1/data/settings/reset

GET    /api/v1/security/audit
GET    /api/v1/plugins
PUT    /api/v1/plugins/enabled                {"ids": ["..."], "enabled": false, "expectedRevision": 3}
GET    /api/v1/plugins/{id}/missing-dependencies
GET    /api/v1/plugins/{id}/dependents
GET    /api/v1/plugins/{id}/settings
PUT    /api/v1/plugins/{id}/settings          {"value": {...}}
GET    /api/v1/plugins/{id}/secrets/{name}    -> {"exists": true}
PUT    /api/v1/plugins/{id}/secrets/{name}    {"value": "..." | null}
POST   /api/v1/plugins/refresh

GET    /api/v1/mcp
POST   /api/v1/mcp/ready
PUT    /api/v1/mcp/servers/{id}
DELETE /api/v1/mcp/servers/{id}
POST   /api/v1/mcp/servers/{id}/restart
POST   /api/v1/mcp/servers/{id}/tools/refresh
POST   /api/v1/mcp/import                     {"text": "...", "sourcePath": "..."}
GET    /api/v1/mcp/export

GET    /api/v1/projects
GET    /api/v1/projects/counts
GET    /api/v1/projects/lookup?hostId=...&workspace=...
GET    /api/v1/projects/{id}/mentions?q=...
PUT    /api/v1/projects/{id}
PATCH  /api/v1/projects/{id}
DELETE /api/v1/projects/{id}
GET    /api/v1/projects/{id}/chats
GET    /api/v1/projects/{id}/memory
POST   /api/v1/projects/{id}/memory            {"instruction": "..."}
GET    /api/v1/projects/{id}/skills
PUT    /api/v1/projects/{id}/skills/{name}
POST   /api/v1/projects/{id}/trust
GET    /api/v1/policy-profiles
PUT    /api/v1/policy-profiles/{id}
DELETE /api/v1/policy-profiles/{id}

GET    /api/v1/events?chatId=...      SSE по всем чатам или одному
                                        (продолжение: Last-Event-ID или afterSeq)
PUT    /api/v1/client/subscriptions   {"chatIds": ["..."]} — чаты с тяжёлыми событиями
DELETE /api/v1/client/follow          выключить слежение за другим экраном
```

`GET /api/v1/health` открыт и отдаёт `instanceId` текущего запуска. Это не
стабильный id сервера: после перезапуска он меняется.

### Клиентская сессия

Перед рукопожатием клиент может проверить живой демон и токен запросом
`GET /api/v1/client/probe`. Он требует Bearer, не требует `X-Client-Session`
и не создаёт сессию: локальный discovery не должен появляться в списке
клиентов и рассылать события присутствия. Ответ содержит `ok`, `protocol` и
`instanceId`.

После авторизации по Bearer-токену каждый клиент проходит рукопожатие и
получает временный `sessionId`:

```http
POST /api/v1/client/handshake
Authorization: Bearer <token>
Content-Type: application/json

{
  "protocol": 1,
  "previousSessionId": "...",
  "previousSessionSecret": "...",
  "deviceToken": "...",
  "mode": "interactive",
  "capabilities": {
    "diffView": true,
    "terminal": true,
    "camera": false,
    "voice": false,
    "approvalActions": true,
    "readState": false,
    "handoff": false,
    "workspace": false,
    "maxPayload": 0
  },
  "capabilitiesRevision": 3
}
```

Ответ содержит `sessionId`, `resumeSecret`, `instanceId`, отпечаток
`deviceId`, стабильный `clientId`, `deviceName`, срок `expiresAt`, интервал
heartbeat, текущую `presenceRevision`, принятый `capabilities` и
`capabilitiesRevision`, а также
`trusted`, `trustRequired`, `trustRevision`, `trustDegraded`, `recoveryKeySet`,
`devicePaired` и `canPairCurrentDevice`. Новый сервер добавляет
`supportsControl: true` и `controlDeviceKey` — выбранное вручную основное
устройство или `null` — а также `supportsHandoff`, `supportsWorkspace`,
`supportsFollow`, `supportsMonitor`, `supportsSideChats`,
`supportsHostHandoff`, `supportsSseReplay`, `supportsUndo`,
`supportsRunControl`, `supportsCapabilitiesUpdate`, `supportsDeviceRequests`:
клиент показывает передачу
чата, перенос рабочей
области, режим слежения, доску состояния, боковые ветки, перенос на другой
`Host`, продолжение SSE с пропущенных событий, отмену действий, живой
терминал запуска с lease или адресные запросы к устройству, только если сервер
их подтвердил. Дальше клиент
передаёт `X-Client-Session: <sessionId>` на всех запросах, включая SSE.

`mode` — необязательный режим представления: `interactive` (по умолчанию)
или `monitor`. Сервер эхом возвращает принятый `mode`; клиент проверяет его
вместе с `supportsMonitor`, чтобы не принять старый демон за доску состояния.
Монитор — отдельное представление, а не второе окно рабочей области: он
только читает, не создаёт присутствие и не получает push. Присутствие с
`mode: monitor` сервер приводит к `focused: false`, `activeChatId: null`,
пустой рабочей области и `visibility: background`, даже если клиент прислал
другие значения. `active` и `attention` у такой сессии всегда `false`, ручной
выбор основного устройства её не видит, а `hasLiveDevice` для неё ложно.
Любой изменяющий запрос монитора, кроме `PUT /client/session`,
`PUT /client/subscriptions`, `PUT /client/capabilities` и
`DELETE /client/session`, получает `403 monitor_read_only` до маршрута. Чтение, SSE и закрытие собственной
сессии остаются доступны.

`deviceToken` — необязательный ключ сопряжённого устройства. Сервер хранит
только его SHA-256 и при совпадении помечает сессию `trusted`. Если включено
`trustRequired`, рукопожатие без действующего ключа получает `403
device_not_trusted`, и исключений нет: требование действует и для `127.0.0.1`.
Если доверенных устройств не осталось (например, базу восстановили из старой
копии), ответ — `403 device_trust_degraded`: подключиться можно только ключом
восстановления через `POST /client/trust/recover`, после чего требование
снимается и устройство сопрягается заново. Сбой чтения реестра на агенте — `503
device_store_unavailable`; это не отзыв ключа, и клиент сохраняет его.
`deviceToken` не заменяет Bearer-токен и не является сессией: это второй фактор
для решений и явного отзыва.

`devicePaired` описывает именно это представление: `true` только если оно
предъявило действующий ключ. Запись в реестре может оставаться доверенной, когда
клиент уже потерял ключ (переустановка, сброс хранилища секретов); тогда
`devicePaired` равен `false`, а `canPairCurrentDevice` — `true`, и устройство
ставит новый ключ через `POST /client/devices/self/pair`.

`capabilities` — необязательный манифест возможностей устройства. Поле
описывает интерфейс, а не доверие и не права: сервер использует его, чтобы не
присылать телефону полный diff и кнопки, которых тот не показывает. Старый
клиент поле не присылает, и сервер сохраняет прежнее поведение. Явно
присланный объект читается строго: отсутствующее поле означает `false`,
`maxPayload` — предел одного payload адресного push в байтах (`0` — без
заявленного предела); сокращение payload под этот предел best-effort.
`workspace` разрешает handoff рабочей области; без него запрос с
`"workspace": true` получает `409 workspace_not_supported`, а обычный handoff
одного чата продолжает требовать только `handoff`.
Сервер применяет манифест к адресному push (набор действий и необязательное
описание), к SSE-событиям подтверждения и REST-снимкам чата и входящих (diff
не отправляется без `diffView`) и к решению подтверждения: запрос от
устройства с `approvalActions=false` получает `403 capability_not_supported`.
Опасное действие (`risk = destructive`) подтверждает только устройство с
политикой `destructive`, а безопасное — устройство не ниже `safe`: решение
получает `403 approval_policy_forbidden`, если сохранённая политика не
разрешает действие, а отказ (`deny`) проходит с любого экрана. Запрос без
сессии считается устройством без политики. Если бэкенд не умеет вернуть
карточку по id, решение получает `503 approval_risk_unavailable`, а не
проходит без проверки. Риск берётся из живой карточки на сервере, а не из тела
запроса; в SSE и снимках карточка несёт `risk`, `requiresApprovalPolicy` и
`requiresTrustedDevice`. Адресный push учитывает политику: `none` получает
только deny и «открыть», `safe` — approve лишь для безопасных действий,
`destructive` — для всех. Общая рассылка без адресатов не обещает approve для
опасной карточки: получатель и его политика неизвестны. Сервер хранит
последний манифест в реестре устройства, поэтому адресный push учитывает его
и без живой сессии.

Манифест можно обновить без нового рукопожатия:
`PUT /api/v1/client/capabilities` с
`{"capabilitiesRevision": N, "capabilities": {...}}`. Ревизия отдельная от
`presenceRevision`. У каждого окна своя ревизия: запрос с номером не больше
принятого этой сессией игнорируется, поэтому запоздавшая вкладка не возвращает
отозванную камеру. Сохранённый в реестре манифест устройства меняется только
более высокой ревизией, поэтому обновление одного окна не откатывается
запоздавшим запросом другого. Ответ
`{"accepted": bool, "capabilitiesRevision": N, "capabilities": {...}}` всегда
несёт состояние сессии; если реестр уже ушёл вперёд, номер поднят до
сохранённого, чтобы следующее обновление окна не считалось устаревшим.
Манифест из рукопожатия описывает текущее окно и авторитетен для его сессии, а
ревизия сессии продолжает максимум из присланной и сохранённой в
`client_devices.capabilities_revision`. Для адресного push булевы возможности
живых сессий устройства объединяются по «или», а `maxPayload` берётся
минимальным из положительных; SSE и REST используют манифест конкретной
сессии. `capabilitiesRevision` входит в снимки сессий и устройств и в событие
`clientSessionsChanged`.

`X-Client-Name` — необязательная подсказка имени устройства. HTTP-заголовок
не несёт произвольный Unicode, поэтому клиент кодирует имя как компонент URL
(`Uri.encodeComponent`), а сервер раскодирует. Подсказка используется только
при первом появлении устройства: имя, заданное пользователем через
`PATCH /client/devices/{id}`, заголовок не перетирает. Клиент приложения
сохраняет имя текущего устройства локально после переименования и присылает
его при следующем запуске. На первом запуске заголовка может не быть:
сервер подставит приложение и платформу.

- `sessionId` — идентификатор представления, а не авторизация. Bearer-токен
  остаётся обязательным.
- `resumeSecret` — секрет продолжения. Клиент хранит его рядом с `sessionId`
  и присылает только в следующем рукопожатии. Без него `previousSessionId`
  не переиспользуется: список сессий не должен позволять чужому окну
  «усыновить» представление. Дополнительно сервер требует совпадения
  `clientId`, если обе стороны его прислали.
- `instanceId` меняется при каждом запуске сервера. Это не стабильный id
  сервера, а признак «тот же экземпляр»; после перезапуска сессии исчезают и
  клиент проходит рукопожатие заново.
- `clientId` — стабильный id установки из `X-Client-Id`. Он переживает
  обновление приложения и различает машины с одинаковой версией. `deviceId` —
  короткий хеш заголовков `X-Client-*`: запасной ключ группировки для старых
  клиентов и поле журнала. Ни то, ни другое не является границей
  безопасности.
- TTL сессии по умолчанию 60 секунд, heartbeat — 20 секунд. Любой запрос и
  `PUT /client/session` продлевают сессию. Открытый SSE тоже продлевает её:
  сервер обновляет `lastSeenAt` на ping.
- Закрытие вкладки ускоряет `PUT /client/session` с `{"closing": true}` или
  обрыв последнего SSE. Сессия удаляется через `closeGrace` (5 секунд), если
  за это время не пришёл обычный запрос, heartbeat или новое SSE.
- `410 session_expired` означает, что запрос не выполнен и его можно
  безопасно повторить после нового рукопожатия.
- `400 session_required` — заголовка нет. Исключения: `/health`,
  `/client/probe`, `/client/handshake`, `/client/pairing/claim`,
  `/client/trust/recover` и публичные `/companion/*`. Последние работают по
  Bearer без сессии (сопряжение) или по секрету окна загрузки (компаньон):
  устройство ещё не допущено, заперто требованием сопряжения или вообще
  является телефоном без агента.
- `PUT /client/session` принимает `{"focused": true, "activeChatId": "..."}`
  для присутствия, необязательную `presenceRevision` и `{"closing": true}`
  для отложенного закрытия вкладки. Новый клиент добавляет
  `"visibility": "foreground" | "background" | "locked"`, `"idleMs"` — возраст
  последнего ввода, нажатия или прокрутки, — и `"activeChatAtEnd"` — виден ли
  конец открытой ленты. Новый клиент также присылает `openChatIds`, `activeArea`
  (`chats`, `inbox`, `projects`, `hosts`, `settings`) и `activeProjectId`:
  рабочая область нужна другому экрану для handoff. Для режима follow
  следящий экран получает `followSession` — fingerprint источника, а источник
  публикует `lastVisibleSeq` — `seq` верхнего видимого сообщения (`null` — у
  конца ленты). Поле `followSession` сервер принимает и в heartbeat: клиент
  может восстановить наблюдение после переподключения, если знает источник. Сервер применяет
  присутствие, только если
  ревизия больше уже принятой, поэтому heartbeat, ушедший раньше свежего
  запроса, не откатывает фокус и открытый чат. Запрос с устаревшей ревизией
  всё равно продлевает сессию, а ответ возвращает принятую ревизию: клиент,
  чей номер отстал (например, две вкладки делят сессию), догоняет сервер
  следующим запросом. Рукопожатие возвращает текущую `presenceRevision`,
  чтобы reload продолжал нумерацию, а не начинал её заново.
- `focused` сам по себе не означает «пользователь здесь». Сервер считает
  устройство активным, только если приложение на экране, а последнее
  взаимодействие было недавним (`idleMs` меньше таймаута, по умолчанию 5
  минут). Открытое и забытое окно не подавляет push и уступает активному
  телефону. `activeChatAtEnd` уточняет видимость: если пользователь читает
  старые сообщения, уведомление о новом всё равно уместно.
- `mode: monitor` не является авторизацией и не ослабляет проверку доверия:
  это маршрутизация внимания. Такой экран не подавляет push, не становится
  адресатом `attention` и не переносит рабочую область при handoff. Адресный
  push пропускает устройство, пока у него есть только сессии монитора; после
  закрытия доски офлайн-устройство снова считается адресатом. Собственные
  `DELETE /client/session` и SSE монитора работают как у обычного экрана,
  чтобы доска корректно закрывалась и обновлялась.
- `GET /client/sessions` возвращает все клиентские сессии и помечает текущую;
  `id` и `currentSessionId` — короткие fingerprint, а `resumeSecret` в список
  не попадает. У сессии есть `visibility`, `lastInteractionAt`,
  `activeChatAtEnd`, `openChatIds`, `activeArea`, `activeProjectId`,
  `followSession` (fingerprint источника в режиме follow), `lastVisibleSeq`
  (верхнее видимое сообщение), `mode` (`interactive` или `monitor`), `active`
  (экран действительно активен), `capabilities`
  (присланный манифест или `null` у старого клиента),
  `capabilitiesRevision` (последняя принятая ревизия манифеста), `attention`
  (именно это устройство должно показывать системные уведомления) и `control`
  (пользователь вручную выбрал устройство основным). `active` считается для
  каждого экрана отдельно, `attention` — для устройства: адресат выбирается по
  последнему взаимодействию, а при отсутствии активных — по свежести
  присутствия, чтобы событие не всплыло сразу на всех экранах. Если задан
  `controlDeviceKey`, `attention` остаётся на этом устройстве, пока у него есть
  живой экран. Снимок и событие `clientSessionsChanged` несут `supportsControl`
  и `controlDeviceKey`. `DELETE /client/session` закрывает текущую; `DELETE
  /client/sessions/{id}` убирает другое подключение по тому же fingerprint.
  Второй маршрут идемпотентен и нужен для зависших экранов, а не для отзыва
  доступа: открытый экран сможет пройти рукопожатие заново. Изменения состава
  сессий и присутствия приходят событием `clientSessionsChanged` со снимком и
  `presenceRevision`; неизменённый heartbeat его не порождает. Смена набора
  активных экранов по idle-таймауту тоже приходит событием: отложенная карточка
  должна переехать на устройство, которое пользователь взял в руки. Снимок
  избавляет каждое окно от отдельного `GET /client/sessions` на каждое
  изменение. В снимок входит и `deviceName`: список экранов показывает
  понятное имя вместо отпечатка приложения, а старый сервер это поле не
  присылает.
- `GET /client/devices` возвращает постоянный реестр устройств: `id`, `name`,
  `platform`, `app`, `version`, `firstSeenAt`, `lastSeenAt`, `capabilities`,
  `capabilitiesRevision`, `online`, `sessionCount`, `current` и `control`. В отличие от сессий
  устройство остаётся в списке после закрытия всех окон и перезапуска сервера.
  `PATCH /client/devices/{id}` принимает `{"name": "Рабочий Mac"}` и сохраняет
  имя: пробелы обрезаются, управляющие символы удаляются, пустое имя и строка
  длиннее 64 символов получают `400 bad_device_name` и не обрезаются молча.
  `DELETE /client/devices/{id}/sessions` убирает остальные экраны устройства,
  кроме текущего. Это уборка представлений, а не отзыв доступа: открытые экраны
  пройдут рукопожатие заново. `clientId` и имя устройства — маршрутизация и
  подпись, а не граница безопасности.
- Ручной выбор основного устройства. `PUT /client/devices/{id}/control` делает
  устройство адресатом уведомлений и продолжения работы, пока у него есть живой
  экран. `DELETE /client/devices/{id}/control` снимает выбор, если основным было
  это устройство; отпускание с другого устройства ничего не меняет. Оба
  маршрута идемпотентны и отвечают `204`. Неизвестное устройство получает `404
  device_not_found`, известное без живых экранов — `409 device_offline`. Когда
  исчезает последний экран выбранного устройства, сервер сбрасывает выбор и
  возвращается к вычисленному `attention`. Это маршрутизация внимания, а не
  авторизация: `control` не даёт прав на действия и не заменяет проверку
  `trusted`.
- Handoff чата. `POST /client/handoff` с `{"chatId": "…", "targetSession":
  "<fingerprint>", "mode": "move"|"mirror", "anchorSeq": 42, "workspace":
  true}` создаёт запрос,
  а не сразу открывает чат. С `workspace: true` сервер собирает рабочую область
  источника из присутствия: активный чат, `openChatIds` (до 12), `activeArea` и
  `activeProjectId`; снимок уходит в `workspace` у `handoffRequested`,
  `GET /client/handoffs` и `handoffAccepted`. Для `move` владение появляется у
  всех чатов области, а `DELETE` снимает его по каждому; чат, уже принадлежащий
  третьему экрану, отклоняет запрос `409 chat_handed_off`. Целевой экран должен
  объявить `workspace: true`, иначе — `409 workspace_not_supported`.
  Целевой экран получает адресное SSE-событие
  `handoffRequested` и подтверждает его `POST /client/handoff/{id}/accept` или
  отклоняет `…/decline`; источник видит `handoffAccepted`/`handoffDeclined`.
  `mode: "move"` передаёт владение: после подтверждения сервер хранит владельца
  чата и поколение, а все изменяющие запросы к чату с другого представления
  получают `409 chat_handed_off`. Это и маршруты `/chats/**` (сообщения,
  черновик, правки, очередь, метаданные, ход), и решения по карточкам
  (`PUT /approvals/{id}/decision`, `/questions/{id}/answer`,
  `/approvals/{id}/draft`, `/questions/{id}/draft`,
  `/edit-file-changes/{id}/decision`): чат берётся из живой карточки, а не из
  тела запроса. Исключение — отказ подтверждения: остановить опасное действие
  можно с любого экрана. Чтение и присутствие остаются доступны наблюдателю;
  отметка прочтения — нет, потому что двигает общий курсор чата. `mode: "mirror"`
  открывает тот же чат, не отбирая
  управление; если целевой экран объявил `follow: true`, после подтверждения
  сервер включает ему режим слежения: `followSession` в снимке присутствия,
  переход за `activeChatId` и `lastVisibleSeq` источника, а изменения чата с
  этого экрана отклоняются `409 follow_mode_read_only`. Слежение выключается
  идемпотентным `DELETE /client/follow`, а также исчезновением источника или
  сессии. Старый клиент без `follow` получает разовое открытие чата.
  `DELETE /client/handoff/{id}` отменяет запрос или уже принятую
  передачу и снимает владение; так источник возвращает управление себе.
  `GET /client/handoffs` возвращает `pending`, `outgoing` и `active` с
  ревизией: после обрыва SSE клиент не теряет баннер. Запрос живёт 2 минуты;
  исчезновение целевой или исходной сессии отменяет его, а исчезновение
  владельца снимает блокировку. Целевой экран обязан объявить `handoff: true`
  в манифесте, иначе запрос получает `409 handoff_not_supported`. Сырые
  `sessionId` наружу не отдаются, только fingerprint. Handoff не останавливает
  ход агента: целевой экран догоняет `turnSnapshot`, как при обычном открытии
  чата.
- Запрос агента к устройству. `POST /client/device-requests` с `{"action":
  "openDiff", "deviceId": "…", "chatId": "…", "title": "…", "payload": {...},
  "requestId": "…", "expiresInMs": 120000}` создаёт адресный запрос.
  Действия закрыты: `openDiff`/`openFile` требуют `diffView`, `screenshot` —
  `camera`, `confirm` — `approvalActions`, `openTerminal` — `terminal`;
  `confirm` и `openTerminal` destructive и уходят только устройству, чья
  сохранённая политика подтверждений разрешает destructive. Без `deviceId`
  сервер выбирает живое устройство с нужной возможностью, предпочитая основное
  и текущее внимание. Повтор с тем же `requestId` (или тем же адресатом,
  действием, чатом и payload) возвращает первый запрос. Ответ — `202` с
  `request.revision`, `requestId`, `action`, `targetCapability`, `deviceId`,
  `payload`, `origin`, `expiresAt` и `status`.
  Устройство получает адресное SSE `deviceRequested`; снимок
  `GET /client/device-requests` возвращает только его ожидающие запросы и
  `supportsDeviceRequests: true`. Подтверждение `POST
  /client/device-requests/{id}/accept` с `{"result": {...}}` и отказ `POST
  …/decline` с `{"reason": "…"}` возвращают итог; `deviceRequestResolved`
  приходит тому же устройству. Отказ доступен с любого экрана устройства,
  подтверждение — только с экрана, который объявил возможность, а destructive
  ещё и с доверенного. Чужая установка получает `403
  device_request_wrong_device`, неизвестная возможность — `409
  device_capability_not_supported`, офлайн — `409 device_offline`, нет
  подходящего устройства — `409 no_capable_device`, destructive без доверия
  — `403 device_not_trusted`, destructive при политике `safe` —
  `403 device_destructive_forbidden`. Запрос живёт две минуты, снимается при
  удалении чата и исчезновении последнего экрана устройства, а срок и отмена
  завершают ожидание агента. Встроенные инструменты `device_list` и
  `request_device` вызывают тот же сервис и ждут решения. `accepted` в
  инструменте означает решение пользователя, а не доказательство, что клиент
  открыл diff или сделал снимок.
- Гостевой доступ по QR. `POST /client/handoff/guest` с `{"chatId": "…",
  "scope": "read"|"approve"}` открывает ссылку на один чат для экрана без
  `clientId` и без клиентской сессии. Ответ содержит `secret`, `path: "/handoff"`
  и `expiresInMs`; ссылка собирается как `…/handoff#s=<secret>`. Секрет в
  открытом виде не хранится, в памяти реестра только `SHA-256`. Гостевой экран
  открывает `/handoff`, вызывает `POST /api/v1/handoff/claim` и получает
  `code`, `chatTitle`, `scope` и срок. Код привязан к записи: владелец вводит
  его на исходном устройстве в `POST /client/handoff/guest/{id}/confirm`.
  Неверный код — `400 guest_handoff_code_invalid`; после пяти ошибок ссылка
  закрывается (`403 guest_handoff_attempts_exhausted`). После подтверждения
  `POST /api/v1/handoff/status` отдаёт `capability` и `generation`; с этой
  capability `GET /api/v1/handoff/chat` возвращает последние 200 сообщений,
  состояние хода и, для `approve`, ожидающие подтверждения. Гость не может
  писать в чат, менять черновик или очередь: у него нет ни `sessionId`, ни
  мутирующих маршрутов. Для `approve` разрешены только `allowOnce` и `deny`
  (`PUT /api/v1/handoff/approvals/{id}`); опасное действие по живой карточке
  всё равно требует доверенного устройства. Решение, меняющее чат, после
  передачи другому экрану отклоняется `409 chat_handed_off`, а `deny` проходит
  как остановка с любого экрана. Ссылка живёт 15 минут; `DELETE
  /client/handoff/guest/{id}`, удаление чата, исчезновение исходного экрана и
  истечение срока закрывают доступ. Исходный экран получает адресные события
  `guestHandoffApproved` и `guestHandoffClosed`; гостевой экран узнаёт о конце
  доступа следующим опросом `status` или `chat`.
- Сопряжение и доверие. `POST /client/devices/self/pair` ставит ключ текущему
  устройству без кода и возвращает его `deviceToken`. Это первый шаг, пока
  требование выключено, и восстановление после потери ключа: новый ключ
  заменяет старый. `POST /client/pairing/start` открывает окно на 5 минут
  и возвращает `{id, code, expiresAt, ttlSeconds}`; код показывается один раз,
  в памяти сервера лежит только `SHA-256`. Начинать сопряжение может только
  уже сопряжённое устройство, иначе ответ — `403 device_not_paired`.
  `POST /client/pairing/claim` принимает `{"code": "…"}` и заголовок
  `X-Client-Id`, а в ответ отдаёт `deviceToken` — ключ устройства. После этого
  рукопожатие с этим ключом получает `trusted: true`. Код одноразовый;
  неизвестный, истёкший и уже использованный код одинаково дают
  `403 pairing_code_invalid`. Отсутствие `X-Client-Id` — `400
  client_id_required`. Успешное погашение приходит событием `devicePaired` с
  `pairingId`, `deviceId`, `deviceName` и `trustedAt`: окно с кодом сразу
  показывает «устройство сопряжено».
  `PUT /client/devices/trust` с `{"required": true}` включает требование.
  Включить его может только сопряжённое устройство (иначе `403
  device_not_paired`); без хотя бы одного доверенного устройства ответ —
  `409 no_trusted_devices`. `expectedRevision` защищает от гонки двух окон:
  устаревшая ревизия даёт `409 trust_revision_conflict`. При включении сервер
  выпускает одноразовый `recoveryKey` и отдаёт его в ответе (сырой ключ
  возвращается только в этот момент, в базе хранится хеш). Выключение стирает
  старый ключ; следующее включение выдаст новый.
  `POST /client/trust/recover` с `{"recoveryKey": "…"}` работает без сессии и
  снимает требование на один раз: после успеха ключ стирается. Это калитка на
  случай, когда все ключи устройств потеряны. Неверный или уже использованный
  ключ — `403 recovery_key_invalid`.
  `DELETE /client/devices/{id}/trust` стирает хеш ключа и закрывает все окна
  устройства; отозванный ключ больше не принимается. Пока требование
  включено, последнее доверенное устройство отозвать нельзя —
  `409 last_trusted_device`. Список устройств отдаёт `trusted`, `trustedAt`, а
  снимок — `trustRequired`, `trustRevision`, `trustDegraded`,
  `recoveryKeySet`, `devicePaired` и `canPairCurrentDevice`.
  Политика подтверждений хранится отдельно от доверия:
  `PUT /client/devices/{id}/approval-policy` принимает `{"approvalPolicy":
  "none|safe|destructive", "expectedRevision": N}`. Снимки отдают
  `approvalPolicy` и `approvalPolicyRevision`; устаревшая ревизия — `409
  approval_policy_revision_conflict`. Самопарение и код дают только `safe`;
  повышение до `destructive` разрешено с уже полного устройства, а первый
  компьютер получает его локальным bootstrap: `{"bootstrap": true,
  "localToken": "…"}`. Токен лежит в `daemon.json` с правами `0600` и есть
  только у приложения на машине агента; одного loopback недостаточно, потому
  что SSH-туннель и reverse proxy тоже приходят с `127.0.0.1`. Запрос без
  токена получает `403 bootstrap_local_required`. Отзыв сбрасывает политику в
  `none`.
  `PUT /approvals/{id}/decision` проверяет сохранённую политику, а не
  `trusted`: `safe` не подтверждает destructive, `none` не подтверждает даже
  безопасные действия, `deny` разрешён всегда.
  Неявных исключений нет: при включённом требовании рукопожатие без ключа
  отклоняется и с `127.0.0.1`, и с удалённого адреса. `trustDegraded` означает,
  что доверенных устройств не осталось; такое рукопожатие получает `403
  device_trust_degraded`, и доступ открывает только ключ восстановления.
  `devicePaired` и `canPairCurrentDevice` считаются по представлению, а не по
  записи в реестре: потерянный ключ делает `devicePaired: false` и снова
  разрешает `self/pair`, пока требование выключено. Клиент включает требование
  на несопряжённом устройстве через самопарение: сначала `self/pair`, затем
  `PUT /client/devices/trust`.
- Загрузка с телефона. `POST /client/companion/grants` с `{"chatId": "…"}`
  открывает короткое окно и возвращает `{grantId, secret, code, expiresAt,
  expiresInMs, path, baseUrl, maxBytes, maxAttachments, allowText,
  allowAttachments, mode, chats}`. `secret` и `code` показываются один раз; в
  памяти
  сервера лежит только `SHA-256` секрета. `expiresInMs` — остаток срока по
  часам сервера: телефон и другой компьютер не должны зависеть от
  расхождения своих часов. Ссылка для QR — `…/companion#s=<secret>&c=<code>`:
  фрагмент не уходит на сервер и не попадает в журналы. Телефон открывает
  страницу без Bearer-токена и сессии, проверяет секрет через
  `POST /companion/claim` и добавляет материал через `POST
  /companion/upload` (base64, `clientUploadId`) и `POST /companion/text`.
  Сервер не перезаписывает черновик целиком: он дописывает вложения и текст с
  `expectedRevision` и при `409 draft_conflict` перечитывает его, а после
  успеха публикует `draftChanged`. Файл хранится в `companion_uploads/` и
  попадает в черновик как `AttachmentRef.id`; при отправке сообщения сервер
  подставляет байты, поэтому SSE не несёт содержимое. Повтор с тем же
  `clientUploadId` не создаёт второй объект. Окно живёт 10 минут, ограничено
  размером вложения из `attachmentMaxBytes` и числом вложений из лимита
  сообщения; `DELETE /client/companion/grants/{id}` закрывает его досрочно.
  События `companionUploadReceived` и `companionGrantClosed` видит только окно,
  открывшее QR.
  В режиме `deposit` запрос добавляет `"deposit": true` и `chatIds` — список
  основных чатов, которые телефону разрешено видеть и дополнять (не больше 20;
  скрытые субагенты и боковые ветки не открываются, основной чат всегда
  первый). `POST /companion/deposit` принимает `{chatId, kind,
  text, clientUploadId}`, где `kind` — `text`, `url` или `selection`; сервер
  проверяет, что `chatId` входит в окно, и кладёт текст в черновик цитатой.
  Контекст не уходит в модель до отправки с рабочего экрана, а ответ
  идемпотентен по паре «чат + clientUploadId». `upload` принимает тот же
  необязательный `chatId`, поэтому фото и файлы попадают в выбранный чат.
  Удаление чата убирает его из окна; удаление последней цели закрывает окно.
  Страница доступна на `GET /companion`. Демон слушает loopback по умолчанию,
  поэтому для телефона нужен SSH-туннель, VPN, обратный прокси или
  `--bind`; публичный адрес ссылки задаётся `--companion-url` или
  `PROBABLY_WORKS_COMPANION_URL`. Если адрес содержит путь
  (`https://host/pw`), страница шлёт запросы под тем же префиксом
  (`/pw/api/v1/companion/...`), поэтому прокси должен пересылать на демон
  весь `/pw/*`, снимая префикс.
- Push устройства: `PUT /client/devices/{id}/push` с `{"token": "…",
  "platform": "android", "utcOffsetMinutes": 180}` сохраняет токен в
  `SecretStore` и возвращает конверт `{deviceId, push}`. `platform` и
  `utcOffsetMinutes` необязательны: пустая подпись сохраняет уже известную
  платформу, а без смещения остаётся прежняя зона устройства. `PATCH` принимает
  `policy` (`all`, `decisions`, `off`), `quietHours` (`enabled`, `startMinutes`,
  `endMinutes`, `utcOffsetMinutes`) и `expectedRevision`; устаревшая ревизия даёт
  `409 device_push_conflict`. `DELETE` немедленно удаляет токен, оставляя
  политику. Токен никогда не возвращается в JSON, журнал и тексты ошибок;
  снимок устройства отдаёт только `hasToken`. Тест
  `POST /client/devices/{id}/push/test` уходит только этому устройству и без
  токена отвечает `409 device_push_not_configured`. Пустой `{id}` — `400
  bad_device_id`.
- `PUT /client/subscriptions` принимает `{"chatIds": [...]}` — чаты, тяжёлые
  события которых нужны этому экрану. Пока клиент не прислал список, он
  получает всё как старый клиент. После первого запроса дельты ответа, полная
  очередь, сообщения и снимок хода приходят только для указанных чатов.
  Карточки, закрытие хода, удаление чата и присутствие остаются глобальными:
  они нужны уведомлениям и бейджам даже там, где чат не открыт. Пустой список
  допустим: окно не держит ни одного чата.
- Один экземпляр сервера использует один API-токен. Токен — не пользователь и
  не делит сессии; несколько сессий — это окна/устройства, а не несколько
  пользователей.

Устройство и ограничения описаны в [MULTI_VIEW.md](MULTI_VIEW.md).

`GET /settings` отдаёт снимок настроек агента и каталога моделей; язык и тема
интерфейса остаются настройками клиента и в API не входят. Ключи OpenRouter и
llama.cpp принимаются только тем же `SecretStore`, что использует демон, и никогда не
возвращаются: клиент видит лишь последние три символа. Тело запросов ограничено
8 MiB, чтобы несколько вложений помещались в одно сообщение. Кроме размера
тела, API ограничивает частоту запросов по IP (`429` с `Retry-After`), число
одновременных запросов (`503 server_busy`) и время обработки маршрута
(`504 request_timeout`). SSE не попадает под общий таймаут: поток живёт до
отключения клиента. Внутренняя ошибка возвращается как нейтральный
`internal_error`, детали остаются в журнале приложения.

`GET /chats/{id}` отдаёт чат, сообщения, запуски инструментов и текущие
карточки (`approvals`, `questions`, `editFileChanges`). У вопроса и
подтверждения есть `answerDraft` (`text`, `revision`, `authorName`,
`authorClientId`, `own`, `updatedAt`): это общий черновик ответа или причины
отказа. `PUT /questions/{id}/draft` и `PUT /approvals/{id}/draft` принимают
`text` и необязательный `expectedRevision`; `text` обязателен и должен быть
строкой, иначе ответ — `400 bad_draft`, а не молчаливая очистка общего
черновика. Устаревшая ревизия получает `409 draft_conflict`, закрытая
карточка — `404 question_not_found` или `approval_not_found`. Ответ содержит
новую версию в `draft`. `own` вычисляется для каждого соединения: подпись
«печатает …» показывается только там, где текст пришёл с другого устройства.
`PUT /chats/{id}/presence`
идемпотентно регистрирует карточки после перезапуска — как открытие чата в GUI.
`DELETE /chats/{id}/turn` останавливает текущий ход; повторный вызов безопасен.

`POST /chats/{id}/side-chats` создаёт боковую ветку от сообщения
`{"messageId": "...", "title": "..."}`. Ветка получает `kind: "side"`,
`parentChatId` исходного чата и `originMessageId`; история до выбранного
сообщения копируется, основной чат не меняется. Начать ветку от шага
инструмента нельзя: копия закончилась бы вызовом без результата, поэтому
маршрут отвечает `404`, а экран предлагает действие только у финального
ответа. `GET /chats/{id}/side-chats` возвращает уже открытые ветки, свежие
сверху. Ветки не попадают в `GET /chats`, в непрочитанное и входящие: это
вспомогательный разговор, который открывается из сообщения. Поддержку
маршрутов сервер сообщает полем `supportsSideChats` в рукопожатии.

`GET /chats/{id}/host-handoff` принимает `targetHostId` и необязательный
`targetWorkspace`, ничего не копирует и отдаёт снимок переноса: хосты,
исходную и целевую папку, `sourceExists`, `targetExists`, `targetEmpty`,
`workspaceTransfer`, `maxBytes` и `issue`. `issue` — `null` или причина,
по которой перенос отклонят: `same_host`, `workspace_source_missing`,
`workspace_source_not_directory`, `workspace_target_not_directory`,
`workspace_target_not_empty`, `workspace_target_not_safe`,
`workspace_linked_worktree`. `POST /chats/{id}/host-handoff` с тем же
`targetHostId`, необязательными `targetWorkspace` и `expectedRevision`
копирует рабочую папку и возвращает `{chat, workspaceCopied, workspace,
bytes}`. Снимок включает `.git` и незакоммиченные файлы; целевая папка должна
отсутствовать или быть пустой, а перенос во время хода отклоняется `409
chat_running`. На всё время копирования новые ходы для этого чата тоже
получают `409 chat_running`, чтобы tar не снимал дерево, в которое уже пишет
агент. Ошибки целостности и копирования — `409` с кодом `workspace_*` или
`chat_conflict`; если чат изменился после копирования, уже созданный снимок
убирается. Маршрут действует в пределах одного агента: между разными
демонами переноса нет.

Снимок чата (`GET /chats`, `GET /chats/{id}` и ответ `PUT /chats/{id}/read`)
несёт `lastReadSeq`, `lastMessageSeq`, `unreadCount` и `readRevision`.
`lastReadSeq` — общий для всех устройств read-horizon: максимум `seq`, который
пользователь прочитал до конца. `unreadCount` считает сообщения агента и
служебные строки после курсора; собственные сообщения пользователя и `tool`
счётчик не поднимают. `PUT /chats/{id}/read` принимает `seq`, двигает курсор
только вперёд и ограничивает его последним записанным сообщением: устаревший
снимок не может «прочитать» то, чего клиент не видел. Позиция прокрутки
остаётся локальной у устройства и в курсор не входит. Курсор никогда не бывает
выше последнего сообщения: перезапись истории (правка или перегенерация) и
удаление последнего сообщения откатывают его к последнему уцелевшему, иначе
новые сообщения на освободившихся `seq` выглядели бы прочитанными.

`GET /attention` возвращает снимок входящих: `revision`, `unreadTotal`,
`items`, `snoozed` и `pause`. `unreadTotal` — готовое число непрочитанного по
всем основным чатам, включая отложенные: его используют бейдж приложения,
вкладка браузера и push. Сумма считается сервером, поэтому прочтение на
одном устройстве уменьшает бейдж на всех остальных. Поле присутствует
всегда, даже со значением `null`: `null` означает старый сервер, и клиент
считает сумму по снимку списка чатов. У каждого чата в `items` есть `chatId`, `hostId`, `projectId`, `title`,
`reasons`, готовые карточки `approvals`/`questions`/`editFileChanges`,
`unreadCount`, `lastReadSeq`, `lastMessageSeq`, `running`, `turnAt` и
`updatedAt`. `reasons` — `approval`, `question`, `editFiles`, `failed`,
`stepLimit`, `budget`, `stalled` или `unread`. Снимок собирается из списка
чатов, курсора прочтения, карточек брокера и сохранённого проблемного
завершения хода; отдельной таблицы входящих нет. Проблемное завершение
(`failed`, `stepLimit`, `budget`, `stalled`) хранится в `chat_attention_states`
и переживает перезапуск: его снимает новый ход или
`DELETE /attention/{chatId}`, а чтение чата не снимает. Непрочитанное
снимается обычным `PUT /chats/{id}/read`. Карточки в снимке можно закрыть
существующими `PUT /approvals/...`, `PUT /questions/...` и
`PUT /edit-file-changes/...`; продолжение хода после лимита — `PUT
/chats/{id}/turn`. `revision` монотонна: запоздавший ответ `GET /attention`
не должен вернуть уже закрытую карточку.

`GET /actions` возвращает короткий журнал отмен: `windowSeconds` и `actions`.
У действия есть `id`, `kind` (`chatDelete`, `queueRemove`, `attentionDismiss`
или `settingChange`), `targetId`, `title`, `createdAt`, `expiresAt` и
необязательный `origin`. `POST /actions/{id}/undo` применяет сохранённый
снимок и возвращает свежий список. Окно — 30 секунд; истёкшее действие
получает `410 action_expired`, исчезнувшая цель — `409 action_target_missing`,
неизвестный id — `404 action_not_found`. Удаление чата сначала скрывает его
вместе со скрытыми потомками и возвращает `chatIds`; отмена возвращает чат в
список, но не открывает маршрут заново. Выбор модели пишет id и режим
рассуждения одной записью `PUT /settings`, поэтому отмена возвращает оба
значения. Необратимые действия в журнал не попадают, поэтому кнопка
«Отменить» не обещает откат команды или ответа агенту. После окна запись
удаляется, а мягко удалённый чат физически очищается по таймеру сервиса или
при следующем обращении к журналу.

`PUT /attention/{chatId}/snooze` откладывает напоминание о чате до `until`
(ISO-8601), а `DELETE /attention/{chatId}/snooze` снимает его. Пока срок не
наступил, чат не попадает в `items` и в дайджест и не присылает системных и
push-уведомлений; сам чат при этом открывается как обычно. `snoozed` в снимке
присутствует всегда, даже пустым: по нему клиент отличает новый сервер от
старого. Он содержит `chatId`, `until` и `revision` — по нему окна показывают
срок и предлагают вернуть чат раньше. Срок один на все устройства и хранится в
`chat_attention_snoozes`, поэтому переживает перезапуск. Повторный `PUT`
сдвигает срок, а не создаёт второе напоминание; срок в прошлом — `400
snooze_in_past`, неизвестный чат — `404 chat_not_found`. По наступлении срока
сервер убирает запись и возвращает чат в снимок. Если чату есть что решать, он
публикует `attentionDue` с `chatId` и отправляет системное напоминание; если
решать уже нечего, событие и напоминание не отправляются.

`PUT /attention/pause` выключает системные и push-уведомления до `until`
(ISO-8601) на всех устройствах, `DELETE /attention/pause` снимает паузу
раньше срока. `reason` — `focus`, `meeting` или `overnight`; неизвестное
значение получает `400 bad_field`, срок в прошлом — `400 pause_in_past`.
Поле `pause` в снимке присутствует всегда, даже со значением `null`: по нему
клиент отличает новый сервер от старого. Пока пауза действует, `items`,
курсор прочтения и карточки продолжают обновляться, но уведомления не
показываются. Запись одна на агента и живёт в `notification_pauses`, поэтому
срок общий для всех устройств и переживает перезапуск. По окончании срока
сервер убирает запись, собирает `GET /attention/digest` и, если он не пуст,
публикует SSE `notificationDigestDue` с тем же телом, что и `GET
/attention/digest`, и отправляет одно системное уведомление. Пачка
запоздавших уведомлений не показывается. Ручное `DELETE` паузы дайджест не
отправляет.

`GET /attention/digest` возвращает сводку «пока вас не было»:
`newMessages`, `finishedTurns`, `approvals`, `questions`, `editFileChanges`,
`problems` и `items` с теми же счётчиками по чатам. Сводка строится по общему
курсору прочтения, поэтому прочитанное на одном устройстве не появляется на
другом. `finishedTurns` считает видимые ответы агента после курсора без вызовов
инструментов: промежуточные шаги хода и пустые шаги без текста и вложений
готовым ответом не считаются.
Субагенты и отдельная таблица событий в дайджест не входят — он всегда
отражает текущее неразобранное состояние. Маршрут необязателен для старых
демонов: клиент просто не показывает карточку, если получил `501
not_supported`.

`GET /agent/overview` возвращает пульт агента: `revision` и `items`. У каждого
чата есть `chatId`, `hostId`, `projectId`, `title`, `model`, `running`,
`paused`, `pauseRequested`, `queue`, `pendingApprovals`,
`pendingQuestions`, `pendingEditFileChanges`, `activeTool`, `promptTokens`,
`completionTokens`, `contextLength`, `dailyCostUsd`, `dailyBudgetUsd` и
`updatedAt`. В снимок попадают только чаты, у которых есть идущий или
приостановленный ход, очередь, ожидающая карточка или активный запуск
инструмента; обычный непрочитанный чат остаётся в списке чатов и во
«Входящих». `activeTool` содержит `runId`, `name`, `status`, `command`,
`argsPreview` и `startedAt`. Текст элементов очереди обрезан: пульт показывает,
что ждёт хода, а полный текст и вложения открываются в чате. `revision`
монотонна, поэтому запоздавший ответ HTTP не возвращает уже снятый ход.
Изменения приходят SSE-событием `agentOverviewChanged` с тем же телом. Снимок
не журналируется для повтора: после переподключения клиент перечитывает
`GET /agent/overview`, а не собирает промежуточные состояния.

SSE отдаёт `turnStarted`, `turnFinished`, `pauseChanged`, `messageAdded`, `textDelta`,
`undoChanged`,
`reasoningDelta`, `turnSnapshot`, `runChanged`, `runClaimChanged`,
`queueChanged`, `failure`,
`trustNeeded`, `usage`, `stateChanged`, `chatChanged`, `chatDeleted`,
`chatReadChanged`, `stateAreaChanged`, `draftChanged`, `draftCrdtChanged`,
`draftPresenceChanged`, `draftPresenceLeft`, `approval`,
`approvalResolved`, `approvalDraftChanged`, `question`,
`questionResolved`, `questionDraftChanged`, `editFileChanges`,
`editFileChangesResolved`,
`agentOverviewChanged`, `chatStatusChanged`, `clientSessionsChanged`,
`handoffRequested`,
`handoffAccepted`, `handoffDeclined`, `handoffCancelled`, `handoffEnded`,
`companionUploadReceived`, `companionGrantClosed`,
`guestHandoffApproved`, `guestHandoffClosed`,
`attentionDue`, `notificationDigestDue`, `modelRuntime`, `localModels`.
`reset` — служебное
событие без `id:`, сообщающее, что продолжение журнала невозможно.
`modelRuntime` —
глобальное состояние загрузки моделей, не привязанное к чату; оно приходит и в
чат-фильтрованный SSE. `chatStatusChanged` несёт тот же снимок, что и
`GET /attention`, с новой ревизией: окно обновляет бейдж и список решений без
отдельного запроса. `attentionDue` с `chatId` сообщает, что срок «напомнить
позже» наступил и чату есть что решать: чат уже вернулся в `chatStatusChanged`,
а событие позволяет показать системное напоминание и объяснить, почему чат снова
здесь. Если решать нечего, событие не приходит. Оно приходит и в SSE,
отфильтрованный по чату. `notificationDigestDue` приходит после окончания
общей паузы уведомлений и несёт дайджест; окно показывает по нему одно
системное уведомление.

Каждое SSE-событие несёт `eventId` (в поле данных и в строке `id:`) и поле
`seq` — сквозной номер в рамках `instanceId`. В данных событие может нести
`origin` — подпись действия: `actor` (`user`, `agent` или `system`),
`sessionFingerprint`, `deviceKey`, `clientId`, `deviceName` и `at`. Сервер
строит origin пользовательского действия из сессии рукопожатия, а не из тела
запроса. `origin` есть у `approvalResolved` (вместе с `action`),
`questionResolved`, `editFileChangesResolved` (вместе с `choice`),
`turnFinished` при остановке или паузе хода и у элементов `queueChanged`;
элемент очереди помнит устройство, с которого его поставили, и своё намерение
(`kind`). Это подпись, а не разрешение: права по-прежнему проверяются до
записи действия.

Переподключение может продолжить журнал вместо полного перечитывания. Клиент
присылает `Last-Event-ID: <instanceId>:<seq>` (стандартный заголовок SSE) или
`GET /api/v1/events?afterSeq=<seq>&instanceId=<instanceId>`; сервер отвечает
заголовком `x-sse-replay: replayed` и доставляет только события с большим
`seq`. `afterSeq` без `instanceId` не принимается: после перезапуска сервера
номер из прошлой нумерации молча пропустил бы события нового экземпляра. Если
журнал уже не содержит нужного места, `instanceId` не совпал или номер
некорректен, сервер ставит `x-sse-replay: reset`, присылает событие
`reset` с причиной (`instance_changed`, `expired`, `unknown`, `invalid` или
`unavailable`) и клиент перечитывает снимки. Дельты ответа в журнал не попадают: после
переподключения клиент получает свежий `turnSnapshot`, а не склейку хвоста
текста. Новый сервер объявляет поддержку полем `supportsSseReplay` в
рукопожатии и снимке присутствия; старый клиент его игнорирует.

`handoffRequested` приходит только целевому экрану и содержит `handoffId`,
`chatId`, `chatTitle`, `fromSessionId`, `fromDeviceName`, `toSessionId`, `mode`,
`expiresAt`, `revision` и необязательный `workspace` — набор открытых чатов,
активный раздел и проект, если передают область. `handoffAccepted` рассылается
всем окнам: по `byCurrentSession` целевой экран отличает своё подтверждение от
чужого, а остальные понимают, почему чат стал доступен только для чтения; поле
`workspace` сообщает, что передана вся область. `canRelease`
отмечает участников передачи — только источник и владелец могут её снять;
третий экран видит чат только для чтения и кнопки возврата не получает. Отказ
`handoffDeclined` и отмена `handoffCancelled` адресованы участнику, который их
ждёт; `handoffEnded` снимает признак владения у всех, например когда владелец
закрыл экран или чат удалили. Причина уходит в поле `reason`: `expired` для
истёкшего запроса, `cancelled` для явной отмены, `session_gone` для
исчезнувшего экрана и `chat_deleted` для удалённого чата. Устаревшее событие
отбрасывается по `revision`, как `presenceRevision`.

`companionUploadReceived` приходит только представлению, открывшему QR, и
содержит `grantId`, `chatId`, `kind` (`attachment` или `text`), имя файла или
число символов и новую ревизию черновика. `companionGrantClosed` с причиной
`expired`, `revoked`, `completed`, `session_gone` или `chat_deleted` убирает
диалог, когда ссылка больше не действует.

`guestHandoffApproved` приходит только исходному экрану и содержит `grantId`,
`chatId`, `chatTitle`, `scope`, `deviceName` (подсказку браузера, не
идентификатор), `generation` и `expiresAt`. `guestHandoffClosed` с причиной
`expired`, `revoked`, `attempts_exhausted`, `session_gone` или `chat_deleted`
убирает диалог с QR: подтверждать больше нечего. Гостевой экран событий SSE не
получает — у него нет сессии, и он опрашивает `status`/`chat`.

Без `?chatId=` поток остаётся глобальным, но тяжёлые события открытых чатов
(`textDelta`, `reasoningDelta`, `messageAdded`, `turnSnapshot`, `runChanged`,
`usage`, `queueChanged`) приходят только для чатов из
`PUT /client/subscriptions`. Это не даёт каждому окну получать поток токенов
всех чатов. Дельты одного вида и чата склеиваются на коротком окне: один
токен не превращается в отдельное SSE-сообщение. `stateAreaChanged` тоже
склеивается, поэтому всплеск сообщений не заставляет список чатов
перечитываться на каждое из них.

`stateAreaChanged` сообщает, что общий ресурс изменился и его снимок нужно
перечитать. Области: `chats`, `projects`, `hosts`, `settings`, `models`,
`mcp`, `plugins`, `push` и `data`. Событие публикует доменный сервис через
`DomainChangeBus`, а не конкретный HTTP-маршрут: правка `mcp.json` снаружи и
фоновое изменение каталога моделей тоже доходят до окон. `chatChanged`
обновляет открытый чат; `chatDeleted` с `chatId` сообщает, что чат удалён, и
открытый экран закрывает маршрут, а не перечитывает пустую запись.
`undoChanged` несёт `windowSeconds` и `actions` — тот же снимок, что и
`GET /actions`. Действие адресуется `id` журнала; отмена применяется на
сервере, поэтому кнопка работает с любого устройства и не требует копии
объекта на клиенте. После окна запись исчезает, а мягко удалённый чат
физически очищается. Необратимые действия в журнал не попадают.
`chatReadChanged` несёт `lastReadSeq`, `lastMessageSeq`, `unreadCount` и
`readRevision`: соседнее окно уменьшает бейдж, но не двигает свою прокрутку. Удаление
чата и каскадная очистка истории публикуют событие по одному на каждый
удалённый чат, включая скрытых субагентов.
`queueChanged` несёт полную очередь и
`queueRevision` только подписчикам этого чата; `turnSnapshot` позволяет догнать
уже начатый ответ и несёт `paused`/`pauseRequested`.
`runClaimChanged` несёт `chatId`, `runId`, `reason` (`claimed`, `requested`,
`released`, `handoff`, `expired`, `session_gone` или `request_cancelled`) и
`claim` в той же форме, что и снимок. `ownedByCurrent` и `requestedByCurrent`
вычисляются для каждого соединения: событие одно на все окна. Lease истекает
через две минуты без ввода/изменения размера/повторного claim, поэтому
закрытый экран не блокирует терминал навсегда.
У каждого элемента очереди есть устойчивый `id` и `kind` (`steer` или `queue`). Изменение принимает этот
`id` и `expectedRevision`; если снимок уже устарел или элемент исчез, сервер
возвращает `409 queue_conflict` и ничего не меняет. Клиент перечитывает
`GET /chats/{id}/session`; если элемент ещё в очереди, повторяет действие по
тому же `id`, иначе показывает свежую очередь.
`approvalResolved`, `questionResolved` и `editFileChangesResolved` убирают
закрытые карточки у остальных клиентов. `draftChanged` сообщает, что черновик
чата изменил другой клиент; поле ввода обновляется по `draftRevision`, а
правки сообщений — по `messageEditsRevision`. `questionDraftChanged` и
`approvalDraftChanged` несут `chatId`, id карточки и новый `draft`; они
приходят подписчикам открытого чата, как тяжёлые события. Запоздавшее
событие отбрасывается по `draft.revision`. Если пользователь в этот момент
печатает, текст не затирается: клиент показывает выбор между своей и
серверной версией.

Текст черновика дополнительно хранится как CRDT. `GET
/chats/{id}/draft/crdt` отдаёт `{revision, draftRevision, state, draft}`, где
`draft` и `state` прочитаны из одной строки, а `PUT` принимает
`{"state": {...}}` и возвращает общий `state`, `text`, `revision`,
`draftRevision`, `stateChanged`, `textChanged` и `accepted`. Поле `accepted`
говорит, попало ли присланное состояние в ответ: `false` — сервер отклонил
старую эпоху, и клиент переносит на ответ все несохранённые правки; `true` —
состояние слито (возможно, сразу после этого история пересобрана), и
переносить нужно только ввод, появившийся после отправки. Одной эпохи в ответе
для этого мало: сжатие поднимает её уже после слияния. Слияние коммутативно и
идемпотентно: устаревшая база не конфликтует, а недостающие символы
добавляются; повтор того же состояния не двигает ревизию. `state` содержит
`epoch`: пока эпохи совпадают, состояния сливаются, а при смене эпохи сервер
не объединяет узлы и возвращает текущее состояние. Клиент переносит на него
локальную несохранённую правку и повторяет запрос. История сжимается после
отправки и при накоплении надгробий: новая пересборка поднимает `epoch` и
обрезает состояние до видимого текста, поэтому запись не растёт со временем.
Старый `PUT /draft` продолжает работать: сервер превращает присланный текст в
вставки и удаления относительно текущего состояния, поэтому правка старого
клиента не затирает чужие символы. `draftCrdtChanged` несёт полное `state` с
`epoch`, `revision` и `draftRevision`; при изменении видимого текста
публикуется и привычный `draftChanged`, чтобы списки и старые окна обновили
ревизию. Клиент, который получил от сервера `404`/`501` на маршрут CRDT,
больше его не вызывает и сохраняет текст полным снимком через `PUT /draft`.
Вложения и упоминания остаются на `PUT /draft` с `expectedRevision`: их не
восстанавливает слияние символов, поэтому конфликт вложений по-прежнему
требует явного решения.

`draftCrdtChanged` и события курсоров не попадают в журнал повтора SSE:
после обрыва окно перечитывает снимок чата, где уже есть актуальное
состояние, а частые курсоры вытесняли бы из журнала сообщения и карточки.

Курсор в общем черновике передаётся `PUT /chats/{id}/draft/presence` с
`offset` в code units и необязательным `selectionEnd`. Сервер хранит его
только в памяти, помечает `own` для отправителя и рассылает
`draftPresenceChanged`; запись без обновления истекает через 20 секунд.
`DELETE` снимает курсор раньше (уход из чата, закрытие окна).

`PATCH /chats/{id}` принимает `expectedRevision`. При несовпадении сервер
возвращает `409 chat_conflict`; клиент перечитывает чат и повторяет только
свои поля.

Редактируемые общие сущности тоже версионируются. `PUT /hosts/{id}`,
`PUT|PATCH /projects/{id}`, `PUT /mcp/servers/{id}`, `PUT /plugins/enabled` и
`PUT /push` принимают `expectedRevision` — `revision` снимка, на котором
основана форма. Устаревшая форма получает `409` с кодом `host_conflict`,
`project_conflict`, `mcp_conflict`, `plugin_conflict` или `push_conflict`;
сервер ничего не меняет. Без `expectedRevision` проверка не выполняется:
служебная запись и клиент без ревизии сохраняют объект, просто увеличивая
`revision`. Успешное сохранение попадает в снимок и событие
`stateAreaChanged`.

## Статическая web-сборка

`--web-dir` включает раздачу готового web-клиента тем же процессом. Файлы не
встраиваются в бинарник: сервер читает их из указанного каталога.

```bash
pw_server --web-dir web --print-token
```

Правила:

- `/api/**` всегда обслуживает API; статика не может перекрыть эти пути;
- `/api/v1/health` открыт, остальной API требует Bearer-токен;
- статика публичная и не расходует лимит API;
- неизвестный не-API путь без расширения получает `index.html` — это нужно
  для path-URL вида `/a/<profileId>/chats`;
- отсутствующий файл с расширением и отсутствующий ассет дают `404`, а не
  HTML;
- path traversal, скрытые файлы и symlink за пределы `--web-dir` отклоняются;
- `index.html` и точка входа Flutter отдаются с `no-cache`, ассеты — с
  коротким `max-age` и `ETag`.

Для bundled-варианта web собирается с `lib/main_web_hosted.dart` и
path-стратегией. Статический web-релиз использует `lib/main_web.dart` с
hash-навигацией и не требует rewrite. Подробности — в
[docs/web/SERVER_WEB.md](../web/SERVER_WEB.md).

При размещении web отдельно от сервера API остаётся на своём origin, а
`--allow-origin` разрешает запросы браузера. В bundled-варианте web и API
находятся на одном origin, поэтому CORS не нужен. Web должен находиться в
корне origin: клиент обращается к `/api/v1` от корня.

## Push-уведомления

Push выключен по умолчанию. Демон не делает ни одного сетевого запроса,
пока в настройках профиля не сохранены одновременно:

- `enabled: true`;
- URL push-relay;
- токен push-relay в `SecretStore`.

Это **push-relay**, отдельный HTTP-сервис, который принимает JSON
уведомлений и пересылает его в FCM/APNs, на почту или в другой транспорт.
Он не имеет отношения к relay удалённого доступа из
[REMOTE_RELAY.md](REMOTE_RELAY.md): тот работает по WSS и не принимает push
JSON.

`GET /push` возвращает `enabled`, `relayUrl`, `hasToken` и `revision`; сам
токен никогда не возвращается. `PUT /push` сохраняет настройки и принимает
`expectedRevision`, `POST /push/test` отправляет
тестовое событие. Если конфигурация неполная, тест завершается ошибкой
`push_not_configured`, а обычные уведомления молча пропускаются.

Push-relay получает JSON с типом события, заголовком чата, detail и временем.
Тело сообщений и вложения не передаются. Push-relay сам доставляет событие
в FCM/APNs, на почту или в другой транспорт.

При адресной доставке в запросе есть `deviceTokens` — только токены устройств,
которые прошли политику, тихие часы и проверку видимости чата. Push-relay не
решает, кого будить: он доставляет по этим токенам. Если ни один клиент ещё не
регистрировал токен, поле отсутствует и сохраняется прежний общий режим.
Отмена `cancel` уходит на все устройства с активным токеном, чтобы снять
карточку там, куда она была доставлена.

Для группировки и отмены в запросе есть устойчивые ключи:

- `noticeId` — ключ конкретного уведомления; повторная доставка с тем же
  ключом обновляет строку, а не добавляет вторую;
- `groupKey` — пара «чат + тип события». Push-relay группирует по нему
  карточки одного чата (`groupKey`/`threadIdentifier` на платформе);
- `collapseKey` — совпадает с `noticeId` и оставляет одну строку на карточку;
- `chatId`, `approvalId`, `questionId` — контекст для кнопок действия;
- `answerId` — ключ идемпотентности ответа на вопрос; повтор доставки с тем
  же ключом не создаёт второй ответ;
- `badge` — общее непрочитанное на момент отправки; устройство ставит его на
  иконку и в трей, чтобы число совпадало с открытыми окнами. `null` — счётчик
  недоступен, и push-relay не должен угадывать значение;
- `priority` — `high` для решений и проблем хода, `default` для остального;
- `actions` — набор действий, которые умеет получатель: `approve`, `deny`,
  `reply`, `open`; `replyInput: true` означает ввод текста прямо в
  уведомлении;
- `ttlSeconds` — срок актуальности доставки.

Отмена — отдельное событие `{"event": "cancel", "noticeId": ...}` на тот же
URL. Push-relay снимает ровно это уведомление на тех устройствах, куда оно
было доставлено. Политика выбора устройства остаётся на агенте: push-relay не
решает, кому показывать событие, и не хранит состояние карточек.

## Журнал доступа к API

Демон пишет отдельный JSONL-журнал `logs/api-access.log` с правами `0600`.
Он не смешивается с `app.log` и ротируется по размеру.

Пишутся только метаданные:

- время в UTC, `requestId`, метод и путь без query;
- статус, длительность, адрес TCP-клиента;
- результат авторизации (`ok`, `missing`, `invalid`);
- короткий fingerprint токена, а не сам токен;
- `instanceId` запуска, короткий fingerprint клиентской сессии и `deviceId`;
- код ошибки;
- для SSE — отдельные события `api.sse.open` и `api.sse.close`.

`requestId` создаёт HTTP-клиент и передаёт в заголовке `X-Request-Id`.
Сервер принимает только безопасный id (буквы, цифры, `.`, `_`, `:`, `-`,
до 64 символов), иначе генерирует свой. Итоговый id возвращается в
заголовке ответа и в поле `requestId` тела ошибки, поэтому запрос клиента
можно сопоставить с журналом сервера.

Клиент также передаёт `X-Client-Id`, `X-Client-App`, `X-Client-Package`,
`X-Client-Version`, `X-Client-Build`, `X-Client-Platform` и
`X-Client-Session`. Поля приложения и платформы попадают в журнал, чтобы по
инциденту было видно, какая версия приложения и на какой платформе сделала
запрос; из них же считается `deviceId`. `clientId` пишется коротким
fingerprint, сессия — тоже только fingerprint. Значения ограничены
120 символами, а `clientId` — 64.

Тела запросов, заголовки, query-параметры, сообщения и настройки в журнал
не попадают. Health-check не логируется. Ошибка записи журнала не меняет
ответ API.

Для разбора есть CLI:

```bash
# Сводка: события, статусы, авторизация, частые пути, медленные запросы
dart run packages/pw_server/bin/api_log.dart summary \
  --file=/path/to/logs/api-access.log

# Ошибки, 401 и запросы медленнее 1000 мс
dart run packages/pw_server/bin/api_log.dart problems \
  --file=/path/to/logs/api-access.log --slow-ms=1000

# Фильтрация: только 401, только SSE, конкретный путь
dart run packages/pw_server/bin/api_log.dart filter \
  --file=/path/to/logs/api-access.log --status=401
dart run packages/pw_server/bin/api_log.dart filter \
  --file=/path/to/logs/api-access.log --event=api.sse.close
dart run packages/pw_server/bin/api_log.dart filter \
  --file=/path/to/logs/api-access.log --path=/api/v1/chats --json
```

Путь по умолчанию — `logs/api-access.log` или значение
`PROBABLY_WORKS_API_LOG`.

## Локальный демон и GUI

После старта демон пишет `daemon.json` в каталог данных с правами `0600`:

```json
{
  "protocol": 1,
  "pid": 1234,
  "port": 7787,
  "localToken": "…",
  "startedAt": "2026-11-12T10:00:00.000Z"
}
```

Если OS-keyring доступен (Secret Service на Linux, Keychain на macOS), токен
хранится там и в файл не попадает. При headless-запуске без keyring или
`PROBABLY_WORKS_NO_KEYRING=1` в файле остаётся поле `token` как fallback.
`localToken` пишется всегда: это отдельный от API-токена секрет, которым GUI на
машине агента подтверждает bootstrap политики подтверждений. Он не даёт API-
доступа и удалённым устройствам не выдаётся.

GUI при старте:

1. читает файл;
2. проверяет protocol;
3. берёт токен из файла или OS-keyring;
4. проверяет `/health`;
5. проверяет токен через `/settings`;
6. при успехе собирает `LocalAgentApis` из `RemoteAgentApi` на
   `127.0.0.1` и **не открывает БД**;
7. при отсутствии демона запускает его и ждёт `daemon.json` до 15 секунд;
8. если запуск не удался, переходит в embedded-режим.

### Потеря демона

GUI слушает `AgentApi.statusChanges`. Если демон пропал:

- список чатов очищается, чтобы старые данные не выглядели живыми;
- открытый чат на вкладке чатов заменяется экраном нового чата;
- композер и чаты показывают «Сервер недоступен»;
- настройки остаются доступны: можно добавить новый профиль и переключиться;
  группы, которым нужен сервер, скрываются, а язык, тема и клавиши работают;
- проекты и хосты остаются доступны как разделы, но удалённые действия в них
  не выполняются до восстановления связи;
- удалённый профиль не удаляется, его токен сохраняется;
- кнопка «Повторить» делает `/health`, а после успеха списки перечитываются
  по `reconnect`-событию.

То же поведение использует web-клиент: он не поднимает локальный агент и
работает только с удалённым профилем.

### Автозапуск

Способ запуска зависит от поставки:

- **development** (`flutter run`, отладка из IDE) — `dart run
  packages/pw_server/bin/pw_server.dart --data-dir <support> --port 0`;
  скрипт ищется вверх от текущей директории, поэтому запуск работает и из
  корня репозитория, и из подкаталога;
- **сборка** — готовый бинарник `daemon/bin/pw_server` внутри пакета GUI
  (`daemon/bin/pw_server.exe` на Windows, `Contents/MacOS/daemon` на macOS).
  Демон собирается как `dart build cli` и несёт рядом `daemon/lib` с
  нативными библиотеками; подробности — в [PACKAGING.md](PACKAGING.md).

Перед запуском GUI проверяет, свободна ли блокировка БД. Если её держит другой
процесс, новый демон не запускается: GUI ждёт готовый `daemon.json` и
подключается к нему либо сообщает, что экземпляр уже запущен. Это защищает от
двух демонов и embedded-GUI на одной базе.

Переменные окружения:

- `PROBABLY_WORKS_NO_DAEMON=1` — не искать и не запускать демон, всегда
  работать embedded (отладка и тесты);
- `PROBABLY_WORKS_SERVER` — путь к скрипту или готовому бинарнику демона;
- `PROBABLY_WORKS_DART` — интерпретатор для development-запуска;
  если не задан, берётся `dart` из `FLUTTER_ROOT` или из `PATH`.

Когда keyring недоступен, токен остаётся в `daemon.json` с правами `0600`.
При остановке демон удаляет `daemon.json`.

## Токен

Токен — 32 случайных байта в base64url. Он хранится в `SecretStore` демона и
не пишется в логи. `--print-token`/`--rotate-token` печатают его явно.

Headless `SecretStore` — MVP: JSON-файл `0600` в каталоге `0700`. Ключ
OpenRouter и токен API можно задать переменными окружения:

- `PROBABLY_WORKS_OPENROUTER_KEY` или `OPENROUTER_API_KEY`;
- `PROBABLY_WORKS_HUGGINGFACE_TOKEN` или `HF_TOKEN` для закрытых репозиториев
  локальных моделей;
- `PROBABLY_WORKS_API_TOKEN`.

Ключ llama.cpp задаётся в настройках агента и хранится в том же `SecretStore`.

На Linux используется Secret Service через D-Bus, на macOS — Keychain через
`security`, на Windows — Credential Manager через FFI (`CredWriteW`/`CredReadW`).
Файловый fallback остаётся для headless-режима и при недоступном keyring.

## Планировщик

Отложенные задачи создаёт сам агент из чата инструментами `schedule_task`,
`list_scheduled_tasks` и `cancel_scheduled_task`: клиентского API у них нет,
поэтому и «напомни через десять минут», и разовые задачи ставятся одним
способом — сообщением в чат. Время отправки каждой реплики модель видит в самом
сообщении (`[sent at: ...]`), относительное время задаётся через `delay_seconds`.
Постановка и отмена оставляют запись запуска, поэтому видны в журнале шагов
чата (`schedule in 10m · <текст задачи>`, `cancel task <id>`); чтение списка
шага не создаёт.

Задача принадлежит своему шагу: id читается из его вывода (`scheduled task …`).
Поэтому удаление сообщения с шагом удаляет задачу, а форк переносит их вместе
под новыми id. Задачи ниже линии форка не переносятся сознательно.

Задачи лежат в таблице `scheduled_tasks` и переживают перезапуск. Демон раз в
15 секунд отправляет созревшие `pending`-задачи в их чаты и переводит в
`dispatched`. Результат хода остаётся в журнале чата. Задача с `dispatched`
после перезапуска повторно не отправляется.

Срока давности нет: всё, что созрело, пока приложение было закрыто, уходит
следующим проходом. Если опоздание больше часа, перед промптом добавляется
отдельное событие `scheduled task was due …, started … late`, чтобы модель не
приняла старое напоминание за свежее. Создавать задачи может только
пользовательский чат: субагент работает в скрытом чате и сообщает о
напоминании родителю в отчёте, а инструменты расписания ему не показываются.

Задачи без шага `schedule_task` (их создавал прежний HTTP API) относятся к
чату по времени создания: при правке истории удаляются те, что появились
позже переписываемого сообщения (граница строгая — при точности в секунду
одинаковое время считается предыдущим ходом), а форк переносит только задачи
выше линии.

На desktop встроенный в приложение агент запускает тот же таймер. На Android и
iOS дополнительно регистрируется периодическая фоновая задача WorkManager: она
поднимает приложение, когда оно закрыто, и прогоняет очередь. Проходы в фоне и
в приложении разделяет блокировка базы: пока приложение держит данные, фоновый
изолят очередь пропускает.

На iOS фоновая задача — `BGAppRefreshTask`. Ей нужны режим `fetch` в
`UIBackgroundModes`, идентификатор в `BGTaskSchedulerPermittedIdentifiers`
(`ios/Runner/Info.plist`) и перерегистрация обработчиков в `AppDelegate`.
Фоновый изолят — отдельный движок Flutter, поэтому `AppDelegate` регистрирует в
нём плагины через `WorkmanagerPlugin.setPluginRegistrantCallback`: без этого
`path_provider` и `shared_preferences` в нём недоступны и запуск падает.

Бюджет `BGAppRefreshTask` — десятки секунд, а ход агента может быть длиннее.
Задача считается отправленной до начала хода, поэтому оборванный системой ход
не повторяется: напоминание не задвоится, но и не доиграет. После фонового
хода обновление памяти проекта не выполняется — база закрывается сразу после
хода, а память обновится в следующем обычном ходе.

## Удалённый доступ и TLS

Встроенного TLS нет. Демон по умолчанию слушает `127.0.0.1`, а наружу его
выставляет отдельный reverse proxy. Не публикуйте порт демона напрямую:
API даёт выполнение команд, поэтому HTTP без TLS и авторизации недопустим.

### SSH-туннель

Самый простой вариант — пробросить loopback-порт:

```bash
ssh -N -L 7787:127.0.0.1:7787 user@server
```

В GUI добавьте удалённый профиль `http://127.0.0.1:7787` и токен демона.
Токен можно получить на сервере через `--print-token` или
`PROBABLY_WORKS_API_TOKEN`.

### Caddy

Caddy сам получает и обновляет сертификат Let's Encrypt:

```caddyfile
agent.example.com {
    reverse_proxy 127.0.0.1:7787 {
        flush_interval -1
    }
}
```

`flush_interval -1` отключает буферизацию, иначе SSE-события приходят
пачками.

### nginx

```nginx
server {
    listen 443 ssl http2;
    server_name agent.example.com;

    ssl_certificate     /etc/letsencrypt/live/agent.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/agent.example.com/privkey.pem;

    location / {
        proxy_pass http://127.0.0.1:7787;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        # SSE: без буферизации и с длинным таймаутом.
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 1h;
        proxy_send_timeout 1h;
    }
}
```

Для SSE не включайте `gzip` и не ставьте короткий `proxy_read_timeout`:
поток событий может молчать между шагами.

После настройки добавьте в GUI профиль:

```text
https://agent.example.com
```

и токен демона. Проверка: `GET /api/v1/health` должен отвечать без токена,
а `/api/v1/settings` — только с `Authorization: Bearer <token>`.

Рекомендуется также ограничить доступ по IP/VPN, включить rate limit на
прокси и не открывать порт демона в интернет.

## Ограничения MVP

- только loopback по умолчанию; удалённый доступ — через SSH-туннель, VPN или
  TLS reverse proxy;
- нет TLS внутри демона;
- без доступного keyring секреты и токен лежат в файлах `0600`;
- плагины в демоне работают через общий `pw_agent`; управление — через
  `/plugins`, Flutter-представления остаются в клиенте;
- GUI подключается к удалённому демону как к обычному профилю, а к локальному —
  через `daemon.json`. Демон и embedded-GUI делят БД и single-instance lock,
  поэтому одновременно работать может только один из них.
