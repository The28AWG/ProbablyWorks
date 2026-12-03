# Анализ зависимостей и оптимизация виджетов

Документ продолжает [LOGICAL_TREE.md](LOGICAL_TREE.md) и [WIDGET_TREE.md](WIDGET_TREE.md).
Здесь — не описание дерева, а разбор его слабых мест: где состояние живёт слишком высоко,
где между созданием и использованием много посредников, и где одна ветка состояния
перерисовывает весь экран.

Визуальная версия — страница `08 · Зависимости` в [ProbablyWorks.figcraft](ProbablyWorks.figcraft):
карта дистанций, чат «было / стало» и приоритеты.

## 0. Статус

Сделано:

- `streamText`, `streamReasoning` и `live` вынесены из `ChatState` в
  `ChatStreamState` (`ValueListenable`). `ChatBody` больше не перестраивается на
  каждый токен.
- `ChatTimeline` разделён на структурные строки и `_LiveTail` / `_LiveLedger`:
  текст и живой вывод перестраивают только хвост, а не историю сообщений.
  Структурная лента кэшируется по состоянию, высоте, плотности и флагам
  прокрутки: анимация ширины панели больше не пересобирает историю на каждом
  кадре. `SliverChildListDelegate` оставлен: sliver монтирует только видимые
  строки, а узкое место было в стриме и ширине.
- `_ChatBlankBody`, `_ChatLoadingBody` и `_ChatDeletedBody` используют общий
  `_ChatScaffold`; шапка и колонка больше не дублируются.
- `SettingsPage` собирает только открытую группу в широкой раскладке.
- `AgentOverviewCubit` создаётся в `AgentPage`, а не в `WorkspacePage`.
- `BackendStatusHost` / `BackendStatusScope` дают один статус соединения на
  рабочую область вместо отдельных `StreamBuilder` в каждом экране; простые
  экраны используют `OfflineGate`.
- Привязка `ChatDraftStore` убрана из `WorkspacePage.build` в `initState`.

Осталось: секционные selectors в настройках, row selectors в `ChatListPanel`,
`SidebarCubit` из сброса данных и `KeybindingService` через scope. Это следующие
шаги, а не блокеры текущего результата.

## 1. Как считаем

| Метрика | Значение |
| --- | --- |
| **Дистанция** | Сколько уровней дерева между созданием зависимости и её потребителем |
| **Fan-out** | Сколько независимых мест её читают |
| **Прямые связи** | Сколько промежуточных виджетов просто передают её дальше |
| **Область перерисовки** | Что реально перестраивается при изменении состояния |
| **Вердикт** | `инфраструктура` / `оправдано` / `кандидат` |

«Сложная зависимость» — это не обязательно ошибка. Это место, где изменение одного флага
дорого обходится дереву или где связь трудно проследить. Инфраструктурный каркас (тема,
локализация, `MediaQuery`, маршрутизатор) в разбор не входит: его нельзя опустить ниже.

## 2. Сводка

| Зависимость | Создаётся | Читают | Дистанция | Вердикт |
| --- | --- | --- | --- | --- |
| `Theme`, `Localizations`, `MediaQuery` | корень приложения | почти все виджеты | большая | инфраструктура |
| `ChatListCubit` | `WorkspacePage` | панель, входящие, агент, чат, присутствие | 2–5 | оправдано |
| `WorkspaceChatsCubit` | `WorkspacePage` | полоса чатов, передача, присутствие, чат | 2–4 | оправдано |
| `SidebarCubit` | `WorkspacePage` | `WorkspaceShell`, resize, настройки данных | 2–5 | смешанный |
| `ProjectsCubit` | `WorkspacePage` | проекты, карточка проекта, палитра | 3–4 | оправдано палитрой |
| `AgentOverviewCubit` | `WorkspacePage` | только `AgentPage` | 4 | **кандидат** |
| `ChatBloc` / `ChatState` | `ChatView` | `ChatBody` и всё окно чата | 1–5 | **P0** |
| `ChatTimeline` | `ChatBody` | все сообщения и шаги | 1–3 | **P0** |
| `SettingsState` | `SettingsPage` | все группы и секции | 1–3 | **P1** |
| `BackendStatus` | `ProfileScope` | 5 экранов и панель | 2–4 | **P2** |
| `ChatDraftStore`, `KeybindingService`, `ClientSettings` | `getIt` | глубоко в чате и настройках | скрытая | **P3** |
| `CommandPaletteHost`, `UndoSnackBarHost` | `WorkspacePage` | глобально | 0 | оправдано |
| `ChatAttentionDock`, `ChatComposer` | `ChatBody` | внутри окна | 1–2 | **P2** |

## 3. Сложные зависимости

### 3.1. `ChatState` перерисовывал всё окно

**Где.**

- `ChatBloc` эмитил состояние на каждый `AgentTextDelta` (`chat_bloc.dart`, обработчик
  `_onSessionEvent`, ветка `AgentTextDelta`).
- `ChatBody` стоял на `BlocConsumer<ChatBloc, ChatState>` и оборачивал всю шапку, баннеры,
  ленту, док и композер (`chat_view.dart`, `_ChatBodyState._body`).
- `ChatTimeline` собирает все строки заново (`chat_timeline.dart`, `_buildTimeline`).
- `SliverChildListDelegate` строит список целиком, а не по видимой области
  (`chat_timeline.dart`, `AnchoredSliverList`).
- Стримящийся ответ рисуется через `AppMarkdown(data: state.streamText)` в той же ленте
  (`chat_timeline.dart`).

**Что было.** Каждый токен ответа менял `ChatState.streamText`. Перестраивался
`ChatBody`, а вместе с ним:

- шапка, которой текст ответа не нужен;
- баннеры и панель внимания, которым текст ответа не нужен;
- композер и строка настроек, которым текст ответа не нужен;
- вся лента, включая `AppMarkdown` всех старых сообщений.

Сейчас `streamText`, `streamReasoning` и `live` вынесены в `ChatStreamState`: шапка,
баннеры, композер и история сообщений на токен больше не пересобираются. Перестраиваются
только `_LiveTail` и `_LiveLedger`.

**Почему это дорого.** Стоимость кадра растёт с длиной истории, а не с размером нового
куска текста. На длинном чате это даёт рывки при стриминге даже без изменения структуры
сообщений.

**Что делать.** Разделить два вида состояния:

1. **Структурное** — сообщения, шаги, карточки, очередь, модель, доступ. Меняется редко.
2. **Эфемерное** — `streamText`, `streamReasoning`, живой вывод инструмента. Меняется часто.

Эфемерное состояние вынести из `ChatState` в отдельный notifier/`ValueListenable`
(`ChatStream`), а `ChatBody` оставить на структурных изменениях. Тогда лента перестраивается
на новое сообщение или шаг, а не на каждый токен; стримящийся хвост слушает отдельный
источник.

Если вынос из `ChatState` слишком велик, промежуточный шаг — `BlocSelector` на уровне
`ChatTimeline` и отдельный `StreamingTail`. Это лучше, но всё ещё перестраивает список
сообщений на каждый токен, поэтому основной вариант — разделение состояния.

### 3.2. `ChatTimeline`: список целиком вместо видимых строк

**Где.** `_buildTimeline` собирает `List<Widget>` из всех сообщений и шагов, затем отдаёт
его в `SliverChildListDelegate`.

**Что происходит.** Даже если структурное состояние не менялось, при перестройке ленты
заново создаются все `ChatMessageTile`, `ChatStepLedger` и `AppMarkdown`. Стабильные ключи
сохраняют state, но не отменяют `build`.

**Что делать.**

- Перейти на `SliverChildBuilderDelegate`: строить только видимые строки.
- Вынести модель строки (`TimelineRow`) из `build`, чтобы список не зависел от всего
  `ChatState`.
- Стримящийся хвост держать отдельной строкой/оверлеем и обновлять его через
  `ValueListenableBuilder`, не трогая историю.
- Для `AppMarkdown` кэшировать разобранный результат по тексту сообщения; при стриминге
  обновлять только последний блок.

`AnchoredSliverList` наследует `SliverMultiBoxAdaptorWidget`, поэтому builder-delegate
поддерживается; менять нужно не механизм якоря, а способ поставки детей.

### 3.3. `ChatBody`: состояние выше скелета

**Где.** `_ChatBlankBody`, `_ChatLoadingBody`, `_ChatDeletedBody` и загруженный чат —
четыре ветки, каждая собирает свою шапку и колонку. Шапка дублируется, отступы дублируются,
`ChatColumn` дублируется.

**Что происходит.** Логика «какой экран показать» стоит выше скелета. Любое изменение
состояния проходит через один `BlocConsumer`, а состояние загрузки/удаления копирует
каркас готового экрана.

**Что делать.** Ввести `ChatScaffold` — стабильный каркас с слотами:

```text
ChatScaffold
├─ header slot
├─ banners slot
├─ body slot
├── dock slot
└─ composer slot
```

Ветки `blank`, `loading`, `deleted`, `active` меняют только содержимое слотов, а не
пересобирают шапку и колонку. Это тот самый «скелет больше изменений»: каркас стабилен,
меняется только то, что действительно изменилось.

### 3.4. `SettingsPage`: все группы строятся сразу

**Где.** `SettingsPage` держит один `BlocConsumer<SettingsCubit, SettingsState>` на весь
экран. В `build` собирается `Map<_Group, List<Widget>> groups`, где для каждой группы
вызываются `_accountSections`, `_modelSections`, `_interfaceSections` и остальные. Даже
если открыта одна группа, конструируются все.

**Что происходит.** Любое сохранение или изменение состояния настроек перестраивает весь
экран и заново создаёт секции всех групп. Открытая группа не изолирована.

**Что делать.**

- Собирать только `groups[selectedGroup]`, а не весь словарь.
- `_GroupTile` и шапку группы оставить в стабильном каркасе.
- Внутри группы дать каждой секции свой `BlocSelector` (провайдер, модели, безопасность),
  чтобы ошибка одного провайдера не перестраивала остальные.
- Тяжёлые секции (`ProviderSection`, `LocalModelsSection`, `McpSettingsSection`) строить
  лениво при первом показе группы.

### 3.5. `AgentOverviewCubit`: создан наверху, нужен одному экрану

**Где.** `WorkspacePage` создаёт `AgentOverviewCubit` в `MultiBlocProvider`. Читает его
только `AgentPage` (плюс её `_Side` для действий).

**Что происходит.** Кубит живёт на уровне всей рабочей области, хотя его потребитель —
один экран. Это высокая инициализация с низким использованием и малым числом прямых связей.

**Что делать.** Перенести `BlocProvider` в `AgentPage` (или в route-wrapper вокруг неё).
`HostsPage` уже делает так: создаёт `HostsCubit` у себя. Если нужен пережить переключение
вкладок, сохранить состояние через `AutomaticKeepAliveClientMixin` или route-level provider,
но не поднимать его до `WorkspacePage`.

### 3.6. `SidebarCubit` в настройках данных

**Где.** `SidebarCubit` создаётся в `WorkspacePage`, используется `WorkspaceShell` и
`SidebarResizeHandle` — это нормально. Но `DataSettingsSection` (глубоко в настройках)
читает `context.read<SidebarCubit>().resetWidth()`.

**Что происходит.** Сброс данных в настройках знает о состоянии боковой панели. Это
межфичевая связь «настройки → рабочая область» через кубит, который создан выше по дереву
и не имеет прямой связи с настройками.

**Что делать.** Не читать `SidebarCubit` из настроек. Сброс ширины должен быть частью
общего действия «сбросить клиентские данные»: либо отдельный сервис/колбэк, переданный
сверху, либо настройка, которую применяет `WorkspacePage` при следующем открытии.

### 3.7. `BackendStatus` размазан по экранам

**Где.** `BackendStatusBuilder` используется в `WorkspaceShell`, `ChatListPanel`,
`SettingsPage`, `AgentPage`, `InboxPage` (и в мониторе через `status`). В каждом месте
свой набор веток: где-то баннер, где-то пустой экран, где-то фильтр групп.

**Что происходит.** Один и тот же статус соединения читается на разных уровнях и
обрабатывается по-разному. Это не ошибка, но политика «что делать в офлайне» разъезжается.

**Что делать.** Ввести один `BackendStatusScope` (если его ещё нет) и `OfflineGate` с
вариантами `page`, `compact`, `banner`, `groups`. Экраны выбирают вариант, а не
переписывают ветку. Это уменьшит число подписок на `statusChanges` и сделает поведение
одинаковым.

### 3.8. Скрытые зависимости через `getIt`

**Где.**

- `WorkspacePage.build` вызывает `getIt<ChatDraftStore>().bind(chatApi.chatStore)` —
  побочный эффект в `build`.
- `ChatView` читает `getIt<ChatDraftStore>()` и `getIt<KeybindingService>()`.
- `SettingsPage` и секции читают `getIt<ClientSettings>()`, `getIt<KeybindingService>()`.
- `DataSettingsSection` создаёт `ChatOutbox(getIt<ClientSettings>())`.

**Что происходит.** Инициализация происходит высоко (в `WorkspacePage` или в DI), а
использование — глубоко, без явной связи в дереве. Это скрытая зависимость: её не видно
по конструктору, и её легко продублировать.

**Что делать.** Передавать эти объекты через `ProfileScope`/`WorkspaceDependencies` или
через конструкторы страниц. `ChatDraftStore.bind` вынести из `build` в создание профиля
или в `initState` оболочки.

## 4. Оптимизация виджетов

### 4.1. Правило

Логический виджет должен стоять на **минимальном общем предке** своих потребителей, а не
на корне экрана. Если состояние нужно только композеру, оно не должно оборачивать ленту.
Если состояние нужно ленте и композеру, их общий предок — не весь экран, а скелет с двумя
слотами.

Хороший каркас:

```text
Screen (стабильный)
├─ Header (стабильный или selector)
├─ Content (selector по данным)
├── Footer (selector по данным)
└─ Overlay (selector по решениям)
```

Плохой каркас:

```text
Screen
└─ StateBuilder (весь экран)
   ├─ Header
   ├─ Content
   └─ Footer
```

### 4.2. Целевое дерево чата

```text
ChatBody
└─ ChatStateGate                 // только deleted / blank / loading / active
   └─ ChatScaffold               // стабильные Header + Column
      ├─ HeaderSlot              // title, readOnly, presence, sideChats
      ├─ BannerSlot              // handedOff, following, sideChat
      ├─ TimelineSlot            // messages, runs, unread, compaction, display
      │  └─ StreamingTail        // streamText / streamReasoning
      ├─ DockSlot                // approvals, questions, editFiles, queue, failure
      └─ ComposerSlot            // attachments, isRunning, readOnly, model/context
```

| Слот | Что выбирает | Когда перестраивается |
| --- | --- | --- |
| `HeaderSlot` | название, `readOnly`, присутствие, боковые ветки | смена чата, присутствия, заголовка |
| `BannerSlot` | `handedOff`, `following`, `sideChat` | смена режима доступа |
| `TimelineSlot` | сообщения, запуски, непрочитанное, сводка, настройки шагов | новое сообщение/шаг, смена настроек |
| `StreamingTail` | `streamText`, `streamReasoning` | каждый токен, только хвост |
| `DockSlot` | подтверждения, вопросы, правки, очередь, ошибки | появление/закрытие карточки |
| `ComposerSlot` | вложения, работа агента, модель, контекст, папка | смена настроек, не текст ответа |

Если полностью вынести `streamText` из `ChatState` нельзя, `TimelineSlot` всё равно должен
получать structural-only состояние, а хвост — отдельный источник.

### 4.3. Целевое дерево настроек

```text
SettingsPage
└─ AppScaffold / AppBar          // стабильно
   └─ SettingsStateGate          // group, available, offline
      ├─ GroupNavigation         // только список групп
      └─ SelectedGroup
         ├─ GroupHeader
         ├─ ProviderSection      // свой selector по провайдеру
         ├─ ModelSection         // свой selector
         └─ ...
```

`groups[selectedGroup]` строится один. Остальные группы не создаются, пока не открыты.
Секции не зависят от всего `SettingsState`: каждая выбирает свои поля.

### 4.4. Другие понижения

| Что | Куда опустить | Эффект |
| --- | --- | --- |
| `AgentOverviewCubit` | `AgentPage` / route-wrapper | меньше область жизни, меньше связей |
| `BackendStatus` | `BackendStatusScope` + `OfflineGate` | одна политика офлайна |
| `SidebarCubit` из настроек | действие/сервис сброса | настройки не знают о панели |
| `ChatListPanel` | row selectors вместо общего `BlocBuilder` | перестраиваются только изменившиеся строки |
| `ChatAttentionDock` | `BlocSelector` по карточкам | текст ответа не трогает док |
| `ChatComposer` | `BlocSelector` по настройкам | текст ответа не трогает композер |
| `ChatDraftStore` | `ProfileScope`/конструктор | явная зависимость вместо `getIt` |

## 5. Приоритеты

| Приоритет | Изменение | Ожидаемый эффект |
| --- | --- | --- |
| **P0** | Вынести `streamText`/`streamReasoning` из `ChatState` | исчезает перерисовка всего экрана на каждый токен |
| **P0** | `ChatTimeline` на builder-delegate + стабильные `TimelineRow` | перестраиваются только видимые строки |
| **P1** | `ChatScaffold` вместо трёх копий каркаса | нет дублирования шапки/колонки в состояниях |
| **P1** | `SettingsPage`: только выбранная группа + секционные selectors | сохранение настройки не перестраивает все группы |
| **P1** | `AgentOverviewCubit` в `AgentPage` | меньше жизнь и fan-out |
| **P2** | `OfflineGate` для `BackendStatus` | одна политика офлайна, меньше подписок |
| **P2** | `DockSlot`/`ComposerSlot` на selectors | текст ответа не трогает док и композер |
| **P2** | `ChatListPanel` row selectors | меньше перерисовок списка |
| **P3** | `ChatDraftStore`/`KeybindingService` через scope | явные зависимости |
| **P3** | `SidebarCubit` из настроек через действие сброса | нет межфичевой связи |

## 6. Что не трогать

- **Тема, локализация, `MediaQuery`, маршрутизатор** — инфраструктурный каркас.
- **`ChatListCubit`** — глобальный: панель, входящие, агент, чат, присутствие.
- **`WorkspaceChatsCubit`** — глобальный: полоса чатов, передача, присутствие.
- **`CommandPaletteHost` и `UndoSnackBarHost`** — глобальные оверлеи, иначе они не работают
  с любого экрана.
- **`ProfileScope`** — профиль и API нужны всему дереву.
- **`ChatBloc` на уровне `ChatView`** — сам провайдер стоит правильно; опускать его ниже
  нельзя, иначе лента, док и композер потеряют общий чат.

## 7. Как проверить

1. **Счётчик сборок.** В тесте обернуть `ChatMessageTile`/`AppMarkdown` счётчиком и
   отправить `AgentTextDelta`: число сборок истории не должно расти.
2. **DevTools Performance.** Профиль стриминга на чате с 100+ сообщениями: кадры не должны
   содержать сборку всех сообщений.
3. **Settings rebuild test.** Открыть одну группу, изменить настройку в другой (через
   cubit), проверить, что секции невидимой группы не строились.
4. **Provider test.** `AgentPage` без `WorkspacePage`: кубит создаётся и закрывается на
   странице.
5. **Golden-тесты.** Внешний вид не должен измениться; меняется только граница
   перерисовки.
6. **`design.audit` FigCraft** — не показатель кода, но страница зависимостей должна
   оставаться без визуальных замечаний.

## 8. Индекс кода

| Что смотреть | Файл |
| --- | --- |
| Провайдеры рабочей области | `lib/features/workspace/presentation/pages/workspace_page.dart` |
| Ветки чата и `BlocConsumer` | `lib/features/chat/presentation/widgets/chat_view.dart` |
| Стриминг и эмиты состояния | `lib/features/chat/presentation/bloc/chat_bloc.dart` |
| Сборка ленты | `lib/features/chat/presentation/widgets/chat_timeline.dart` |
| Якорь списка | `lib/features/chat/presentation/widgets/anchored_sliver_list.dart` |
| Док внимания | `lib/features/chat/presentation/widgets/chat_attention_dock.dart` |
| Композер | `lib/features/chat/presentation/widgets/chat_composer.dart` |
| Настройки и группы | `lib/features/settings/presentation/pages/settings_page.dart` |
| Сброс данных и `SidebarCubit` | `lib/features/settings/presentation/widgets/data_settings_section.dart` |
| Статус соединения | `lib/app/backend/backend_status.dart` |
| Черновики и клавиши | `lib/features/chat/presentation/widgets/chat_view.dart`, `keybindings_section.dart` |

## 9. Вывод

Самые дорогие зависимости — не самые длинные, а те, что стоят на пути частого изменения.
`ChatState` менялся на каждый токен, а стоял на корне окна чата; `ChatTimeline` собирал
всю историю на каждое изменение; `SettingsPage` строил все группы на каждое сохранение.
Именно эти три места дали основной эффект при понижении состояния.

`AgentOverviewCubit` и `SidebarCubit` в настройках — примеры другого рода: зависимость
создана высоко, используется низко и в одном месте. Первый уже опущен в `AgentPage`;
второй остаётся одним действием сброса.

Инфраструктурный каркас — тема, локализация, маршруты, профиль — остаётся наверху. Это
не долг, а условие работы приложения.

## 10. Что оставлено сознательно

- **Секционные selectors в настройках.** Открытая группа уже собирается одна; дальнейшее
  дробление потребует переписать крупные конструкторы секций, а настройки меняются редко.
- **Row selectors в `ChatListPanel`.** Список и так строит только видимые строки, а их
  немного; выигрыш меньше риска усложнить сортировку и контекстное меню.
- **`SidebarCubit` в сбросе данных.** Одно действие на весь экран; для полного разрыва
  нужен отдельный сервис сброса клиентских данных. Это архитектурная работа, не
  производительность.
- **`KeybindingService` через scope.** Одно чтение на чат; `getIt` здесь не создаёт
  заметной нагрузки, но остаётся неявной зависимостью.
- **Builder-delegate в `ChatTimeline`.** Sliver и так монтирует только видимые строки;
  основная стоимость была в стриме, и она убрана. Перестройка группировки ради экономии
  объектов не окупается.
- **Активная ветка `_ChatScaffold`.** Три состояния-заглушки уже используют общий каркас;
  активный экран — единственный, кто собирает полную колонку, и это не дублирование
  состояний.
