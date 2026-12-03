# Дерево экранов и виджетов ProbablyWorks

Документ отвечает на вопрос «что видит пользователь на каждом маршруте и из каких виджетов это
собрано». [WIDGET_BOOK.md](WIDGET_BOOK.md) отвечает на вопрос «чем заменить стандартный виджет»,
[RULEBOOK.md](RULEBOOK.md) — «как оформить». Здесь — структура экранов, повторяющиеся узлы и
кандидаты на рационализацию.

Дерево описывает **визуальную** иерархию. Провайдеры, кубиты, `BlocBuilder`, `LayoutBuilder`,
`BackendStatusBuilder` и прочая обвязка упоминаются только там, где они меняют то, что видно.
Порядок детей соответствует порядку на экране.

Визуальная версия этого дерева — [ProbablyWorks.figcraft](ProbablyWorks.figcraft): девять страниц
с картой маршрутов, оболочкой, чатом, остальными экранами, диалогами, картой рационализации,
логическими переходами и картой зависимостей. Файл не генерируется из Markdown: при правках
обновляйте обе версии в одной правке.

Логическая иерархия — доменные объекты, состояние клиента и переходы в виджеты — описана в
[LOGICAL_TREE.md](LOGICAL_TREE.md). Её визуальная версия — страницы `06 · Логика` и
`07 · Переходы` в том же FigCraft-файле. Разбор сложных зависимостей и оптимизация —
[DEPENDENCY_ANALYSIS.md](DEPENDENCY_ANALYSIS.md).

## 1. Обозначения

| Пометка | Значение |
| --- | --- |
| `[kit]` | Общий виджет из `packages/app_ui` |
| `[app]` | Виджет из `lib/app/ui` |
| `[local]` | Виджет, живущий рядом с экраном (обычно приватный) |
| `[M]` | Стандартный виджет Material, разрешённый правилами |
| `_Имя` | Приватный класс файла |
| `(если …)` | Ветка состояния |
| `→` | Открывает диалог, меню или другой маршрут |
| `…` | Повторяющиеся однотипные элементы |

## 2. Карта маршрутов

| URL | Экран | Оболочка | Что видно |
| --- | --- | --- | --- |
| `/` | `StartPage` | — | Пустой экран и редирект |
| `/onboarding` | `OnboardingPage` | — | Мастер первого запуска |
| `/connect` | `WebConnectPage` | — | Подключение к удалённому серверу |
| `/monitor` | `MonitorLaunchPage` | — | Редирект на первый удалённый профиль |
| `/monitor/:profileId` | `MonitorPage` | — | Доска состояния без рабочей области |
| `/a/:profileId/chats` | `NewChatPage` / `ChatPage` | `WorkspaceShell` | Новый чат или открытый чат |
| `/a/:profileId/inbox` | `InboxPage` | `WorkspaceShell` | Входящие: решения, проблемы, непрочитанное |
| `/a/:profileId/agent` | `AgentPage` | `WorkspaceShell` | Пульт агента |
| `/a/:profileId/projects` | `ProjectsPage` / `ProjectPage` | `WorkspaceShell` | Проекты и карточка проекта |
| `/a/:profileId/hosts` | `HostsPage` | `WorkspaceShell` | Список хостов |
| `/a/:profileId/settings/:group` | `SettingsPage` | `WorkspaceShell` | Настройки по группам |

Вкладки рабочей области: «Чаты», «Входящие», «Агент», «Проекты», «Хосты», «Настройки»
(`WorkspaceTab`). «Чаты» и «Проекты» — вложенные навигаторы: открытый чат и проект живут
внутри своей вкладки.

## 3. Корень приложения

```text
MaterialApp.router
└─ RootStackRouter
   ├─ StartPage                    → /a/:profileId или /connect
   ├─ OnboardingPage
   ├─ WebConnectPage
   ├─ MonitorLaunchPage            → /monitor/:profileId
   ├─ MonitorPage
   └─ WorkspacePage
      └─ WorkspaceShell            (см. раздел 4)
```

Экраны вне `WorkspaceShell` не показывают боковую панель и вкладки: это либо мастер первого
запуска, либо самостоятельная доска монитора.

## 4. Оболочка рабочей области

### 4.1. Невизуальный слой

`WorkspacePage` оборачивает дерево в `ProfileScope`, `BackendStatusHost` (один слушатель
`AgentStatus` на профиль) и `MultiBlocProvider` (`ChatListCubit`, `ProjectsCubit`,
`SidebarCubit`, `WorkspaceChatsCubit`) и `UnreadBadgeSync`. `AgentOverviewCubit` создаётся
в `AgentPage`, а не в рабочей области. Простые экраны используют `OfflineGate`, а оболочка
и настройки сами решают, что оставить доступным. Поверх маршрутов стоят `PresenceLifecycle`,
`UndoSnackBarHost` и `CommandPaletteHost`. Они не рисуют постоянных элементов, но открывают
глобальные диалоги и меняют бейджи.

### 4.2. Визуальное дерево

```text
WorkspaceShell
└─ Scaffold
   ├─ drawer (medium и compact)
   │  └─ Drawer
   │     └─ SafeArea
   │        └─ WorkspaceSidebar            [local]
   └─ body: Row
      ├─ AnimatedContainer — слот боковой панели
      │  ├─ wide              → WorkspaceSidebar
      │  ├─ wide collapsed    → WorkspaceRail
      │  ├─ medium            → WorkspaceRail
      │  └─ compact           → SizedBox.shrink
      ├─ VerticalDivider       (medium)
      └─ Expanded → Stack
         ├─ BackendStatusBuilder → Theme → Column
         │  ├─ AttentionDigestHost       [local]  баннер сводки внимания
         │  ├─ HandoffRequestHost        [local]  запрос передачи чата
         │  ├─ DeviceRequestHost         [local]  запрос устройства
         │  ├─ FollowHost                [local]  режим слежения
         │  ├─ BackendOfflineBanner      [local]  офлайн вне вкладки чатов
         │  └─ Expanded
         │     ├─ BackendOfflineView                  (чаты и сервер офлайн)
         │     └─ child                               (активная вкладка)
         └─ SidebarResizeHandle          [local]  ручка ширины (wide)
```

Три ребёнка `Row` сохраняются при любой ширине: содержимое вкладки не переезжает в другой слот
и не пересоздаёт вложенный навигатор.

### 4.3. Раскладки

| Ширина | Боковая часть | Поведение |
| --- | --- | --- |
| `>= 1100` | `WorkspaceSidebar` 280 или `WorkspaceRail` 56 | Панель постоянная, сворачивается |
| `800 .. 1099` | `WorkspaceRail` 56 | Панель открывается как drawer |
| `< 800` | нет | Один экран, панель открывается кнопкой меню в шапке |

### 4.4. Развёрнутая панель

```text
WorkspaceSidebar [local]
└─ ColoredBox surfaceContainerLow
   └─ Column
      ├─ Row
      │  ├─ ProfileMenu (expanded)        [local] → меню профилей
      │  └─ IconButton «Свернуть»
      ├─ _SidebarRow «Новый чат»          accent
      ├─ _SidebarRow «Входящие»           badge = число решений, selected
      ├─ _SidebarRow «Агент»              badge = число работающих чатов, selected
      ├─ Expanded → ChatListPanel         [local] (см. 4.6)
      ├─ Divider
      └─ Column
         ├─ _SidebarPresence              «Ещё N экранов» → ClientPresenceDialog
         ├─ _SidebarRow «Проекты»         selected
         ├─ _SidebarRow «Хосты»           selected
         └─ _SidebarRow «Настройки»       selected
```

`_SidebarRow` — `Material` + `InkWell` + `Row`: иконка, подпись, опциональный счётчик.
Это отдельная реализация строки навигации, не `ListTile`.

### 4.5. Свёрнутая панель

```text
WorkspaceRail [local]
└─ ColoredBox surfaceContainerLow
   └─ SizedBox(width: 56)
      └─ Column
         ├─ ProfileMenu
         ├─ IconButton «Развернуть»
         ├─ IconButton «Новый чат»
         ├─ IconButton «Входящие»        Badge.count
         ├─ IconButton «Агент»           Badge.count
         ├─ WorkspacePresenceRail        значок соседних экранов
         ├─ Spacer
         ├─ IconButton «Проекты»
         ├─ IconButton «Хосты»
         ├─ IconButton «Настройки»
         └─ SizedBox
```

### 4.6. Список чатов

```text
ChatListPanel [local]
├─ BackendOfflineView (compact)                     (сервер офлайн)
└─ AppEmptyState                                     (чатов нет)
   └─ CustomScrollView
      ├─ для каждой непустой группы:
      │  └─ SliverMainAxisGroup
      │     ├─ SliverPersistentHeader (pinned)        «Сегодня» / «Вчера» / «Раньше»
      │     └─ SliverList.builder
      │        └─ _ChatTile
      │           ├─ название, время, хост
      │           ├─ _UnreadBadge                     число непрочитанных
      │           ├─ _SnoozeBadge                     срок напоминания
      │           ├─ _PresenceBadge                   число экранов с этим чатом
      │           ├─ IconButton меню                  при наведении / фокусе
      │           └─ → контекстное меню
      │              ├─ «Открыть»
      │              ├─ «Отметить прочитанным»
      │              ├─ «Напомнить позже» → ChatSnoozeButton
      │              ├─ «Переименовать» → ConfirmDialog.prompt
      │              └─ «Удалить» → ConfirmDialog.confirm
      └─ SizedBox
```

## 5. Чат

### 5.1. Верхние состояния

```text
ChatPage / NewChatPage [local]
└─ Scaffold
   └─ SafeArea
      └─ ChatView
         └─ ChatBody
            └─ ChatDensityScope
               └─ одно из состояний:
                  ├─ _ChatBlankBody     первый кадр нового чата: шапка и пустота
                  ├─ _ChatLoadingBody   шапка-заглушка, спиннер, ComposerSkeleton
                  ├─ _ChatDeletedBody   шапка и AppEmptyState «чат удалён»
                  └─ ChatBody — загруженный чат (5.2)
```

`ChatPage` и `NewChatPage` используют собственный `Scaffold`, а не `AppScaffold`: чат занимает
всю высоту, а колонка ограничивается внутри `ChatColumn`, чтобы скроллбар стоял у края окна.
`_ChatBlankBody`, `_ChatLoadingBody` и `_ChatDeletedBody` используют общий `_ChatScaffold`:
меняются только слоты шапки, тела и композера, а не вся колонка.

### 5.2. Загруженный чат

```text
Stack
├─ Column
│  ├─ _Header
│  │  ├─ leading                       WorkspaceLeadingButton (compact)
│  │  ├─ название чата                 или _TitlePlaceholder
│  │  └─ trailing (если есть)
│  │     ├─ WorkspaceChatsMenu         [local] → список «Недавние чаты»
│  │     ├─ SideChatsMenu             [local] → меню боковых веток
│  │     ├─ MetaChip управления        [kit]
│  │     └─ ClientPresenceIconButton   → ClientPresenceDialog
│  ├─ AppBanner                         (боковая ветка)
│  ├─ AppBanner                         (чат передан другому экрану)
│  ├─ AppBanner                         (режим слежения)
│  ├─ Expanded → Stack
│  │  ├─ CircularProgressIndicator      (лента загружается)
│  │  ├─ ChatTimeline                   [local] (см. 5.3)
│  │  └─ пустой чат: Center → SingleChildScrollView → Column
│  │     ├─ ChatColumn.fixed → ChatWelcome
│  │     └─ ChatComposer (centered)
│  ├─ ChatAttentionDock                 [local] (см. 5.5)
│  └─ ChatComposer                      (не пустой чат)
└─ ChatDropOverlay                      (перетаскивание файлов)
```

`WorkspaceChatsMenu` появляется в шапке при двух и более чатах, открытых в текущей
сессии. Кнопка раскрывает список «Недавние чаты», отсортированный по последнему
посещению: пункт переключает чат, крестик убирает его из списка, «Очистить»
убирает все чаты и открывает стартовый экран. Хранится не больше двенадцати чатов:
при открытии тринадцатого вытесняется самый давно просмотренный. Высота меню
ограничена экраном и безопасной областью, поэтому длинный список прокручивается
внутри. Постоянной полосы над лентой больше нет: она отнимала высоту и
выглядела как вкладки, хотя вкладкой не была.

`SideChatsMenu` появляется только когда у чата уже есть боковые ветки. Кнопка
показывает их число и раскрывает меню с переходом и удалением. Высота меню
ограничена экраном и безопасной областью, поэтому длинный список прокручивается
внутри, а не уходит под вырез.

`ChatDropOverlay` появляется только на платформах с drag-and-drop и только во время
перетаскивания. При пустом чате композер стоит по центру, после первого сообщения — внизу;
состояние поля сохраняется за счёт общего `GlobalKey`.

#### 5.2.1. Размеры regular

Ширины точные и берутся из токенов. Высоты 44, 40 и 28 измерены в `ComposerSkeleton` и
`ChatMetaBar`; остальные зависят от текста и платформы. Высота ленты — остаток окна
(`Expanded`), а не фиксированное значение.

| Элемент | Ширина | Высота | Источник |
| --- | --- | --- | --- |
| Колонка чата | 760 | — | `AppLayout.chatMaxWidth` |
| Gutter regular / narrow / tiny | 16 / 12 / 8 | — | `ChatDensity.gutter` |
| Контент после gutter | 728 | — | `760 − 16 × 2` |
| Шапка | 760 | ≈ 68 с кнопками | `_Header`, padding 12 / 8 |
| Пузырь пользователя | 560 max | ≈ 72 | `ConstrainedBox(maxWidth: 560)`, padding 16 / 12 |
| Карточки дока | 728 | max 320 | `ChatAttentionDock`, `maxHeight: 320` |
| Композер | 728 | ≈ 100 + 8 | padding 12 / 8 / 4 / 4 + 44 + 4 + 40 |
| Поле ввода | ≈ 704 | 44 | `ComposerSkeleton._inputHeight` |
| Строка кнопок | ≈ 704 | 40 | `ComposerSkeleton._buttonSize` |
| Чип настроек | — | 28 min | `_chipMinSize`, icon 14 |
| Радиус композера | 16, на tiny 12 | — | `ChatDensity.composerRadius` |

Подробная схема с этими размерами — на странице `02 · Чат` в
[ProbablyWorks.figcraft](ProbablyWorks.figcraft).

### 5.3. Лента

```text
ChatTimeline [local]
├─ пусто → SizedBox.shrink
└─ _ChatTimelineBody
   └─ ChatViewport
      └─ Stack
         ├─ CustomScrollView
         │  └─ AnchoredSliverList
         │     ├─ ChatColumn.item …        история: сообщения и шаги
         │     │  ├─ ChatCompactionMarker
         │     │  ├─ _UnreadDivider
         │     │  ├─ _LiveLedger → ChatStepLedger   живой вывод шага
         │     │  ├─ ChatStepLedger
         │     │  └─ ChatMessageTile
         │     └─ _LiveTail                последний ход
         │        ├─ _LiveLedger → ChatStepLedger   стримящееся рассуждение
         │        └─ AppMarkdown            стримящийся текст
         └─ если лента не следует за концом → Positioned
            ├─ _NewArrivalsNotice
            └─ FilledButton.tonalIcon «К последним»
```

Исторические строки не слушают `ChatStreamState`: на токен перестраиваются только `_LiveTail`
и `_LiveLedger` с живым выводом. Поэтому текст ответа не пересобирает `ChatMessageTile`
и `AppMarkdown` старых сообщений. Структурная лента кэшируется по состоянию, высоте,
плотности и флагам прокрутки: изменение ширины панели не пересобирает историю.

Порядок задаёт история: пользователь, ответ, группы шагов. Новое появляется снизу. У элементов
стабильные ключи; появление и уход анимируются.

### 5.4. Шаги

```text
ChatStepLedger [local]
└─ одиночный шаг → StepBlock без заголовка группы
└─ группа → StepBlock
   ├─ _GroupHeading
   │  ├─ _LeftCluster   иконка, «N действий», сбои вызова
   │  ├─ _RightCluster  длительность, шеврон
   │  └─ _ChangeStats   + / − строк, если есть изменения файлов
   └─ тело (раскрыто/свёрнуто)
      └─ _LedgerStepRow …
         ├─ заголовок шага: глагол, файл или команда, статус, время
         └─ _StepOutput
            ├─ FileChangeView   [app]  создание или правка файла
            ├─ ReadFileView     [app]  прочитанный файл с номерами
            └─ CommandOutput    [app]  терминал: живой PTY или текст
```

Свёрнутая группа показывает только заголовок. Раскрывается при активной работе, ожидании,
таймауте или сбое вызова. Успешный инструмент группу не раскрывает.

### 5.5. Панель внимания

```text
ChatAttentionDock [local]
├─ пусто → SizedBox.shrink
├─ _DockList (развёрнутый вид)
│  ├─ AppBanner                     загрузка модели
│  ├─ AppBanner                     ошибка хода
│  ├─ AppBanner                     нет связи для нового чата
│  ├─ AppBanner                     конфликт черновика
│  ├─ AppBanner                     провайдер недоступен
│  ├─ AppBanner                     лимит шагов / бюджета
│  ├─ _ApprovalCard                 подтверждение команды
│  │  ├─ CodeBlock
│  │  ├─ DiffView
│  │  └─ кнопки «Отказать», «Разрешить шаг/чат», «Разрешить»
│  ├─ _QuestionCard                 вопрос агента
│  ├─ _PendingActionsCard           очередь действий
│  ├─ _QueueCard                    очередь сообщений
│  └─ _InteractionDraftConflictBanner
└─ _CollapsedDock (у наблюдателя)
   └─ _AttentionBadge …             счётчики решений, предупреждения остаются баннерами
```

`ChatAttentionDock` получает `ChatStreamState` через `_DockStreamBody`: текст ответа нужен
только чтобы понять, показывать ли прогресс загрузки модели. Остальные поля состояния
приходят из `ChatState`.

### 5.6. Сообщения

```text
ChatMessageTile [local]
├─ пользователь → _UserMessage
│  ├─ _EditOnTap
│  │  └─ DecoratedBox (surfaceContainerHigh или primaryContainer при несохранённой правке)
│  │     └─ Column
│  │        ├─ SelectableText (превью до 2000 символов)
│  │        ├─ вложения
│  │        └─ действия при наведении/фокусе: «Копировать», «Изменить»
│  └─ «Показать полностью» для длинного текста
├─ ассистент → _AssistantMessage
│  ├─ AppMarkdown
│  └─ строка действий (если есть)
│     ├─ «Копировать»
│     ├─ «Повторить»
│     ├─ «Ответвить» → диалог названия
│     ├─ «Боковая ветка»
│     └─ время хода
├─ событие → _EventLine
└─ инструмент → SizedBox.shrink
```

### 5.7. Композер

```text
ChatComposer [local]
└─ ChatColumn.fixed
   └─ DecoratedBox surfaceContainerHigh, радиус из ChatDensity
      └─ Column
         ├─ ChatReveal → Wrap вложений
         │  └─ InputChip …  имя файла, удаление
         ├─ ComposerInput / MentionComposerInput
         │  └─ подсказки @-упоминаний → список файлов
         └─ Row
            ├─ _PlusMenu
            │  ├─ «Прикрепить файл»
            │  ├─ «Рабочая папка»
            │  ├─ «Режим выполнения» → «Спрашивать» / «Авто-подтверждение»
            │  ├─ «Размышления»      → уровень
            │  └─ «Загрузить вложение companion» / «Передать гостю» (если поддерживается)
            ├─ Expanded → _ChatSettings → ModelRuntimeBuilder → ChatMetaBar
            │  ├─ чип проекта
            │  ├─ чип хоста          PopupMenuButton
            │  ├─ чип папки          → выбор папки
            │  ├─ чип модели         → ModelPickerDialog → ReasoningDialog
            │  └─ чип контекста      → ChatContextDialog
            │     (сворачиваются до значков по ширине; на tiny — только значки)
            └─ _ActionSlot
               ├─ есть текст/вложения → «Отправить» (во время работы — в очередь)
               ├─ пусто и агент работает → «Пауза», «Остановить»
               └─ пусто и агент не работает → ничего
```

`_MessageEditComposer` в ленте — тот же композер в режиме правки: поле, вложения, настройки,
только отправка и без остановки.

### 5.8. Пустой чат

```text
ChatWelcome [local]
└─ ConstrainedBox(maxWidth: 560)
   └─ Column
      ├─ DecoratedBox surfaceContainerHigh + Icon
      ├─ заголовок
      └─ подзаголовок с именем хоста
```

Композер под приветствием — тот же `ChatComposer` с `centered: true`.

## 6. Входящие

```text
InboxPage
└─ AppScaffold
   ├─ AppBar
   │  ├─ WorkspaceLeadingButton (compact)
   │  ├─ заголовок
   │  ├─ NotificationPauseButton → меню паузы
   │  └─ IconButton «Обновить»
   └─ BackendOfflineView                       (сервер офлайн)
      └─ ListView
         ├─ AppBanner                          пауза уведомлений действует
         ├─ AppBanner                          ошибка загрузки + «Повторить»
         ├─ AppSection «Решения»
         │  ├─ _BulkApproveRow                 «Подтвердить все»
         │  ├─ _ApprovalInboxCard              ActionCard + CodeBlock + DiffView
         │  ├─ _QuestionInboxCard              ActionCard + поле ответа
         │  └─ _EditFilesInboxCard             ActionCard + DiffView
         ├─ AppSection «Проблемы»
         │  └─ _ProblemInboxCard               ActionCard
         ├─ AppSection «Непрочитанное»
         │  └─ _UnreadInboxCard                ActionCard → чат
         └─ AppSection «Отложенные»
            └─ _SnoozedInboxCard               ActionCard + срок
```

Пустое состояние — `AppEmptyState`. Каждая карточка ведёт в чат, решение можно принять на месте.

## 7. Агент

```text
AgentPage
└─ BlocProvider<AgentOverviewCubit>       создаётся на экране
   └─ _AgentView
      └─ AppScaffold(maxWidth: tableMaxWidth)
         ├─ AppBar
         │  ├─ WorkspaceLeadingButton (compact)
         │  ├─ заголовок
         │  ├─ IconButton «Монитор»        (удалённый профиль)
         │  └─ IconButton «Обновить»
         ├─ BackendOfflineView             (сервер офлайн)
         │  └─ AppEmptyState               (пульт недоступен)
         └─ ListView.separated
            ├─ _Summary
            │  ├─ AppBanner            ошибка + «Повторить»
            │  └─ Wrap → StatusChip     «выполняется / ждёт / в очереди»
            └─ _AgentRow …
               └─ AppCard
                  ├─ _Identity       чат, хост, статус
                  ├─ _Activity       текущий шаг, очередь
                  └─ _Side           действия «Открыть», «Пауза», «Остановить»
```

Широкий и узкий вид отличаются раскладкой строки, а не набором действий.

## 8. Монитор

```text
MonitorPage
└─ AppScaffold(maxWidth: tableMaxWidth)
   ├─ AppBar
   │  ├─ заголовок
   │  ├─ IconButton «Обновить»
   │  └─ IconButton «Открыть рабочую область»
   └─ AppEmptyState / CircularProgressIndicator / MonitorBoard
      └─ ListView
         ├─ _MonitorHeader
         │  └─ AppCard
         │     ├─ сводка
         │     ├─ _SummaryChips
         │     └─ _MonitorClock
         ├─ AppBanner                          сервер офлайн
         ├─ AppBanner                          ошибка
         ├─ пусто → AppCard «сейчас ничего не выполняется»
         ├─ _MonitorItemCard …                 активные ходы
         │  └─ _MonitorMeta
         └─ _RecentCompletion …                недавние завершения
```

Доска не дублирует чат: карточка показывает живое состояние и ведёт в существующий чат.

## 9. Проекты

### 9.1. Список

```text
ProjectsPage
└─ AppScaffold(maxWidth: pageMaxWidth)
   ├─ AppBar
   │  ├─ WorkspaceLeadingButton (compact)
   │  └─ заголовок
   └─ CircularProgressIndicator          (загрузка)
      ├─ AppEmptyState                   (проектов нет)
      └─ ListView
         ├─ AppSection «Активные»
         │  └─ ProjectCard …              AppCard, иконка, имя, хост, число чатов
         └─ AppSection «Архив»
            └─ ProjectCard …
```

### 9.2. Карточка проекта

```text
ProjectPage
└─ AppScaffold
   ├─ AppBar                            название раздела, leading
   └─ CircularProgressIndicator
      ├─ AppEmptyState                  «проект не найден»
      └─ ListView
         ├─ шапка
         │  ├─ иконка в primaryContainer
         │  ├─ имя + IconButton «Переименовать»
         │  ├─ StatusChip «В архиве»
         │  └─ «хост · папка» моноширинно
         ├─ AppCard
         │  └─ SettingsFormRow …          хост, папка, архив
         ├─ _ProjectChats
         │  └─ AppSection → AppCard …     чаты проекта
         ├─ _PolicySection
         │  └─ AppSection → AppCard → _PolicyField / _PolicyActions
         ├─ _TrustSection
         │  └─ AppSection → AppCard → _TrustSwitch
         └─ _MemorySection
            └─ AppSection → AppCard → AppTextField (память проекта)
```

## 10. Хосты

```text
HostsPage
└─ AppScaffold(maxWidth: pageMaxWidth)
   ├─ AppBar
   │  ├─ WorkspaceLeadingButton (compact)
   │  └─ заголовок
   ├─ FloatingActionButton.extended «Добавить»
   └─ AppEmptyState                      (хостов нет)
      └─ ListView
         └─ HostCard …                  AppCard
            ├─ иконка системы
            ├─ имя, адрес, статус
            └─ действия «Проверить», «Изменить», «Удалить»
```

Форма хоста — отдельный диалог `HostFormDialog`: `AppSection`, `SettingsFormRow`,
`AppChoiceGroup` для способа входа и системы. Не экран.

## 11. Настройки

### 11.1. Каркас

```text
SettingsPage
└─ AppScaffold
   ├─ AppBar
   │  ├─ WorkspaceLeadingButton (compact)
   │  └─ «Настройки»
   └─ wide (>= 800)
      ├─ Row
      │  ├─ SizedBox(240) → ListView
      │  │  └─ _GroupTile …           иконка, название, selected
      │  ├─ VerticalDivider
      │  └─ Expanded → ListView
      │     └─ Center → ConstrainedBox(pageMaxWidth)
      │        └─ Column
      │           ├─ _GroupHeader     заголовок и пояснение группы
      │           └─ секции группы …
      └─ compact
         └─ ListView
            └─ Center → ConstrainedBox(pageMaxWidth)
               └─ Column
                  └─ для каждой доступной группы:
                     ├─ _GroupHeader
                     └─ секции группы …
```

В широкой раскладке `sectionsFor(selectedGroup)` собирает только открытую группу. В компактной
группы идут подряд, поэтому каждая строится в момент показа, а не заранее все сразу.

В офлайне доступны только «Агенты», «Интерфейс», «Данные» и «Дополнительно».

### 11.2. Группы и секции

| Группа | Секции |
| --- | --- |
| Аккаунт | `ProviderSection` для каждого провайдера, модели по умолчанию / заголовков / памяти / сабагента / fallback, закреплённые модели |
| Агенты | `AgentProfilesSection` |
| Модели | `LocalModelsSection` |
| Интерфейс | язык, тема, недавние чаты, сводка внимания, группировка шагов, раскрытие при работе, рассуждения, инструменты, push-уведомления, push на устройство, доверенные устройства, пауза уведомлений |
| Безопасность | политика по умолчанию, профиль безопасности, аудит, denylist |
| Плагины | `PluginSettingsSection` |
| MCP | `McpSettingsSection` |
| Данные | `DataSettingsSection` |
| Дополнительно | `KeybindingsSection`, лимиты вложений, лимиты, лицензии |

Каждая секция — `AppSection` или `AppCard` со `SettingsFormRow`. Строка формы: название и
пояснение слева, поле или действие справа.

### 11.3. Типовые узлы настроек

```text
AppSection
├─ заголовок и описание
├─ trailing (опционально)
└─ дети
   ├─ AppChoiceGroup …       выбор карточками (тема, политика, система, язык)
   ├─ SettingsFormRow …      название + описание слева, контрол справа
   ├─ AppCard …              вложенная карточка (провайдер, устройство, модель)
   ├─ AppTextField …         ключ, путь, JSON, лимиты
   └─ AppSelect …            компактный выбор значения в строке
```

## 12. Онбординг

```text
OnboardingPage
└─ AppScaffold
   └─ Center → ConstrainedBox(formMaxWidth) → Padding
      └─ Column
         ├─ заголовок
         ├─ OnboardingStepper           [kit]
         ├─ Expanded → AppCard
         │  └─ Column
         │     ├─ Row: иконка шага + заголовок
         │     ├─ Expanded → SingleChildScrollView → содержимое шага
         │     │  ├─ welcome   текст
         │     │  ├─ key       AppTextField + LinearProgressIndicator + AppBanner
         │     │  ├─ model     DropdownMenu с фильтром
         │     │  ├─ workspace AppTextField
         │     │  ├─ ssh       AppTextField + AppChoiceGroup
         │     │  └─ finish    итог
         │     └─ _controls   «Назад», «Пропустить», «Далее», «Создать чат»
         └─ …
```

## 13. Подключение к серверу

```text
WebConnectPage
└─ AppScaffold(maxWidth: formMaxWidth)
   ├─ AppBar «Подключение»
   └─ ListView
      ├─ пояснение
      └─ AppCard
         └─ Column
            ├─ AppTextField «Имя»
            ├─ AppTextField «Адрес»
            ├─ AppTextField «Токен»
            ├─ ошибка (если есть)
            └─ FilledButton «Подключиться» / CircularProgressIndicator
```

## 14. Глобальные диалоги и оверлеи

| Элемент | Откуда открывается | Дерево |
| --- | --- | --- |
| `CommandPaletteDialog` | `CommandPaletteHost` по горячей клавише | `Dialog → AppCard → AppTextField + ListView результатов/подсказок` |
| `ModelPickerDialog` | чип модели, настройки | `Dialog → заголовок, поиск, `AppSelect` сортировки, список моделей, состояния` |
| `ReasoningDialog` | после выбора модели | `AlertDialog → AppChoiceGroup → Save` |
| `ChatContextDialog` | чип контекста | `Dialog → ContextUsageBar, разбивка, AppBanner, кнопка сжатия` |
| `HostFormDialog` | хосты | `AlertDialog → AppSection / SettingsFormRow / AppChoiceGroup` |
| `ClientPresenceDialog` | кнопка присутствия, панель | `Dialog → список экранов, действия устройства` |
| `ChatSnoozeButton` / меню | список чатов, входящие | `IconButton → меню сроков` |
| `NotificationPauseButton` / меню | входящие, настройки | `IconButton → меню паузы` |
| `ConfirmDialog.confirm` | удаление, опасные действия | `AlertDialog` с отменой и подтверждением |
| `ConfirmDialog.prompt` | переименование | `AlertDialog` с полем |
| `AppSnackBar.show` | короткие результаты | `SnackBar` |
| `UndoSnackBarHost` | глобально | `SnackBar` с «Отменить» |
| `AttentionDigestHost` | глобально | `AppBanner` со сводкой |
| `HandoffRequestHost` | глобально | `AppBanner` с передачей чата |
| `DeviceRequestHost` | глобально | `AppBanner` с запросом устройства |
| `FollowHost` | глобально | `AppBanner` режима слежения |
| `ChatStepLedger → CommandOutput` | шаг | `xterm2`-терминал |
| `FileChangeView` / `ReadFileView` / `DiffView` | шаг, подтверждение | специализированные блоки |

## 15. Повторяющиеся узлы и кандидаты на рационализацию

Ниже — не приговор, а карта мест, где дерево уже дублируется или почти дублируется.
Приоритет: сверху вниз.

### 15.1. Карточки решений: чат и входящие

Самый крупный дубль. Одно и то же решение рисуется дважды:

| Смысл | В чате | Во входящих |
| --- | --- | --- |
| Подтверждение | `_ApprovalCard` | `_ApprovalInboxCard` |
| Вопрос | `_QuestionCard` | `_QuestionInboxCard` |
| Правка файлов | `_EditFileChangesCard` | `_EditFilesInboxCard` |

Совпадают иконка, тон, `CodeBlock`, `DiffView`, текст риска, проверки
`requiresApprovalPolicy` / `requiresTrustedDevice`, подписи о переданном чате. Различаются
только источник действия (`ChatBloc` против `ChatListCubit`) и набор кнопок.

Предложение: вынести представление в общий виджет (`ApprovalCardView`, `QuestionCardView`,
`EditFilesCardView`) с колбэками и слотами действий. Тогда правила «что можно показать»
живут в одном месте, а чат и входящие передают только команды.

### 15.2. Бейдж-иконка

Одинаковая конструкция `DecoratedBox` + `Padding` + `Icon` встречается в:

- `ChatWelcome` (иконка приветствия);
- `ProjectPage` (иконка проекта в шапке);
- `ProjectCard` (иконка проекта в списке);
- `HostCard` (иконка системы);
- `OnboardingPage` (иконка шага).

Предложение: `AppIconBadge` с `icon`, `size`, `tone` или `background`. Это уберёт ручные
`BoxDecoration` и разъезд по радиусам.

### 15.3. Строка навигации

`_SidebarRow` (панель), `_GroupTile` (настройки) и `IconButton` в `WorkspaceRail` —
три вида одного смысла «иконка + подпись + выбранное состояние + бейдж». Разная плотность оправдана, но выделение, бейдж и поведение наведения
можно свести к одному `AppNavRow` с вариантами `expanded` / `rail` / `chip`.

### 15.4. Метаданные и статусы

| Дубль | Где | Что делать |
| --- | --- | --- |
| `MetaChip` [kit] | чипы модели, контекста, цены | Оставить общим |
| `_MetaChip` | `chat_meta_bar.dart` — интерактивный чип настройки | Переименовать в `_SettingChip` и не смешивать с данными |
| `_MetaChip` | `local_models_section.dart` — данные модели | Заменить на `MetaChip` [kit] |
| `StatusDot` [kit] | статусы | Использовать везде |
| `_StatusDot` | `profile_menu.dart` | Заменить на `StatusDot` [kit] |
| `_StatusDot` | `agent_profiles_section.dart` | Заменить на `StatusDot` [kit] |
| `_CountBadge` | `workspace_sidebar.dart` | Заменить на `Badge` [M] или общий бейдж |

### 15.5. Строки «подпись — значение»

`_InfoRow` есть в `chat_context_dialog.dart` и в `api_key_info_card.dart`. Обе строки —
«слева подпись, справа значение», отличаются весом и переносом. Кандидат на `AppInfoRow`
в `app_ui`.

### 15.6. Подсказки выбора

`_SuggestionTile` есть в `command_palette.dart` и `model_picker_dialog.dart`. Визуально это
одна строка списка с иконкой, заголовком и пояснением. Кандидат на общий `AppSuggestionTile`,
если различия сводятся к данным и подсветке.

### 15.7. Каркасы состояний

`_ChatBlankBody`, `_ChatLoadingBody` и `_ChatDeletedBody` используют общий `_ChatScaffold`:
шапка и колонка больше не дублируются, меняются только слоты тела и композера. Активный чат
по-прежнему строит полную колонку с лентой, доком и композером; его каркас отличается набором
слотов, а не копией шапки.

В списках и настройках состояния уже единообразны: `AppEmptyState`, `CircularProgressIndicator`,
`AppBanner` с `AppTone.danger`. Это хороший уровень, его стоит сохранять.

### 15.8. Что не стоит объединять

- `WorkspaceSidebar` и `WorkspaceRail`: разная плотность и разные жесты, общий только набор
  действий. Общий компонент получится с большим числом флагов.
- `ChatComposer` и `_MessageEditComposer`: правка — это тот же композер с другим набором
  действий, дублирования почти нет.
- `MonitorBoard` и `AgentPage`: похожие доски, но разные модели состояния и разные действия.
  Общий слой имеет смысл только на уровне карточки, а не экрана.
- `SettingsPage` и `ProjectPage`: обе страницы — список секций, но настройки имеют навигацию
  по группам. Общий `SettingsScaffold` возможен, общий экран — нет.

## 16. Расхождения документации и кода

При сверке дерева обнаружены места, где [WIDGET_BOOK.md](WIDGET_BOOK.md) и
[RULEBOOK.md](RULEBOOK.md) описывают не текущий код:

- В `WIDGET_BOOK.md` (`ChatView`) и `RULEBOOK.md` (раздел 14) сказано, что в шапке чата есть
  статус агента (`StatusDot`). В `_Header` (`chat_view.dart`) статуса нет: только название,
  кнопка меню и действия присутствия. Статус работы виден в композере (кнопки остановки и
  паузы) и в списке чатов.
- В `WIDGET_BOOK.md` (`ChatWelcome`) сказано про три подсказки (`ActionChip`), которые
  заполняют поле ввода. В `chat_welcome.dart` подсказок нет: только иконка, заголовок и
  подзаголовок с хостом.
- В `RULEBOOK.md` (раздел 2) композер и пузыри отнесены к радиусу `xl` (28). В коде
  `ChatDensity.composerRadius` даёт `lg` (16) для regular и narrow, `md` (12) для tiny;
  пузырь пользователя тоже `lg` (`AppRadius.lgAll`).

Эти расхождения стоит либо вернуть в код, либо поправить документацию — но не оставлять
описание и дерево в разных состояниях.

## 17. Как поддерживать дерево

1. Меняя экран, правьте его ветку в этом файле в той же правке.
2. Новый повторяющийся узел сначала проверьте по разделу 15: возможно, он уже есть.
3. Новый экран добавляйте в карту маршрутов (раздел 2) и отдельным разделом с деревом.
4. Если виджет переехал из `[local]` в `[kit]` или `[app]`, обновите пометку и
   [WIDGET_BOOK.md](WIDGET_BOOK.md).
5. Дерево не заменяет тесты: состояния из `RULEBOOK.md` (пусто, загрузка, ошибка, ожидание,
   отключено) должны быть видны в ветках дерева.
