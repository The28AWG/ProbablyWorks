# Провайдеры LLM: архитектура и добавление нового

## Статус

Провайдеры OpenRouter, llama.cpp и llamadart переведены на общую схему. Новый
провайдер добавляется адаптером, дескриптором и одной регистрацией;
каталог, API настроек, сервер, клиент и UI править не нужно.

`llamadart` отличается тем, что у него есть отдельная среда выполнения:
файлы, параметры и очередь живут в `LocalModelsService` и не зависят от
включённости провайдера. Подробности — в [LOCAL_MODELS.md](LOCAL_MODELS.md).

## Политика шагов

Дескриптор провайдера объявляет `stepPolicy`:

- `ProviderStepPolicy.standard` — цена вызова предсказуема, шаги
  ограничивают бюджеты хода (`maxTurnTokens`, `maxTurnCostUsd`,
  `turnMaxWallClock`) и общий аварийный потолок `maxAgentSteps`;
- `ProviderStepPolicy.economical` — накладные расходы вызова не измеряются
  (локальная модель, медленный сервер, скрытые затраты). Для такого
  провайдера всегда действует конечный `economicalMaxAgentSteps`, даже если
  общий потолок выключен (`maxAgentSteps: 0`).

`localModels` и `stepPolicy` не связаны: первый — свойство интерфейса,
второй — политика исполнения. Новый локальный провайдер помечается
`economical`, облачный — обычно остаётся `standard`.

Модель не узнаёт причину остановки: в ленту пишется тот же нейтральный
результат невыполненного вызова, что и при обычном лимите шагов. Причина
живёт в логах и интерфейсе.

Ключевые файлы:

- `packages/pw_agent/lib/providers/ai/llm_port.dart` — порт `LlmProvider`,
  `LlmModelInfo`, события и базовая реализация `LlmProviderBase`;
- `packages/pw_agent/lib/providers/ai/llm_provider_meta.dart` —
  `LlmProviderDescriptor`, `LlmProviderConfig`, `LlmProviderStatus`,
  `LlmKeyInfo`;
- `packages/pw_agent/lib/providers/ai/llm_provider_registry.dart` —
  `LlmProviderRegistry`: маршрутизация, префиксы моделей, статусы;
- `packages/pw_agent/lib/providers/ai/provider_settings_store.dart` —
  общие ключи настроек и секретов;
- `packages/pw_agent/lib/providers/ai/model_catalog.dart` —
  `ModelCatalogState.providers` и `providerStatuses`;
- `packages/pw_agent/lib/providers/ai/model_runtime.dart` и
  `model_runtime_service.dart` — необязательное состояние загрузки моделей
  (см. [MODEL_RUNTIME.md](MODEL_RUNTIME.md));
- `packages/pw_agent/lib/agent/loop/step_cap.dart` — эффективный потолок
  шагов с учётом политики провайдера;
- `packages/pw_agent/lib/agent/loop/turn_budget.dart` — бюджеты хода по
  токенам, стоимости и времени;
- `packages/pw_agent/lib/agent/api/agent_settings_api.dart` —
  `LlmProviderSettingsApi` и снимок настроек;
- `packages/pw_client/lib/src/remote_agent_api.dart` — HTTP-клиент
  `/providers/*`;
- `packages/pw_server/lib/src/api/api_server.dart` — маршруты
  `/providers/*`;
- `lib/features/settings/presentation/widgets/provider_section.dart` —
  общая карточка провайдера;
- `lib/app/guards/api_key_guard.dart` — «настроен хотя бы один провайдер».

## Автоматический выбор модели

Автоматический выбор включается в настройках (`autoModelSelection`) и
работает только для чатов, где явно выбрана модель «Auto». Новый чат при
включённой настройке открывается в этом режиме. Чат без собственной модели —
это обычная модель по умолчанию, а не автоматика: включение настройки не
должно незаметно менять старые чаты. Явно выбранная обычная модель чата и
запасная модель (`fallbackModel`) всегда важнее автоматики: первая задаёт
запрос, вторая перехватывает 429/5xx/404.

Настройки:

- `autoModelCheap` — модель для рутины; пусто — модель по умолчанию;
- `autoModelStrong` — модель для сложных задач; пусто — автоматика выключена;
- `autoModelThreshold` — порог сложности от 1 до 3, по умолчанию 2. Чем
  меньше порог, тем чаще выбирается сильная модель.

Обе модели должны быть известны каталогу и поддерживать tool calling. Модель
без инструментов не выбирается: агент не получает tools молча и не падает на
первом шаге. Если нужная по сложности модель не принимает вложения текущего
запроса, автоматика берёт другую настроенную модель, а когда не подходит ни
одна — возвращает выбор прежней цепочке с моделью по умолчанию. Совпадающие
дешёвая и сильная модели используются как есть, без отката к модели по
умолчанию.

Сложность считается детерминированно, без отдельного вызова модели:

| Сигнал | Вес |
|---|---|
| Запрос длиннее 1200 символов | 1 |
| Запрос длиннее 4000 символов | 2 вместо 1 |
| Есть вложения (3 и больше — вес 2) | 1 |
| Упоминаний файлов 3–7 (8 и больше — вес 2) | 1 |
| Блок кода, diff или трассировка стека | 1 |
| Слова о разборе, проектировании, миграции, безопасности и т. п. | 1 |
| История 40–99 сообщений (100 и больше — вес 2) | 1 |
| История уже сжата сводкой | 1 |

В выборе модели чата режим показан отдельным пунктом «Auto»; в `Chat.model`
он хранится как зарезервированный id `auto`, поэтому выбор синхронизируется
между устройствами без изменения схемы БД. Переключение на обычную модель
возвращает чат к явному выбору, переключение на «Auto» — к автоматике.
Выключение настройки не стирает сохранённый выбор: такой чат до повторного
включения использует модель по умолчанию, а пункт «Auto» исчезает из выбора.

Выбор фиксируется на весь ход: модель не меняется посреди задачи и не
обнуляет кэш префикса. Причина и счёт пишутся в лог (`auto model: …`).
Субагент использует ту же оценку, если у него не задана отдельная модель и
родительский чат работает в режиме «Auto»; иначе наследуется модель родителя.
Служебные проходы не отправляют литерал `auto`: сжатие истории берёт
фактически выбранную модель хода как запасную, а память проекта — модель
памяти, модель заголовков или модель по умолчанию.

Код: `packages/pw_agent/lib/agent/loop/auto_model.dart`.

### Decide-модель

Маршрут Auto можно уточнять отдельной моделью с OpenRouter Decisions API
(`LlmDecisionProvider`). Настройка `autoModelDecide` задаёт модель, а
`autoModelDecideMode` — когда её спрашивать:

- `off` — только детерминированная эвристика;
- `balanced` — decide-модель спрашивается, когда оценка отличается от порога
  не больше чем на единицу;
- `generous` — decide-модель спрашивается на каждом ходе Auto.

Запрос содержит только последний текст пользователя после `Redactor`, оценки
сложности и счётчики вложений, упоминаний и истории. История и результаты
инструментов не отправляются. Ответ — выбор `yes`/`no`; решение принимается
один раз на ход и кэшируется вместе с выбранной моделью. Таймаут, ошибка
провайдера или невалидный ответ оставляют детерминированное решение. Расход
decide-модели учитывается в дневном бюджете как служебный проход.

В настройках доступны только модели каталога с поддержкой Decisions API.
Пустая или недоступная decide-модель означает, что режим работает как `off`.
Сейчас Decisions API реализует только OpenRouter; локальные модели и другие
провайдеры участвуют как обычные дешёвая и сильная модели. Decide-модель
используется для основного чата; субагент остаётся на детерминированной
оценке.

Контракт OpenRouter (`/api/v1/chat/completions` и `/api/alpha/decisions`)
проверяется вручную скриптом `tool/ci/check_openrouter_api.dart`. Запускайте его
при обновлении пакета `openrouter` или перед изменением интеграции; в CI он не
входит.

## Как добавить провайдера

### 1. Адаптер

Реализуйте `LlmProvider` (или наследуйте `LlmProviderBase`, если у
провайдера нет собственных настроек и проверки) и задайте дескриптор:

```dart
const ollamaDescriptor = LlmProviderDescriptor(
  id: 'ollama',
  label: 'Ollama',
  modelPrefix: 'ollama:',
  defaultBaseUrl: 'http://localhost:11434',
  supportsBaseUrl: true,
  stepPolicy: ProviderStepPolicy.economical,
);

class OllamaLlmProvider implements LlmProvider {
  OllamaLlmProvider({required this.readConfig});

  final Future<LlmProviderConfig> Function() readConfig;

  @override
  List<LlmProviderDescriptor> get providers => const [ollamaDescriptor];

  @override
  Future<List<LlmProviderStatus>> configStatuses() async {
    final config = await readConfig();
    return [
      LlmProviderStatus(
        id: ollamaDescriptor.id,
        enabled: config.enabled,
        baseUrl: config.baseUrl,
        apiKeySet: config.hasApiKey,
        apiKeyTail: config.apiKeyTail,
      ),
    ];
  }

  @override
  Future<List<LlmProviderStatus>> statuses() async {
    // Проверка с сетью. Ошибку вернуть в status.error, не бросать.
  }

  @override
  Future<List<LlmModelInfo>> listModels() async {
    // Локальные id без префикса: реестр добавит его сам.
  }

  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    // request.model приходит с префиксом: снимите его через
    // ollamaDescriptor.localModelId(request.model).
  }
}
```

Требования к адаптеру:

- `listModels` возвращает локальные id и человекочитаемые названия;
- `statuses` не бросает: причина в `LlmProviderStatus.error`;
- `stream` бросает `LlmFailure` с причиной;
- секреты не попадают в статус и логи;
- вложения отправляются теми частями, которые реально понимает сервер.

Если сервер умеет сообщать состояние загрузки или управлять им, адаптер
дополнительно реализует `LlmModelRuntimeProvider`: снимок, поток изменений и
`load/unload` по локальному id. Возможность необязательная; провайдеры без неё
работают как раньше. Контракт и UI описаны в [MODEL_RUNTIME.md](MODEL_RUNTIME.md).

### 2. Регистрация

В `AgentCoreModule`:

```dart
@singleton
OllamaLlmProvider ollamaLlmProvider(LlmProviderSettingsStore settings) =>
    OllamaLlmProvider(readConfig: () => settings.read(ollamaDescriptor));

@singleton
LlmProviderRegistry llmProviderRegistry(
  OpenRouterLlmProvider openRouter,
  LlamaCppLlmProvider llamaCpp,
  OllamaLlmProvider ollama,
) => LlmProviderRegistry([openRouter, llamaCpp, ollama]);
```

После этого выполните `dart run build_runner build
--delete-conflicting-outputs` (в корне и в `packages/pw_agent`).

### 3. Проверки

Адаптер покрывается тестами:

- список моделей и названия;
- проверка статуса (успех и недоступный сервер);
- стрим текста и tool calls;
- вложения;
- ошибка сервера → `LlmFailure`.

Общие тесты реестра (`llm_provider_registry_test.dart`) проверяют
маршрутизацию, префиксы и изоляцию ошибок. Новый провайдер не требует
правок этих тестов.

## Повторы и транспортные ошибки

Повторы живут в одном месте — `packages/pw_agent/lib/providers/ai/llm_retry.dart`
(`LlmRetryPolicy` и `LlmRetryRunner`). Провайдер не заводит собственный цикл:
он только бросает `LlmFailure` с флагом `retryable`, при необходимости с
`retryAfter` из заголовка `Retry-After`. Новая точка вызова обязана оборачивать
`stream` или одиночный запрос в общий runner, а не писать паузы сама.

Политика по умолчанию: до четырёх попыток, паузы 1, 2 и 4 секунды, потолок
30 секунд. `Retry-After` соблюдается как минимум; если сервер просит ждать
дольше 30 секунд, запрос не повторяется, чтобы не держать ход пользователя.
Служебные вызовы (заголовок, сжатие истории, память проекта, диктовка)
используют короткую политику: две попытки без долгих пауз. Запрос
decide-модели не повторяется: у него есть жёсткий таймаут в 3 секунды.

Классифицируются не только объявленные провайдером ошибки, но и транспорт,
который может проявиться иначе: `SocketException`, `HttpException`,
`HandshakeException`/`TlsException`, `TimeoutException`, `IOException`,
`OSError`, `http.ClientException` и битый кадр ответа (`FormatException`).
Провайдер ловит `Exception`, а не `Object`: программная ошибка (`Error`)
всплывает как падение, а не выдаётся за отказ провайдера.
Отдельно проверяется стрим:
поток, который отдал текст, но закончился без `finish_reason`, и поток без
события `LlmCompleted` считаются оборванными и повторяются. Если попытка уже
отдала чанки, вызывающий слой получает сигнал перезапуска и очищает частичный
ответ, поэтому текст двух попыток не склеивается.

`404`/`modelNotFound` не повторяется: чат сразу переключается на запасную
модель. Туда же ведут исчерпанные повторы по `429` и `5xx`. Запасная модель —
решение агентского слоя, а не провайдера.

## Локальные модели

Провайдер `llamadart` не хранит адрес и ключ: его модели — установленные файлы
среды выполнения. Поэтому:

- `listModels` читает `LocalModelRuntime.installedModels()` и отдаёт
  `LlmModelInfo` с контекстом и флагом инструментов из параметров файла;
- `stream` снимает префикс `llamadart:` и делегирует генерацию среде;
- `LlmModelRuntimeProvider` отдаёт состояние памяти и команды load/unload;
- файлами, параметрами и очисткой управляет отдельный раздел настроек и API
  `/models/files`, а не карточка провайдера.

## Настройки и секреты

Общая схема:

- `provider.<id>.enabled` — `'true'`/`'false'` в `SettingsRepository`;
- `provider.<id>.baseUrl` — адрес сервера;
- `provider.<id>.apiKey` — ключ в `SecretStore`.

Старые ключи читаются для существующих профилей:

- `llamaCpp.enabled`, `llamaCpp.baseUrl`, `llamacpp.apiKey`;
- `openrouter.apiKey`.

При сохранении пишется новый ключ, старый удаляется: иначе чтение
вернулось бы к прежнему значению.

Переменные окружения:

```text
PROBABLY_WORKS_<ID>_KEY       # id в верхнем регистре, не-буквы → _
PROBABLY_WORKS_OPENROUTER_KEY # OpenRouter
OPENROUTER_API_KEY            # старый fallback OpenRouter
```

## API

Все провайдеры используют один интерфейс:

```text
GET    /providers
GET    /providers/{id}
PUT    /providers/{id}        {"enabled": true, "baseUrl": "..."}
POST   /providers/{id}/check
POST   /providers/{id}/key    {"key": "..."}
DELETE /providers/{id}/key
```

Состояние загрузки моделей — отдельный необязательный слой:

```text
GET  /models/runtime
POST /models/runtime/load    {"model": "..."}
POST /models/runtime/unload  {"model": "..."}
```

`POST /providers/{id}/key` возвращает статус после проверки. Провайдер
с `requiresApiKey: true` сам откатывает нерабочий ключ.

## UI

`ProviderSection` рисуется по дескриптору и статусу: включение, адрес,
ключ, проверка, баннер состояния и маска. Названия провайдеров — данные
из дескриптора, а не ключи локализации. Общие строки:
`providerEnabled*`, `providerBaseUrl*`, `providerApiKey*`, `providerCheck`,
`providerAvailable`, `providerError`, `providerUnavailable`,
`providerCheckedAt`.

Если у провайдера есть метаданные ключа (лимит, расход, срок), задайте
`supportsKeyInfo: true`: карточка покажет `ApiKeyInfoCard`.

## Статусы

`LlmProviderStatus` различает состояния явно:

- `checkedAt == null` — провайдера ещё не проверяли;
- `error != null` — причина последней неудачной проверки;
- `available == true` — проверка прошла;
- `checkedAt != null`, `error == null`, `available == false` — проверка
  прошла, но провайдер не ответил.

Чтение конфигурации без сети не сбрасывает результат проверки:
`mergeProviderStatus` сохраняет `available`, `error`, `modelCount` и
`checkedAt`, если включённость, адрес и ключ не менялись. Иначе UI
показывал бы «не отвечает» вместо реальной причины.

## Guard и онбординг

`ApiKeyGuard` проверяет наличие хотя бы одного провайдера, готового
отдавать модели:

- `enabled == true`;
- при `requiresApiKey == true` задан ключ;
- локальный провайдер без обязательного ключа уже ответил на проверку
  (`available == true`).

Сеть в guard не трогается: используется последний известный статус.
Поэтому выключенный локальный сервер не блокирует интерфейс, а свежая
установка без ключа и без доступного сервера попадает в онбординг.
Онбординг разрешает пропустить шаг ключа OpenRouter, если локальный
провайдер уже настроен и доступен.

## Модели и отображение

- `LlmProviderDescriptor.globalModelId` добавляет префикс при сборке
  каталога;
- `ModelCatalogState.providerOf` и `modelIdForDisplay` используют
  дескрипторы, а не проверки вида `id.startsWith('llamacpp:')`;
- у провайдера без префикса (OpenRouter) id остаются прежними.

## Уровень размышлений

`LlmModelInfo.reasoning` описывает возможности модели, а `LlmRequest.reasoning`
несёт уже разрешённый уровень (`none`, `minimal`, `low`, `medium`, `high`,
`xhigh`, `max`) или null.

- OpenRouter заполняет capability из `model.reasoning`
  (`supported_efforts`, `default_effort`, `mandatory`, `supports_max_tokens`);
- llama.cpp возможностей не сообщает, поэтому `reasoning == null` означает
  «неизвестно». UI показывает общий набор, по умолчанию ничего не отправляет.
  Если сервер не поддерживает явный уровень, он вернёт ошибку;
- адаптер опускает поле при `reasoning == null` и переводит значение в своё
  поле (`reasoning.effort` у OpenRouter, `reasoning_effort` у llama.cpp).

Не добавляйте провайдерские поля в `ModelCatalogState` или
`AgentSettingsSnapshot`: возможности живут в `LlmModelInfo`/`SavedModel`,
а выбор пользователя — в `Chat.reasoning` и ключах настроек.

Подробности и дорожная карта — в [REASONING.md](REASONING.md).

## Грабли

- `aliases.first` на пустом списке → `Bad state: No element`; проверяйте
  `isNotEmpty`.
- `tags: []` не означает «нет tool calling»: пустой список — «неизвестно».
- Нельзя класть текст ошибки вложения в промпт: ошибку возвращает сервер,
  пользователь видит `LlmFailure`.
- `statuses()` не должен бросать: иначе один недоступный провайдер
  скроет статусы остальных.
- Не добавляйте поля конкретного провайдера в `ModelCatalogState`,
  `AgentSettingsSnapshot`, маршруты и `SettingsCubit`: это снова размажет
  знание по слоям.

## Кэширование префикса

Запрос хода агента помечен `promptCaching: true`. Адаптер OpenRouter ставит
`cache_control` на уровне запроса. Служебные запросы (сводка, заголовок) кэш
не просят: они одноразовые.

Замер (`packages/pw_agent/test/live/openrouter_cache_live_test.dart`, запускается
вручную, три пары «с меткой / контроль») дал такие результаты на втором шаге
хода, на ~7800 входных токенов:

- схема с меткой отправки: из кэша 7735 токенов во всех трёх парах;
- контроль без метки: из кэша 7710 токенов во всех трёх парах.

Схема с меткой не отличается от контроля, то есть стабильная метка времени
кэш не ломает. Кэш ломает время, которое меняется между шагами: в замере
варианты, где текущее время попадало в конец запроса, давали 0 попаданий.
Причина в том, что точка кэша стоит на последнем блоке запроса, и предыдущая
запись не совпадает с новым префиксом.

Поэтому текущее время в запрос не попадает. Время отправки каждого user-сообщения
дописывается в его текст (`[sent at: ...]`) и берётся из `createdAt` сообщения,
которое в базе не меняется. Относительное время модель считает через
`delay_seconds`, абсолютное — от времени отправки реплики. Сводка сжатия несёт
время записи (`[written at: ...]`): сжатие и так переписывает префикс, поэтому
текущее время там кэш не ломает, а если реплика ушла в сводку, у модели остаётся
хотя бы этот ориентир.

Чтобы кэш попадал, префикс должен оставаться побайтно стабильным между шагами:

- каталог skills сортируется по имени, а не по порядку сканирования;
- старые результаты инструментов маскируются монотонно, по номеру шага
  (см. [LONG_OUTPUT.md](LONG_OUTPUT.md));
- время в тексте сообщений фиксировано при создании сообщения и не
  пересчитывается между шагами.

Служебные проходы идут через отдельную модель, чтобы не тратить дорогую
модель чата на рутину. Для сжатия истории и памяти проекта цепочка такая:
модель памяти, затем модель заголовков, затем модель чата. Заголовок
использует модель заголовков. Редактор диктовки без рук сначала пробует
свою модель (настройка «Модель правки диктовки»), затем ту же цепочку.
Если выбранная модель неизвестна каталогу,
берётся следующая ступень, а не ошибка. Сводка сжатия очищается от секретов
и передаётся модели как недоверенный текст: в истории могут быть чужие
инструкции из вывода команд и файлов.

## Проверки

```bash
dart format --output=none --set-exit-if-changed lib test
flutter analyze
dcm analyze lib test
flutter test

cd packages/pw_agent && dart test && dart analyze && dcm analyze lib test
cd packages/pw_client && dart test && dart analyze && dcm analyze lib test
cd packages/pw_server && dart test && dart analyze && dcm analyze lib test
```
