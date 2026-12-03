# Логическое дерево ProbablyWorks

Документ описывает **логическую** иерархию: доменные объекты, состояние клиента, события и
производные флаги, из которых экран выбирает виджеты. Визуальная иерархия — в
[WIDGET_TREE.md](WIDGET_TREE.md). Вместе они отвечают на два разных вопроса:

- **логическое дерево** — почему экран показывает именно это;
- **визуальное дерево** — из каких виджетов это собрано и как выглядит.

Визуальная версия этого документа — страницы `06 · Логика` и `07 · Переходы` в
[ProbablyWorks.figcraft](ProbablyWorks.figcraft). Там логические состояния соединены стрелками
с блоками виджетов, а у блоков стоят ссылки на страницу, где они разобраны подробно.

Анализ сложных зависимостей и план понижения состояния — [DEPENDENCY_ANALYSIS.md](DEPENDENCY_ANALYSIS.md).

## 1. Слои

| Слой | Где живёт | Что содержит | Не знает о |
| --- | --- | --- | --- |
| Домен | `packages/pw_agent/lib/agent/domain/`, `packages/pw_agent/lib/core/domain/` | `Chat`, `ChatMessage`, `ToolRun`, `ApprovalRequest`, `UserQuestion`, `Project`, `Host`, `AttentionSnapshot` | Виджетах и маршрутах |
| Клиентское состояние | `lib/features/*/presentation/bloc/`, `cubit` | `ChatState`, `ChatListState`, `AgentOverviewState`, `ProjectsState`, `SettingsState` | Конкретных виджетах |
| Навигация | `lib/app/router/`, `workspace_navigation.dart` | `WorkspaceTab`, `ChatRoute`, `ProjectRoute`, выбранный чат и раздел | Внутреннем состоянии экрана |
| Визуальный слой | `lib/features/*/presentation/`, `lib/app/ui/` | `ChatView`, `ChatAttentionDock`, `InboxPage`, `AppSection` | Источнике данных |

Правило: логическое состояние не импортирует виджеты. Виджет читает состояние и выбирает
ветку. Одно состояние может давать несколько виджетов, один виджет может обслуживать
несколько состояний.

## 2. Обозначения

| Пометка | Значение |
| --- | --- |
| `[domain]` | Доменная модель или значение |
| `[state]` | Поле состояния Cubit/Bloc |
| `[derived]` | Геттер или вычисленный флаг |
| `[event]` | Событие, меняющее состояние |
| `[widget]` | Виджет, который видит пользователь |
| `[route]` | Маршрут или навигационное состояние |
| `→` | Переход, связь или «показывается как» |

## 3. Верхний уровень

```text
AgentProfile
└─ Workspace /a/:profileId
   ├─ AgentStatus                  online | connecting | offline
   ├─ WorkspaceTab
   │  ├─ ChatsTab
   │  │  ├─ NewChatRoute
   │  │  └─ ChatRoute(chatId)
   │  ├─ InboxRoute
   │  ├─ AgentRoute
   │  ├─ ProjectsTab
   │  │  ├─ ProjectsRoute
   │  │  └─ ProjectRoute(projectId)
   │  ├─ HostsRoute
   │  └─ SettingsRoute(group)
   └─ Глобальные состояния
      ├─ PresenceLifecycle         фокус, активный чат, вкладки
      ├─ ClientHandoffRequest      передача чата
      ├─ DeviceRequest             запрос устройства
      ├─ AttentionDigest           «пока вас не было»
      ├─ NotificationPause         пауза уведомлений
      └─ Undo / CommandPalette     глобальные действия
```

Профиль выбирает API и хранилище. Вкладка выбирает маршрут. Внутри вкладки открытый объект —
это параметр маршрута, а не отдельное поле состояния оболочки.

## 4. Доменные объекты

```text
AgentProfile
├─ Host[]                    локальный или SSH
├─ Project[]                 hostId + workspace + policy + trust + memory
├─ Chat[]
│  ├─ Chat                   id, title, hostId, workspace, projectId, policyMode
│  ├─ ChatMessage[]          role, text, seq, toolCalls, reasoning
│  ├─ ToolRun[]              command, status, output, fileChange
│  ├─ QueuedPrompt[]         очередь сообщений
│  ├─ PendingAction[]        действия устройства до агента
│  ├─ ApprovalRequest[]      подтверждение команды
│  ├─ UserQuestion[]         вопрос агента
│  └─ EditFileChangesRequest[]  выбор отката файлов
├─ AttentionSnapshot
│  ├─ ChatAttention[]        решения, проблемы, непрочитанное
│  ├─ ChatSnooze[]           отложенные напоминания
│  └─ NotificationPause?     пауза уведомлений
├─ AttentionDigest           сводка «пока вас не было»
├─ AgentOverview
│  └─ AgentOverviewItem[]    фаза, очередь, инструмент, решения, расход
└─ ModelCatalog / ModelRuntime / AppLimits
```

### 4.1. `ChatAttentionReason`

Причина попадания чата во входящие и её приоритет:

| Причина | Приоритет | Решение | Проблема | Карточка |
| --- | --- | --- | --- | --- |
| `approval` | 0 | да | — | `_ApprovalInboxCard` |
| `question` | 0 | да | — | `_QuestionInboxCard` |
| `editFiles` | 0 | да | — | `_EditFilesInboxCard` |
| `failed` | 1 | — | да | `_ProblemInboxCard` |
| `stepLimit` | 2 | — | да | `_ProblemInboxCard` |
| `budget` | 2 | — | да | `_ProblemInboxCard` |
| `stalled` | 2 | — | да | `_ProblemInboxCard` |
| `unread` | 3 | — | — | `_UnreadInboxCard` |

Карточки решений важнее проблем, проблемы — важнее простого непрочитанного. Счётчик
`actionableCount` складывает карточки и проблемы, но не непрочитанное.

## 5. Клиентское состояние

### 5.1. `ChatState`

| Группа | Поля | Смысл |
| --- | --- | --- |
| Идентичность | `chatId`, `chat`, `project`, `unsaved` | Что открыто и записано ли это в БД |
| История | `messages`, `runs`, `unreadFromSeq`, `restoreAnchorSeq` | Лента, шаги, непрочитанное, якорь |
| Живой ход | `isRunning`, `paused`, `pauseRequested` | Что происходит сейчас |
| Поток | `text`, `reasoning`, `live` в `ChatStreamState` | Токены ответа и вывод команд вне `ChatState` |
| Внимание | `approvals`, `questions`, `editFileChanges`, `pendingActions`, `queue` | Что ждёт решения или отправки |
| Проблемы | `failure`, `stepLimitReached`, `budgetReached`, `stalledReached` | Почему ход не продолжается |
| Доступ | `handedOffTo`, `following`, `readOnly`, `capabilities` | Можно ли менять чат с этого экрана |
| Модель | `catalog`, `defaultModelId`, `chatReasoning`, `effectiveReasoning`, `contextLimit`, `promptTokens` | Что и как отвечает |
| Присутствие | `clientSessions`, `otherSessions`, `currentSession`, `followSource` | Кто ещё смотрит чат |
| Черновик | `draft`, `draftId`, `attachments`, `mentions` | Что набрано, но не отправлено |
| Оформление | `stepsDisplay`, `limits` | Как показывать шаги и что разрешено |

Ключевые производные флаги:

- `readOnly = handedOff || following`;
- `handedOff = handedOffTo != null`;
- `following = currentSession.followSession != null`;
- `modelPending`, `modelUnavailable`, `modelProviderUnavailable`, `modelProviderDisabled`;
- `firstUnreadMessageId` — первое непрочитанное сообщение;
- `effectiveModelId`, `effectiveReasoning`, `effectiveReasoningEffort`.

### 5.2. `ChatListState`

| Поле | Смысл | Куда влияет |
| --- | --- | --- |
| `chats` | Список чатов профиля | `ChatListPanel`, полоса чатов |
| `hosts` | Хосты | Подписи и фильтры |
| `sessions` | Присутствие клиентов | Бейдж соседей, `ClientPresenceDialog` |
| `runningIds` | Чаты, где идёт ход | Бейдж «Агент», строки списка |
| `waitingIds` | Чаты, где ждут решения | Строки списка, бейдж входящих |
| `attention` | `AttentionSnapshot` | Входящие, бейджи, snooze |
| `attentionLoading` / `attentionError` | Состояние загрузки входящих | Спиннер / баннер |
| `digest` | `AttentionDigest` | Баннер «пока вас не было» |
| `incomingHandoffs` | Запросы передачи | `HandoffRequestHost` |
| `handoffOwners` | Кому передан чат | Заблокированные карточки входящих |
| `incomingDeviceRequests` | Запросы устройства | `DeviceRequestHost` |
| `actionableCount` | Решения по всем чатам | Бейдж входящих |
| `unreadCount` / `unreadTotal` | Непрочитанное | Бейдж приложения и вкладки |

### 5.3. Остальные состояния

| Cubit | Состояние | Что решает |
| --- | --- | --- |
| `AgentOverviewCubit` | `overview`, `loading`, `error`, `supported` | Пульт: сводка и строки; создаётся в `AgentPage` |
| `MonitorCubit` | `overview`, `status`, `loading`, `supported`, `error`, `recent` | Доска состояния без записи |
| `ProjectsCubit` | `projects`, `hosts`, `chatCounts`, `loading` | Активные и архивные проекты |
| `HostsCubit` | `hosts`, `testing` | Список хостов и проверка связи |
| `SettingsCubit` | `catalog`, `runtime`, модели, тема, язык, политика, лимиты, `saved` | Группы настроек |
| `OnboardingCubit` | `step`, `checking`, `keyVerified`, `models`, `workspace`, `created` | Шаги мастера |
| `SidebarCubit` | `width`, `collapsed` | Раскладка панели |
| `WorkspaceChatsCubit` | `openChatIds`, `openChatTitles`, `activeChatId` | Полоса открытых чатов |

## 6. Переходы «логическое состояние → виджет»

### 6.1. Чат: корневые ветки

| Условие | Виджет | Где смотреть |
| --- | --- | --- |
| `chatDeleted` | `_ChatDeletedBody` + `_ChatScaffold` + `AppEmptyState` | `02 · Чат`, «Верхние состояния» |
| `chat == null && chatId == null` | `_ChatBlankBody` + `_ChatScaffold` | `02 · Чат` |
| `chat == null` | `_ChatLoadingBody` + `_ChatScaffold` + `ComposerSkeleton` | `02 · Чат` |
| `loading` | `CircularProgressIndicator`, `ExcludeFocus`, `IgnorePointer` | `02 · Чат` |
| `readOnly` | Композер скрыт, баннер передачи/слежения | `02 · Чат`, «Шапка» |
| `empty` | `ChatWelcome` + `ChatComposer(centered: true)` | `02 · Чат`, «Пустой чат» |
| иначе | `_Header`, `ChatTimeline`, `ChatAttentionDock`, `ChatComposer` | `02 · Чат` |

### 6.2. Чат: внимание и проблемы

| Логическое условие | Виджет | Где смотреть |
| --- | --- | --- |
| `approvals` | `_ApprovalCard` (`ActionCard`, `CodeBlock`, `DiffView`) | `02 · Чат`, «Панель внимания» |
| `questions` | `_QuestionCard` | `02 · Чат` |
| `editFileChanges` | `_EditFileChangesCard` | `02 · Чат` |
| `pendingActions` | `_PendingActionsCard` | `02 · Чат` |
| `queue` | `_QueueCard` | `02 · Чат` |
| `actionNotices` | `AppBanner` с объяснением действия | `02 · Чат` |
| `failure` | `AppBanner` (`danger`) | `02 · Чат` |
| `failureNewChatOffline` | `AppBanner` (`warning`) | `02 · Чат` |
| `draftConflict` | `AppBanner` + «Принять / Оставить» | `02 · Чат` |
| `modelProviderUnavailable` | `AppBanner` (`warning`) | `02 · Чат` |
| `trustNeeded` | `AppBanner` + «Доверять папке» | `02 · Чат` |
| `pauseRequested` | `AppBanner` (`info`) | `02 · Чат` |
| `paused` | `AppBanner` + «Продолжить» | `02 · Чат` |
| `stepLimitReached` | `AppBanner` + «Продолжить» | `02 · Чат` |
| `budgetReached` | `AppBanner` + «Продолжить» | `02 · Чат` |
| `stalledReached` | `AppBanner` + «Продолжить» | `02 · Чат` |
| `readOnly` + карточки | `_CollapsedDock` + бейджи | `02 · Чат` |

### 6.3. Чат: лента и сообщения

| Логическое условие | Виджет |
| --- | --- |
| `message.role == user` | `_UserMessage` (пузырь, max 560) |
| `message.role == assistant`, текст пуст | ничего |
| `message.role == assistant`, текст есть | `_AssistantMessage` + `AppMarkdown` |
| `message.role == event` | `_EventLine` |
| `message.role == tool` | `SizedBox.shrink` |
| `message.reasoning` | `ThoughtStep` внутри `ChatStepLedger` |
| `runs` с `messageId` | `RunStep` внутри `ChatStepLedger` |
| `message.seq > unreadFromSeq` | `_UnreadDivider` |
| `chat.compactionSummary` | `ChatCompactionMarker` |
| `isRunning` | группа шагов раскрыта, кнопки «Пауза / Остановить» |
| `lastAnswer` | кнопка «Копировать» под ответом |

### 6.4. Чат: композер и строка настроек

| Логическое условие | Виджет |
| --- | --- |
| `draft` / `mentions` | `ComposerInput` / `MentionComposerInput` |
| `attachments` | `ChatReveal → Wrap → InputChip` |
| `isRunning && field empty` | «Пауза», «Остановить» |
| `isRunning && field has text` | «Отправить» (в очередь), «Вмешаться» |
| `!isRunning && field has text` | «Отправить» |
| `!isRunning && field empty` | ничего справа |
| `project != null` | чип проекта |
| `hosts` + `chat.hostId` | чип хоста |
| `chat.workspace` | чип папки |
| `effectiveModelId` | чип модели |
| `modelPending` / `modelUnavailable` / provider flags | предупреждение в чипе модели |
| `reasoning != none` | значок `psychology` и подсказка |
| `promptTokens` + `contextLimit` | чип контекста и `ChatContextDialog` |
| `density.tiny` | чипы только значки |
| `density.narrow` | чипы с коротким текстом |
| `ChatStreamState.text` | `_LiveTail → AppMarkdown` (только хвост) |
| `ChatStreamState.reasoning` | `_LiveTail → ChatStepLedger` (живое рассуждение) |
| `ChatStreamState.live` | `_LiveLedger → ChatStepLedger` (живой вывод шага) |

### 6.5. Входящие

| Логическое условие | Виджет |
| --- | --- |
| `!attentionSupported` | `AppEmptyState` «недоступно» |
| `attentionLoading && items.empty` | `CircularProgressIndicator` |
| `attentionError` | `AppBanner` + «Повторить» |
| `pause != null` | `AppBanner` паузы |
| `item.hasDecisions` | `AppSection «Решения»` |
| `approvals` | `_ApprovalInboxCard` |
| `questions` | `_QuestionInboxCard` |
| `editFileChanges` | `_EditFilesInboxCard` |
| `item.hasProblem` | `_ProblemInboxCard` |
| `unreadCount > 0` без решений и проблем | `_UnreadInboxCard` |
| `snoozed` | `_SnoozedInboxCard` |
| `handoffOwners[chatId]` | подпись «передано» и disabled-действия |
| всё пусто | `AppEmptyState` |

### 6.6. Агент и монитор

| Логическое условие | Виджет |
| --- | --- |
| `!supported` | `AppEmptyState` |
| `loading && items.empty` | `CircularProgressIndicator` |
| `error` | `AppBanner` + «Повторить» |
| `items.empty` | `AppEmptyState` |
| `phase == waiting` | тон `waiting`, действия решения |
| `phase == running` | тон `progress`, «Пауза / Остановить» |
| `phase == paused` | тон `waiting`, «Продолжить» |
| `phase == queued` | нейтральный, «Открыть» |
| `MonitorState.status == offline` | `AppEmptyState` или `AppBanner` |
| `recent` | `_RecentCompletion` |

### 6.7. Проекты, хосты, настройки, онбординг

| Логическое условие | Виджет |
| --- | --- |
| `ProjectsState.loading` | `CircularProgressIndicator` |
| `projects.empty` | `AppEmptyState` |
| `active` / `archived` | `AppSection` + `ProjectCard` |
| `HostsState.hosts.empty` | `AppEmptyState` + FAB |
| `HostsState.testing` | спиннер в `HostCard` |
| `SettingsState.providerLoading` | спиннер в `ProviderSection` |
| `SettingsState.providerErrors` | ошибка в `ProviderSection` |
| `SettingsState.saved` | `AppSnackBar` / undo |
| `SettingsState.limitsError` | `error` в `AppTextField` |
| `OnboardingState.step` | содержимое шага |
| `OnboardingState.checking` | `LinearProgressIndicator` |
| `OnboardingState.keyError` | `AppBanner` (`danger`) |
| `OnboardingState.keyVerified` | `AppBanner` (`success`) |
| `OnboardingState.canCreate == false` | «Далее» disabled + пояснение |

## 7. Переходы между состояниями

### 7.1. Жизненный цикл чата

```text
Blank ──ChatOpened──▶ Loading ──снимок──▶ Active
Active ──approval/question/editFiles──▶ Waiting
Waiting ──ChatApprovalAnswered / ChatQuestionAnswered / ChatEditFileChangesAnswered──▶ Running
Running ──пауза──▶ Paused ──ChatContinued──▶ Running
Running ──ChatStopped / конец хода──▶ Idle
Active ──handoff / follow──▶ ReadOnly
Active ──ChatDeletedAfter / событие удаления──▶ Deleted
```

События и их эффект:

| Событие | Что меняется | Что видно |
| --- | --- | --- |
| `ChatOpened` | загрузка чата, черновик | `_ChatBlankBody` → `_ChatLoadingBody` → чат |
| `ChatDraftEdited` | `draft`, `mentions` | поле ввода |
| `ChatAttachmentsAdded` / `Removed` | `attachments` | чипы вложений |
| `ChatSubmitted` | очередь/ход, черновик очищается | пузырь пользователя, шаги |
| `ChatPaused` / `ChatPauseRequested` | `paused`, `pauseRequested` | баннер паузы, кнопки |
| `ChatContinued` | `paused = false`, ход продолжается | шаги, композер |
| `ChatStopped` | `isRunning = false` | «Отправить» вместо «Остановить» |
| `ChatApprovalAnswered` | карточка уходит из `approvals` | док уменьшается |
| `ChatQuestionAnswered` | вопрос уходит | док уменьшается |
| `ChatEditFileChangesAnswered` | запрос уходит | карточка исчезает |
| `ChatModelChanged` / `ChatReasoningChanged` | модель/уровень | чип модели, подсказка |
| `ChatPolicyChanged` | `policyMode` | подсветка «+» при авто-подтверждении |
| `ChatHostChanged` | `hostId` | чип хоста, возможен `HostHandoffDialog` |
| `ChatWorkspaceChanged` / `Trusted` | папка/доверие | чип папки, баннер доверия |
| `ChatHandedOff` / presence | `handedOffTo` / `following` | баннер, `readOnly`, композер скрыт |
| `ChatReadRequested` | `unreadFromSeq` / read | разделитель, бейдж |
| `ChatCompactRequested` | сводка | `ChatCompactionMarker` |
| `ChatForkRequested` / `ChatSideChatRequested` | новый маршрут/ветка | новый чат |
| `ChatDeletedAfter` | `chatDeleted` | `_ChatDeletedBody` |

`AgentTextDelta`, `AgentReasoningDelta` и живой вывод (`_onLiveFlush`) не эмитят `ChatState`:
они обновляют `ChatStreamState`. Поэтому таблица выше описывает структурные переходы, а
текст ответа и вывод команд идут в `_LiveTail` / `_LiveLedger`.

### 7.2. Межэкранные переходы

| Откуда | Что происходит | Куда приходит |
| --- | --- | --- |
| Панель / маршрут | `openChat(context, chatId)` | `ChatRoute` → `ChatBloc(ChatOpened)` |
| Входящие, «Ответить» | `ChatListCubit.approve/deny/answer` | сервер → SSE → `AttentionSnapshot` |
| Чат, подтверждение | `ChatApprovalAnswered` | сервер → SSE → `AttentionSnapshot` |
| Пульт агента | нажатие строки | `openChat` |
| Монитор | карточка/кнопка | `WorkspaceRoute` |
| Присутствие | `handoffTo` | `ClientHandoffRequest` → `ChatState.handedOffTo` |
| Присутствие | follow | `ClientSession.followSession` → `ChatState.following` |
| Выбор модели | `ModelPickerDialog` → `ReasoningDialog` | `ChatModelChanged` / `ChatReasoningChanged` |
| Композер, «+» | папка / режим / размышления | `ChatWorkspaceChanged` / `ChatPolicyChanged` / `ChatReasoningChanged` |
| Настройки | сохранение | `SettingsCubit.saved` → snackbar / undo |
| Хосты | форма | `HostsCubit.save` → поток хостов → списки |
| Проект | переименование / доверие / память | `ProjectsCubit` → поток проектов |
| Онбординг | шаг | `OnboardingCubit.step` → содержимое карточки |
| Командная палитра | команда | маршрут или Cubit |

## 8. Индекс: где искать виджет

| Логический блок | Экран | Виджет | Файл |
| --- | --- | --- | --- |
| Корневые ветки чата | `02 · Чат` | `_ChatBlankBody`, `_ChatLoadingBody`, `_ChatDeletedBody` → `_ChatScaffold` | `chat_view.dart` |
| Шапка | `02 · Чат` | `_Header` | `chat_view.dart` |
| Лента | `02 · Чат` | `ChatTimeline` → `_ChatTimelineBody` | `chat_timeline.dart` |
| Живой хвост | `02 · Чат` | `_LiveTail`, `_LiveLedger` | `chat_timeline.dart` |
| Шаги | `02 · Чат` | `ChatStepLedger` | `chat_step_ledger.dart` |
| Внимание | `02 · Чат` | `ChatAttentionDock` → `_DockStreamBody` | `chat_attention_dock.dart` |
| Сообщения | `02 · Чат` | `ChatMessageTile` | `chat_message_tile.dart` |
| Композер | `02 · Чат` | `ChatComposer`, `ChatMetaBar` | `chat_composer.dart`, `chat_meta_bar.dart` |
| Пустой чат | `02 · Чат` | `ChatWelcome` | `chat_welcome.dart` |
| Входящие | `03 · Экраны` | `InboxPage` | `inbox_page.dart` |
| Пульт | `03 · Экраны` | `AgentPage` → `_AgentView` | `agent_page.dart` |
| Монитор | `03 · Экраны` | `MonitorPage` | `monitor_page.dart` |
| Проекты | `03 · Экраны` | `ProjectsPage`, `ProjectPage` | `projects_page.dart`, `project_page.dart` |
| Хосты | `03 · Экраны` | `HostsPage`, `HostCard` | `hosts_page.dart`, `host_card.dart` |
| Настройки | `03 · Экраны` | `SettingsPage` → `sectionsFor(selectedGroup)` | `settings_page.dart` |
| Онбординг | `03 · Экраны` | `OnboardingPage` | `onboarding_page.dart` |
| Подключение | `03 · Экраны` | `WebConnectPage` | `web_connect_page.dart` |
| Статус соединения | оболочка | `BackendStatusHost`, `BackendStatusScope` | `lib/app/backend/backend_status.dart` |
| Глобальные оверлеи | `04 · Диалоги` | `AttentionDigestHost`, `HandoffRequestHost`, `DeviceRequestHost`, `FollowHost` | `lib/features/workspace/presentation/widgets/` |
| Решения в чате | `04 · Диалоги` | `ActionCard`, `CodeBlock`, `DiffView` | `packages/app_ui`, `lib/app/ui` |

## 9. Как поддерживать

1. Меняя состояние, правьте таблицу «логическое условие → виджет» в той же правке.
2. Новое событие добавляйте в раздел 7 и в страницу `07 · Переходы` в FigCraft.
3. Новый виджет добавляйте в индекс (раздел 8) и в `WIDGET_TREE.md`.
4. Если виджет переехал, обновляйте ссылку на страницу FigCraft и файл.
5. Логическое дерево не заменяет визуальное: одно описывает решение, другое — его вид.
