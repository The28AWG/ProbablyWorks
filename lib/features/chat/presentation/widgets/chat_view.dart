import 'dart:async';

import 'package:auto_route/auto_route.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/profiles/profile_scope.dart';
import 'package:probably_works/app/shortcuts/keybinding_service.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/core/outbox/chat_outbox.dart';
import 'package:probably_works/core/platform/app_platform.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_attention_dock.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_column.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_composer.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_context_dialog.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_density.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_meta_bar.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_timeline.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_welcome.dart';
import 'package:probably_works/features/chat/presentation/widgets/companion_upload_dialog.dart';
import 'package:probably_works/features/chat/presentation/widgets/guest_handoff_dialog.dart';
import 'package:probably_works/features/chat/presentation/widgets/host_handoff_dialog.dart';
import 'package:probably_works/features/chat/presentation/widgets/mention_text_controller.dart';
import 'package:probably_works/features/chat/presentation/widgets/side_chats_menu.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/chats/presentation/fork_tasks_prompt.dart';
import 'package:probably_works/features/hosts/presentation/widgets/host_directory_picker.dart';
import 'package:probably_works/features/models/presentation/reasoning_labels.dart';
import 'package:probably_works/features/models/presentation/widgets/model_picker_dialog.dart';
import 'package:probably_works/features/models/presentation/widgets/model_runtime_builder.dart';
import 'package:probably_works/features/models/presentation/widgets/reasoning_dialog.dart';
import 'package:probably_works/features/workspace/presentation/bloc/workspace_chats_cubit.dart';
import 'package:probably_works/features/workspace/presentation/navigation/workspace_navigation.dart';
import 'package:probably_works/features/workspace/presentation/widgets/client_presence.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_agent/agent/api/hosts_api.dart';
import 'package:pw_agent/agent/attachments/attachment_loader.dart';
import 'package:pw_agent/agent/context/context_compactor.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/host_handoff.dart';
import 'package:pw_agent/agent/domain/workspace_entry.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/agent/loop/prompt_queue.dart';
import 'package:pw_agent/core/config/app_limits.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';
import 'package:pw_agent/core/logging/app_log.dart';
import 'package:pw_agent/core/util/workspace_path.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:pw_agent/providers/ai/reasoning.dart';
import 'package:uuid/uuid.dart';

/// Один чат: шапка, лента, док внимания и композер с настройками.
/// Используется и в компактном маршруте, и в оболочке.
///
/// Блок и тело чата живут, пока открыт вид: смена [chatId] переключает чат на месте. Черновик у каждого
/// чата свой: при переключении поле ввода показывает черновик открываемого чата. Композер с настройками
/// держит прежние значения до прихода данных нового чата и заблокирован на время загрузки.
class ChatView extends StatefulWidget {
  const ChatView({
    this.chatId,
    this.jumpToMessageId,
    this.seedChat,
    this.seedHosts = const [],
    this.onCreated,
    this.onChatDeleted,
    this.onChatLoaded,
    this.leading,
    this.recentChatsBuilder,
    super.key,
  });

  /// Открытый чат. Null — новый чат: стартовый экран, чат создастся при первой отправке.
  final String? chatId;

  /// Сообщение, к которому нужно прокрутить ленту после загрузки.
  final String? jumpToMessageId;

  /// Слева в шапке, в той же строке, что и название (кнопка «назад» на узком экране).
  final Widget? leading;

  /// Создаёт кнопку недавних чатов справа в шапке.
  ///
  /// Билдер, а не готовый виджет: страница не создаёт его заранее, если шапка
  /// так и не построится. Null — экран вне рабочей области, где переключаться
  /// между открытыми чатами не на что.
  final WidgetBuilder? recentChatsBuilder;

  /// Чат из уже загруженного списка: шапка и композер появляются в первом кадре, без скелета.
  /// Null — чат ещё не в списке (например, открыт по маршруту на узком экране): покажем скелет,
  /// если до этого ничего не открывали.
  final Chat? seedChat;
  final List<Host> seedHosts;

  /// Новый чат записан в БД после первой отправки. Владелец экрана переключает выбор на него.
  final ValueChanged<String>? onCreated;

  /// Чат удалён здесь или в другом окне. Владелец маршрута уводит экран на
  /// стартовый, чтобы не оставлять пользователя на пустой загрузке.
  final VoidCallback? onChatDeleted;

  /// Загруженный чат или его новый заголовок.
  ///
  /// Владелец экрана запоминает подпись открытого чата: боковая ветка не
  /// входит в основной список, и без этого список недавних называл бы её
  /// «Новый чат».
  final ValueChanged<Chat>? onChatLoaded;

  @override
  State<ChatView> createState() => _ChatViewState();
}

class _ChatViewState extends State<ChatView> {
  final _drafts = getIt<ChatDraftStore>();
  ChatBloc? _bloc;
  StreamSubscription<ChatState>? _stateSub;
  var _deletionHandled = false;

  /// Последний чат и заголовок, о которых сообщили владельцу экрана. Нужны,
  /// чтобы не дёргать его на каждое изменение ленты.
  String? _reportedChatId;
  String? _reportedTitle;

  ChatBloc get _chat => _bloc!;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_bloc != null) return;
    final scope = ProfileScope.maybeOf(context);
    final settings = getIt.isRegistered<ClientSettings>()
        ? getIt<ClientSettings>()
        : null;
    _bloc = ChatBloc(
      scope?.chatApi ?? getIt<ChatApi>(),
      getIt<LiveOutputBus>(),
      _drafts,
      seedChat: widget.seedChat,
      seedHosts: widget.seedHosts,
      onChatCreated: (id) => widget.onCreated?.call(id),
      settings: settings,
      // Очередь принадлежит устройству и профилю: у другого агента свои
      // отложенные сообщения и свои id чатов.
      outbox: settings == null ? null : ChatOutbox(settings),
      outboxProfile: scope?.profile.id ?? ChatOutbox.defaultProfile,
      // Тот же манифест, что уходит в рукопожатии. Если клиент ещё не
      // зарегистрирован (узкий тест), остаётся полный набор, как у старого
      // клиента.
      capabilities: currentDeviceCapabilities,
    )..add(_openEvent(widget.chatId));
    _stateSub = _bloc!.stream.listen(_onChatState);
  }

  /// Удалённый чат закрывается один раз, даже если блок успел отправить
  /// несколько состояний подряд.
  void _onChatState(ChatState state) {
    final chat = state.chat;
    if (chat != null &&
        (chat.id != _reportedChatId || chat.title != _reportedTitle)) {
      _reportedChatId = chat.id;
      _reportedTitle = chat.title;
      widget.onChatLoaded?.call(chat);
    }
    if (!state.chatDeleted || _deletionHandled) return;
    _deletionHandled = true;
    final callback = widget.onChatDeleted;
    if (callback == null) return;
    // Навигация во время обработки состояния блока недопустима: сначала кадр.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) callback();
    });
  }

  @override
  void didUpdateWidget(ChatView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final chatId = widget.chatId;
    if (chatId == oldWidget.chatId) return;
    _deletionHandled = false;
    // Новый чат, который только что записан после отправки: блок уже открыт на нём, второй раз не открываем.
    if (chatId != null && chatId == _chat.state.chatId) return;
    _chat.add(
      _openEvent(
        chatId,
        seedChat: widget.seedChat,
        seedHosts: widget.seedHosts,
      ),
    );
  }

  ChatEvent _openEvent(
    String? chatId, {
    Chat? seedChat,
    List<Host> seedHosts = const [],
  }) => chatId == null
      ? const ChatDraftOpened()
      : ChatOpened(chatId, seedChat: seedChat, seedHosts: seedHosts);

  @override
  void dispose() {
    unawaited(_stateSub?.cancel());
    unawaited(_chat.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => BlocProvider.value(
    value: _chat,
    child: ChatBody(
      leading: widget.leading,
      recentChatsBuilder: widget.recentChatsBuilder,
      drafts: _drafts,
      jumpToMessageId: widget.jumpToMessageId,
    ),
  );
}

/// Тело чата без создания блока: блок должен быть выше по дереву (см. [ChatView]).
class ChatBody extends StatefulWidget {
  const ChatBody({
    this.leading,
    this.recentChatsBuilder,
    this.drafts,
    this.jumpToMessageId,
    super.key,
  });

  /// См. [ChatView.leading].
  final Widget? leading;

  /// См. [ChatView.recentChatsBuilder].
  final WidgetBuilder? recentChatsBuilder;

  /// См. [ChatView.jumpToMessageId].
  final String? jumpToMessageId;

  /// Куда писать неотправленную правку. Null в виджет-тестах: правка живёт только в этом виджете.
  final ChatDraftStore? drafts;

  @override
  State<ChatBody> createState() => _ChatBodyState();
}

class _ChatBodyState extends State<ChatBody> {
  final _composer = MentionTextController();

  /// Поле правки уже отправленного сообщения. Не связано с черновиком нижнего композера.
  final _editController = MentionTextController();

  /// Композер переезжает между центром пустого чата и низом ленты. Ключ сохраняет его состояние при переезде.
  final _composerKey = GlobalKey();
  var _dragging = false;
  var _draftId = 0;
  var _draftRemoteId = 0;

  /// Сообщение, пузырь которого сейчас заменён композером. Одно за раз.
  String? _editingId;
  String? _editingChatId;

  /// Снимок сообщения на момент открытия правки. С ним сравниваем текст, в том числе
  /// при закрытии виджета, когда состояние блока уже нельзя читать.
  ChatMessage? _editingSource;
  List<AttachmentRef> _editAttachments = const [];
  List<MentionRef> _editMentions = const [];

  /// Проект, по которому ищутся упоминания. Кэш нужен новому чату:
  /// `projectId` появляется только после первой отправки, а папка может уже
  /// принадлежать существующему проекту.
  String? _mentionScopeKey;
  String? _mentionProjectKey;
  String? _mentionProjectId;

  /// В тестах сервис может быть не зарегистрирован: тогда остаётся набор `@`.
  KeybindingService? get _keybindings => getIt.isRegistered<KeybindingService>()
      ? getIt<KeybindingService>()
      : null;

  /// Правки, когда [ChatBody.drafts] не передан (виджет-тесты). В приложении их держит хранилище.
  final _memoryEdits = <String, Map<String, ChatDraft>>{};

  /// Правка уже отправлена и ждёт ответ по откату файлов. Пока диалог открыт, поле не сворачивается
  /// из-за начала хода: иначе отмена отката потеряла бы место, куда вернуться.
  var _editPending = false;

  @override
  void initState() {
    super.initState();
    // Поле сразу показывает черновик текущего чата. Слушатель подключаем после, чтобы не отправить его обратно.
    final initial = context.read<ChatBloc>().state;
    _composer.resetDraft(initial.draft, initial.mentions);
    _composer.addListener(_onTextChanged);
    _composer.onMentionsChanged = (_) => _onTextChanged();
    _editController.addListener(_onEditText);
    _editController.onMentionsChanged = (_) => _onEditText();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final state = context.read<ChatBloc>().state;
      _mentionScopeKey = _mentionScopeOf(state);
      _mentionProjectId = state.project?.id;
      if (_mentionProjectId == null) {
        unawaited(_resolveMentionProjectForState(state));
      }
    });
  }

  @override
  void dispose() {
    // Сначала запоминаем правку, потом блок при закрытии сразу пишет её в БД.
    _rememberEdit();
    _composer.removeListener(_onTextChanged);
    _editController.removeListener(_onEditText);
    _composer.dispose();
    _editController.dispose();
    super.dispose();
  }

  void _onTextChanged() => context.read<ChatBloc>().add(
    ChatDraftEdited(
      _composer.text,
      mentions: _composer.mentions,
      selectionOffset: _composer.selection.isValid
          ? _composer.selection.baseOffset
          : null,
      selectionEnd: _composer.selection.isValid
          ? _composer.selection.extentOffset
          : null,
    ),
  );

  /// Плотность считается по ширине области чата (без боковой панели), а не по окну: см. [ChatDensity].
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => ChatDensityScope(
      density: ChatDensity.fromWidth(constraints.maxWidth),
      child: _body(context),
    ),
  );

  Widget _body(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return BlocConsumer<ChatBloc, ChatState>(
      listenWhen: (previous, current) =>
          previous.draftId != current.draftId ||
          previous.draftRemoteId != current.draftRemoteId ||
          previous.chatId != current.chatId ||
          previous.project?.id != current.project?.id ||
          previous.chat?.hostId != current.chat?.hostId ||
          previous.chat?.workspace != current.chat?.workspace ||
          previous.unsaved != current.unsaved ||
          previous.isRunning != current.isRunning ||
          previous.messages != current.messages,
      listener: _onBlocState,
      builder: (context, state) {
        final chat = state.chat;
        // Чат удалён здесь или в другом окне: не показываем бесконечную
        // загрузку по записи, которой уже нет.
        if (state.chatDeleted) {
          return _ChatDeletedBody(leading: widget.leading);
        }
        // Без перехода: fade всего тела на каждом открытии рисует весь экран через saveLayer.
        // Стартовый кадр нового чата: блок ещё готовит пустой чат, спиннера и скелета нет.
        if (chat == null && state.chatId == null) {
          return _ChatBlankBody(leading: widget.leading);
        }
        // Без чата (нет в списке) — полный каркас. С чатом из списка шапка и композер настоящие,
        // а при загрузке ленты меняется только её область.
        if (chat == null) return _ChatLoadingBody(leading: widget.leading);
        final bloc = context.read<ChatBloc>();
        final deviceActions = bloc.supportsClientDevices;
        final controlActions = bloc.supportsControl;
        final density = ChatDensityScope.of(context);
        // Имя устройства в чипе управления может быть длинным. Без предела
        // хвост шапки раздувается и переполняет узкий экран: заголовок сжат
        // до нуля, а чип всё равно не помещается. На узкой области подпись
        // обрезается многоточием, полное имя остаётся в подсказке. На самой
        // узкой (телефон) остаётся только значок: подпись и кнопка соседей
        // вместе не помещаются рядом с кнопкой боковой панели.
        final controlChipMaxWidth = density == ChatDensity.regular
            ? 180.0
            : AppLayout.chipNarrowMaxWidth;
        final controlChipIconOnly = density == ChatDensity.tiny;
        // Сравниваем устройства, а не сессии: у одного устройства может быть
        // несколько окон, и выбранное окно не обязано быть текущим. Иначе
        // соседняя вкладка того же устройства показывала бы «Управление на
        // <это же устройство>».
        final currentDeviceKey = state.clientSessions
            .where((session) => session.current)
            .firstOrNull
            ?.deviceKey;
        final controlSession = state.clientSessions
            .where((session) => session.control)
            .firstOrNull;
        final controlLabel = controlSession == null
            ? null
            : controlSession.deviceKey == currentDeviceKey
            ? l10n.chatPresenceControl
            : l10n.chatPresenceControlOn(
                clientSessionDeviceLabel(controlSession),
              );
        final forkTitle = chat.title.isEmpty ? l10n.chatsNew : chat.title;
        // Пустой чат (в том числе новый): композер по центру под приветствием. Как только появилось
        // сообщение или ход начался, композер уходит вниз. Переход сохраняет состояние композера (фокус, текст).
        final readOnly = chat.isSubagent || state.readOnly;
        final sideChatsVisible =
            bloc.supportsSideChats &&
            !readOnly &&
            !state.unsaved &&
            state.sideChats.isNotEmpty;
        final unknownDevice = l10n.chatPresenceUnknownDevice;
        final empty =
            !readOnly &&
            !state.loading &&
            !state.isRunning &&
            !state.messages.any((m) => m.role != MessageRole.tool);
        final composer = readOnly
            ? const SizedBox.shrink()
            : KeyedSubtree(
                key: _composerKey,
                // Во время загрузки чата настройки относятся к прежнему чату: меняются только после загрузки.
                // Фокус тоже снимаем: иначе текст набрался бы в поле, которое сейчас относится к прежнему чату.
                child: ExcludeFocus(
                  excluding: state.loading,
                  child: IgnorePointer(
                    ignoring: state.loading,
                    child: ChatComposer(
                      state: state,
                      centered: empty,
                      controller: _composer,
                      attachments: state.attachments,
                      // Пока открыта правка, брошенные файлы идут в неё, а не в черновик следующего сообщения.
                      dragging: _dragging && _editingId == null,
                      workspace: chat.workspace,
                      policy: chat.policyMode,
                      reasoning: state.chatReasoning,
                      reasoningOptions: reasoningOptions(
                        state.reasoningCapability,
                        allowInherit: true,
                      ),
                      defaultReasoning: state.defaultReasoning,
                      onPickWorkspace: () => _pickWorkspace(bloc, chat),
                      onPolicySelected: (mode) =>
                          bloc.add(ChatPolicyChanged(mode)),
                      onReasoningSelected: (reasoning) =>
                          bloc.add(ChatReasoningChanged(reasoning)),
                      settings: _ChatSettings(
                        state: state,
                        onPickWorkspace: () => _pickWorkspace(bloc, chat),
                        onPickModel: () => _pickModel(bloc, state, chat),
                        onOpenContext: () => _openContext(bloc),
                      ),
                      onAttach: _pickFiles,
                      // Новый чат ещё не существует на сервере: окно загрузки
                      // к нему не открыть, поэтому пункт меню скрыт до первой
                      // отправки, как и боковые ветки.
                      onCompanion:
                          bloc.supportsCompanionUpload && !state.unsaved
                          ? () => _openCompanionUpload(bloc)
                          : null,
                      onGuestHandoff:
                          bloc.supportsGuestHandoff && !state.unsaved
                          ? () => _openGuestHandoff(bloc)
                          : null,
                      onRemoveAttachment: (index) =>
                          bloc.add(ChatAttachmentRemoved(index)),
                      onSubmit: (steer) => _submit(bloc, steer: steer),
                      onStop: () => bloc.add(const ChatStopped()),
                      onPause: () => bloc.add(const ChatPauseRequested()),
                      onInputFocus: _onComposerFocus,
                      onSearchMentions: _mentionProjectId == null
                          ? null
                          : _searchMentions,
                      keybindings: _keybindings,
                    ),
                  ),
                ),
              );
        // Перетаскивание есть только на десктопе (desktop_drop на мобильных не работает): там остаётся кнопка.
        // Передача чата живёт в списке экранов, а он открывается этой кнопкой.
        // Соседей может не быть: обычный сценарий — передать чат экрану, где он
        // ещё не открыт, и без кнопки действие было бы недоступно.
        final showPresence =
            state.otherSessions.isNotEmpty ||
            controlLabel != null ||
            bloc.supportsHandoff;
        final content = Stack(
          children: [
            Column(
              children: [
                _Header(
                  title: chat.title.isEmpty ? l10n.chatsNew : chat.title,
                  leading: widget.leading,
                  trailing:
                      widget.recentChatsBuilder == null &&
                          !showPresence &&
                          !sideChatsVisible
                      ? null
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.recentChatsBuilder
                                case final recentChatsBuilder?) ...[
                              recentChatsBuilder(context),
                              const SizedBox(width: AppSpacing.xs),
                            ],
                            if (sideChatsVisible) ...[
                              SideChatsMenu(
                                chats: state.sideChats,
                                onOpen: _openSideChat,
                                onDelete: _deleteSideChatFromMenu,
                              ),
                              const SizedBox(width: AppSpacing.xs),
                            ],
                            if (showPresence) ...[
                              if (controlLabel != null) ...[
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: controlChipMaxWidth,
                                  ),
                                  child: MetaChip(
                                    label: controlChipIconOnly
                                        ? null
                                        : controlLabel,
                                    icon: Icons.pan_tool_outlined,
                                    tone: AppTone.info,
                                    tooltip: controlSession == null
                                        ? l10n.chatPresenceControlHint
                                        : '$controlLabel\n'
                                              '${l10n.chatPresenceControlHint}',
                                  ),
                                ),
                                const SizedBox(width: AppSpacing.xs),
                              ],
                              // Кнопка присутствия нужна и без соседних экранов:
                              // через неё отпускают ручной выбор основного
                              // устройства и передают чат на другой экран.
                              ClientPresenceIconButton(
                                sessions: state.clientSessions,
                                changes: bloc.stream
                                    .map((state) => state.clientSessions)
                                    .distinct(),
                                badgeCount: state.otherSessions.length,
                                chatTitles: state.chatId == null
                                    ? const {}
                                    : {
                                        state.chatId!:
                                            state.chat?.title.isNotEmpty ??
                                                false
                                            ? state.chat!.title
                                            : l10n.chatsNew,
                                      },
                                onCloseSession: bloc.disconnectClientSession,
                                onLoadDevices: deviceActions
                                    ? bloc.loadClientDevices
                                    : null,
                                onRenameDevice: deviceActions
                                    ? bloc.renameClientDevice
                                    : null,
                                onDisconnectDevice: deviceActions
                                    ? bloc.disconnectClientDevice
                                    : null,
                                onTakeControl: controlActions
                                    ? bloc.takeControl
                                    : null,
                                onReleaseControl: controlActions
                                    ? bloc.releaseControl
                                    : null,
                                onHandoff:
                                    bloc.supportsHandoff &&
                                        state.chatId != null &&
                                        // Новый чат ещё не существует на
                                        // сервере: передавать нечего.
                                        !state.unsaved &&
                                        !state.readOnly
                                    ? bloc.handoffTo
                                    : null,
                                handoffChatId: state.chatId,
                                handoffEvents: bloc.handoffEvents,
                                workspaceHandoffSupported:
                                    bloc.supportsWorkspaceHandoff,
                              ),
                            ],
                          ],
                        ),
                ),
                if (chat.isSideChat)
                  AppBanner(
                    tone: AppTone.info,
                    icon: Icons.alt_route,
                    message: l10n.chatSideChatBanner,
                    action: chat.parentChatId == null
                        ? null
                        : TextButton(
                            onPressed: () => _openOriginalChat(chat),
                            child: Text(l10n.chatSideChatOpenOriginal),
                          ),
                  ),
                if (state.handedOffTo case final deviceName?)
                  AppBanner(
                    tone: AppTone.info,
                    icon: Icons.swap_horiz,
                    message: l10n.chatHandedOffTo(
                      deviceName.isEmpty ? unknownDevice : deviceName,
                    ),
                    // Вернуть управление можно только зная id передачи: у
                    // снимка старого сервера его нет.
                    action: state.handedOffHandoffId == null
                        ? null
                        : TextButton(
                            onPressed: () => unawaited(_returnHandoff(bloc)),
                            child: Text(l10n.chatHandedOffTakeBack),
                          ),
                  ),
                if (state.following)
                  AppBanner(
                    tone: AppTone.info,
                    icon: Icons.visibility_outlined,
                    message: l10n.chatFollowingOn(switch (state.followSource) {
                      final source? when source.deviceName.isNotEmpty =>
                        source.deviceName,
                      final source? when source.label.isNotEmpty =>
                        source.label,
                      _ => unknownDevice,
                    }),
                    action: TextButton(
                      onPressed: () => unawaited(_stopFollowing(bloc)),
                      child: Text(l10n.chatFollowingStop),
                    ),
                  ),
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(
                        child: state.loading
                            ? const Center(child: CircularProgressIndicator())
                            : ChatTimeline(
                                state: state,
                                stream: bloc.chatStream,
                                // Явный маршрут важнее непрочитанного: поиск
                                // ведёт к конкретному сообщению.
                                jumpToMessageId: widget.jumpToMessageId,
                                unreadMessageId: state.firstUnreadMessageId,
                                onReadUpTo: (seq) =>
                                    bloc.add(ChatReadRequested(seq)),
                                onAnchorChanged: bloc.rememberAnchor,
                                terminalFor: bloc.terminalFor,
                                editingMessageId: _editingId,
                                editDraftTexts: _editDraftTexts(state.chatId),
                                messageEditor: _editingId == null
                                    ? null
                                    : _MessageEditComposer(
                                        state: state,
                                        controller: _editController,
                                        attachments: _editAttachments,
                                        dragging:
                                            _dragging && _editingId != null,
                                        submitting: _editPending,
                                        onAttach: _pickEditFiles,
                                        onRemoveAttachment:
                                            _removeEditAttachment,
                                        onSubmit: () => _submitEdit(bloc),
                                        onPark: _onParkRequested,
                                        onPickWorkspace: () =>
                                            _pickWorkspace(bloc, chat),
                                        onPolicySelected: (mode) =>
                                            bloc.add(ChatPolicyChanged(mode)),
                                        onPickModel: () =>
                                            _pickModel(bloc, state, chat),
                                        onOpenContext: () => _openContext(bloc),
                                        onSearchMentions:
                                            _mentionProjectId == null
                                            ? null
                                            : _searchMentions,
                                        keybindings: _keybindings,
                                      ),
                                onEditMessage: readOnly ? null : _startEdit,
                                onRegenerate: readOnly
                                    ? null
                                    : () => bloc.add(
                                        const ChatRegenerateRequested(),
                                      ),
                                onForkMessage: readOnly
                                    ? null
                                    : (message) => unawaited(
                                        _forkAt(
                                          bloc,
                                          message,
                                          l10n.chatForkTitle(forkTitle),
                                        ),
                                      ),
                                onSideChatMessage:
                                    readOnly || !bloc.supportsSideChats
                                    ? null
                                    : (message) => _sideChatAt(
                                        bloc,
                                        message,
                                        l10n.chatSideChatTitle(forkTitle),
                                      ),
                              ),
                      ),
                      if (empty)
                        Positioned.fill(
                          child: Center(
                            // Боковые отступы берутся у колонки, как у нижнего композера: иначе прокрутка
                            // добавляла бы второй отступ, и композер в пустом чате был бы заметно уже.
                            child: SingleChildScrollView(
                              padding: const EdgeInsets.symmetric(
                                vertical: AppSpacing.lg,
                              ),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  ChatColumn.fixed(
                                    context,
                                    ChatWelcome(
                                      hostLabel: hostLabelOf(
                                        state.hosts,
                                        chat.hostId,
                                        l10n,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: AppSpacing.xl),
                                  composer,
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                ChatAttentionDock(
                  state: state,
                  stream: bloc.chatStream,
                  runtime: bloc.modelRuntime,
                ),
                if (!empty) composer,
              ],
            ),
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_dragging,
                child: AnimatedOpacity(
                  opacity: _dragging ? 1 : 0,
                  duration: AppDurations.fast,
                  child: ChatDropOverlay(label: l10n.composerDropHint),
                ),
              ),
            ),
          ],
        );
        if (!AppPlatform.current.supportsFileDrop) {
          return KeyedSubtree(key: const ValueKey('body'), child: content);
        }
        return DropTarget(
          key: const ValueKey('body'),
          onDragEntered: (_) => setState(() => _dragging = true),
          onDragExited: (_) => setState(() => _dragging = false),
          onDragDone: _onDragDone,
          child: content,
        );
      },
    );
  }

  /// Черновик и правка реагируют на состояние блока. [context] нужен, чтобы не трогать поле,
  /// если слушатель уже отсоединён.
  void _onBlocState(BuildContext context, ChatState state) {
    if (!context.mounted) return;
    final scope = _mentionScopeOf(state);
    if (scope != _mentionScopeKey) {
      _mentionScopeKey = scope;
      _mentionProjectKey = null;
      _mentionProjectId = state.project?.id;
      if (_mentionProjectId == null) {
        unawaited(_resolveMentionProjectForState(state));
      }
    }
    _applyDraft(state);
    _syncEdit(state);
    _dropOrphanEdits(state);
  }

  void _applyDraft(ChatState state) {
    if (state.draftId != _draftId) {
      _draftId = state.draftId;
      _draftRemoteId = state.draftRemoteId;
      _composer.resetDraft(state.draft, state.mentions);
      return;
    }
    if (state.draftRemoteId == _draftRemoteId) return;
    _draftRemoteId = state.draftRemoteId;
    _composer.applyRemoteDraft(state.draft);
  }

  /// Сворачивает правку, когда сменился чат, сообщение исчезло или начался другой ход.
  /// Свой ход правку не прячет, пока диалог отката открыт. Исчезнувшее сообщение
  /// забывает черновик: история уже переписана или сообщения больше нет.
  void _syncEdit(ChatState state) {
    if (_editingId == null) return;
    if (state.chatId != _editingChatId) {
      _parkEdit();
      return;
    }
    if (state.loading) return;
    final gone = !state.messages.any((message) => message.id == _editingId);
    if (gone) {
      _discardEdit();
      return;
    }
    if (state.isRunning && !_editPending) _parkEdit();
  }

  /// Фокус в нижнем поле: пользователь вернулся к новому сообщению, правка сворачивается.
  void _onComposerFocus(bool focused) {
    if (focused && _editingId != null && !_editPending) _parkEdit();
  }

  /// Escape и другие жесты сворачивания. Пока открыт откат файлов, поле остаётся.
  void _onParkRequested() {
    if (_editPending) return;
    _parkEdit();
  }

  void _onEditText() => _rememberEdit();

  void _startEdit(ChatMessage message) {
    if (_editPending || message.role != MessageRole.user) return;
    if (_editingId == message.id) return;
    if (_editingId != null) _parkEdit(notify: false);
    final chatId = context.read<ChatBloc>().state.chatId;
    if (chatId == null) return;
    final saved = _editOf(chatId, message.id);
    final text = saved?.text ?? message.text;
    final attachments = saved == null
        ? [...message.attachments]
        : [...saved.attachments];
    final mentions = saved == null
        ? [...message.mentions]
        : [...saved.mentions];
    // Подстановка текста не должна записаться как новая правка поверх уже сохранённой.
    _editController.removeListener(_onEditText);
    _editController.resetDraft(text, mentions);
    _editController.addListener(_onEditText);
    setState(() {
      _editingId = message.id;
      _editingChatId = chatId;
      _editingSource = message;
      _editAttachments = attachments;
      _editMentions = mentions;
    });
  }

  /// Прячет композер правки и оставляет текст. Пузырь показывает этот текст и остаётся окрашенным.
  /// [notify] выключен, когда следом сразу открывается другая правка: промежуточный кадр не нужен.
  void _parkEdit({bool notify = true}) {
    if (_editingId == null) return;
    _rememberEdit();
    if (notify && mounted) {
      setState(() {
        _editingId = null;
        _editingChatId = null;
        _editingSource = null;
      });
      return;
    }
    _editingId = null;
    _editingChatId = null;
    _editingSource = null;
  }

  /// Сообщение исчезло: черновик больше не к чему приложить.
  void _discardEdit() {
    final chatId = _editingChatId;
    final id = _editingId;
    if (chatId != null && id != null) _forgetEdit(chatId, id);
    if (!mounted) {
      _editingId = null;
      _editingChatId = null;
      _editingSource = null;
      _editPending = false;
      return;
    }
    setState(() {
      _editingId = null;
      _editingChatId = null;
      _editingSource = null;
      _editPending = false;
    });
  }

  /// Пишет поле в черновик правки. Совпадение с исходным сообщением черновик убирает:
  /// помечать пузырь нечем. Пустой текст остаётся — пользователь мог стереть сообщение и уйти.
  void _rememberEdit() {
    final id = _editingId;
    final chatId = _editingChatId;
    final source = _editingSource;
    if (id == null || chatId == null || source == null) return;
    _editMentions = _editController.mentions;
    final draft = ChatDraft(
      text: _editController.text,
      attachments: _editAttachments,
      mentions: _editMentions,
    );
    if (_sameEdit(source, draft)) {
      _forgetEdit(chatId, id);
      return;
    }
    _putEdit(chatId, id, draft);
  }

  /// Правки сообщений, которых в ленте уже нет, не показываются и не должны оставаться в базе.
  void _dropOrphanEdits(ChatState state) {
    final chatId = state.chatId;
    if (chatId == null || state.loading) return;
    if (_editingChatId != null && _editingChatId != chatId) return;
    final live = <String>{for (final message in state.messages) message.id};
    final keep = _editingId;
    for (final id in _edits(chatId).keys.toList()) {
      if (id == keep || live.contains(id)) continue;
      _forgetEdit(chatId, id);
    }
  }

  void _removeEditAttachment(int index) {
    if (index < 0 || index >= _editAttachments.length) return;
    setState(() {
      _editAttachments = [..._editAttachments]..removeAt(index);
    });
    _rememberEdit();
  }

  void _submitEdit(ChatBloc bloc) {
    if (_editPending) return;
    final id = _editingId;
    if (id == null || bloc.state.loading) return;
    final text = _editController.text;
    final attachments = [..._editAttachments];
    if (text.trim().isEmpty && attachments.isEmpty) return;
    if (!_attachmentsReady(bloc, attachments)) return;
    final chatId = _editingChatId;
    setState(() => _editPending = true);
    bloc.add(
      ChatMessageEdited(
        id,
        text,
        attachments: attachments,
        mentions: _editController.mentions,
        onDone: (accepted) =>
            _finishEdit(accepted: accepted, chatId: chatId, messageId: id),
      ),
    );
  }

  /// Успешная отправка забывает черновик, даже если чат уже сменили и поле свернули.
  /// Отказ от отката файлов оставляет и поле, и текст.
  void _finishEdit({
    required bool accepted,
    required String? chatId,
    required String messageId,
  }) {
    if (accepted && chatId != null) _forgetEdit(chatId, messageId);
    if (!mounted) return;
    if (!accepted) {
      setState(() => _editPending = false);
      return;
    }
    setState(() {
      if (_editingId == messageId) {
        _editingId = null;
        _editingChatId = null;
        _editingSource = null;
      }
      _editPending = false;
    });
  }

  /// Текст неотправленных правок. Пустая строка остаётся в карте: пузырь показывает её, а не исходный текст.
  Map<String, String> _editDraftTexts(String? chatId) {
    if (chatId == null) return const {};
    final edits = _edits(chatId);
    if (edits.isEmpty) return const {};
    return {for (final entry in edits.entries) entry.key: entry.value.text};
  }

  Map<String, ChatDraft> _edits(String chatId) =>
      widget.drafts?.editsOf(chatId) ?? _memoryEdits[chatId] ?? const {};

  ChatDraft? _editOf(String chatId, String messageId) =>
      _edits(chatId)[messageId];

  void _putEdit(String chatId, String messageId, ChatDraft draft) {
    final store = widget.drafts;
    if (store != null) {
      store.updateEdit(chatId, messageId, draft);
      return;
    }
    final next = Map<String, ChatDraft>.of(_memoryEdits[chatId] ?? const {});
    next[messageId] = draft;
    _memoryEdits[chatId] = next;
  }

  void _forgetEdit(String chatId, String messageId) {
    final store = widget.drafts;
    if (store != null) {
      store.removeEdit(chatId, messageId);
      return;
    }
    final current = _memoryEdits[chatId];
    if (current == null || !current.containsKey(messageId)) return;
    _memoryEdits[chatId] = Map<String, ChatDraft>.of(current)
      ..remove(messageId);
  }

  void _onDragDone(DropDoneDetails details) {
    final intoEdit = _editingId != null;
    setState(() => _dragging = false);
    unawaited(_addFiles(details.files, intoEdit: intoEdit));
  }

  Future<void> _pickFiles() => _pickInto(intoEdit: false);

  /// Открывает QR-окно для контекста с телефона.
  ///
  /// Список чатов берётся из уже загруженного списка: диалог не читает историю
  /// и не даёт телефону угадать чужой чат. Ссылка строится на клиенте и
  /// указывает на тот же агент. Если телефон не может открыть этот адрес
  /// (loopback без туннеля), диалог всё равно показывает URL — это объясняет,
  /// что именно нужно сделать.
  ///
  /// Сервер открывает deposit только для основных чатов. Боковая ветка и
  /// скрытый субагент сохраняют прежний режим одного черновика: иначе создание
  /// окна падало бы на проверке `companion_target_not_main`.
  Future<void> _openCompanionUpload(ChatBloc bloc) async {
    final l10n = AppLocalizations.of(context);
    final currentChatId = bloc.state.chatId;
    if (currentChatId == null) {
      AppSnackBar.show(context, l10n.companionUnsupported);
      return;
    }
    final current = bloc.state.chat;
    final deposit = current != null && current.kind == ChatKind.main;
    final listState = context.read<ChatListCubit>().state;
    // Чат, которым управляет другой экран, сервер отклонит проверкой
    // владельца: один такой id не должен ломать создание всего окна.
    bool available(Chat chat) {
      final owner = listState.handoffOwnerOf(chat.id);
      return owner == null || owner.ownedByCurrent;
    }

    final targets = <CompanionUploadChat>[
      CompanionUploadChat(
        id: currentChatId,
        title: current == null || current.title.isEmpty
            ? l10n.chatsNew
            : current.title,
      ),
      if (deposit)
        // Сервер принимает не больше 20 целей: список на экране не должен
        // позволять выбрать то, что всё равно получит отказ.
        for (final chat
            in listState.chats
                .where(
                  (chat) =>
                      chat.id != currentChatId &&
                      chat.kind == ChatKind.main &&
                      available(chat),
                )
                .take(19))
          CompanionUploadChat(
            id: chat.id,
            title: chat.title.isEmpty ? l10n.chatsNew : chat.title,
          ),
    ];
    await showDialog<void>(
      context: context,
      builder: (_) => CompanionUploadDialog(
        currentChatId: currentChatId,
        targets: targets,
        deposit: deposit,
        create: (chatIds) => bloc.createCompanionGrant(
          chatIds: deposit ? chatIds : null,
          deposit: deposit,
        ),
        revoke: bloc.revokeCompanionGrant,
        closedGrants: bloc.closedCompanionGrants,
        receivedUploads: bloc.companionUploads,
      ),
    );
  }

  /// Открывает QR для показа чата на неавторизованном устройстве.
  ///
  /// Диалог сам создаёт ссылку для выбранной области доступа и отзывает
  /// неподтверждённую при закрытии. Подтверждённый доступ живёт до истечения
  /// срока или явного закрытия: пользователь может закрыть диалог, оставив
  /// телевизор показывать чат.
  Future<void> _openGuestHandoff(ChatBloc bloc) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => GuestHandoffDialog(
        create: bloc.createGuestHandoff,
        confirm: bloc.confirmGuestHandoff,
        revoke: bloc.revokeGuestHandoff,
        updates: bloc.guestHandoffUpdates,
      ),
    );
  }

  Future<void> _pickEditFiles() => _pickInto(intoEdit: true);

  Future<void> _pickInto({required bool intoEdit}) async {
    final files = await openFiles();
    await _addFiles(files, intoEdit: intoEdit);
  }

  /// Читает файлы и добавляет их в черновик или в открытую правку. Текст уходит в сообщение,
  /// бинарные файлы — модели отдельной частью. Путь на диске в вложение не попадает.
  /// Отказы показываются сообщением.
  Future<void> _addFiles(List<XFile> files, {required bool intoEdit}) async {
    final bloc = context.read<ChatBloc>();
    final l10n = AppLocalizations.of(context);
    final limits = bloc.state.limits;
    final cacheDir = AppPlatform.current.isMobile
        ? (await getTemporaryDirectory()).path
        : null;
    final existing = intoEdit
        ? _editAttachments.length
        : bloc.state.attachments.length;
    var room = limits.attachmentsPerMessage - existing;
    final items = <AttachmentRef>[];
    final refused = <String>[];
    for (final file in files) {
      if (room <= 0) {
        refused.add(l10n.attachLimitReached(limits.attachmentsPerMessage));
        break;
      }
      final name = file.name;
      final AttachmentLoadResult result;
      if (kIsWeb) {
        final bytes = await file.readAsBytes();
        result = bytes.length > limits.attachmentMaxBytes
            ? const AttachmentLoadResult.failed(AttachmentProblem.tooLarge)
            : classifyAttachmentBytes(name, bytes);
      } else {
        result = await loadAttachment(
          file.path,
          maxBytes: limits.attachmentMaxBytes,
          removeAfterReadUnder: cacheDir,
        );
      }
      final ref = result.ref;
      if (ref == null) {
        refused.add(_problemText(l10n, name, result.problem!, limits));
        continue;
      }
      final mime = ref.mimeType;
      if (!_modelAccepts(bloc, mime)) {
        refused.add(l10n.attachModelNoFile(name, mime!));
        continue;
      }
      items.add(ref);
      room--;
    }
    // Чат могли закрыть, пока читались файлы: тогда блок уже не принимает события.
    if (!mounted) return;
    if (items.isNotEmpty) {
      if (intoEdit && _editingId != null) {
        setState(() => _editAttachments = [..._editAttachments, ...items]);
        _rememberEdit();
      } else {
        bloc.add(ChatAttachmentsAdded(items));
      }
    }
    if (refused.isNotEmpty) AppSnackBar.show(context, refused.join('\n'));
  }

  String _problemText(
    AppLocalizations l10n,
    String name,
    AttachmentProblem problem,
    AppLimits limits,
  ) => switch (problem) {
    AttachmentProblem.tooLarge => l10n.attachTooLarge(
      name,
      limits.attachmentMaxBytes,
    ),
    AttachmentProblem.unreadable => l10n.attachUnreadable(name),
    AttachmentProblem.unsupportedType => l10n.attachUnsupportedType(name),
  };

  /// Бинарный файл (mime задан) принимает только модель с нужной модальностью; текст принимает любая.
  bool _modelAccepts(ChatBloc bloc, String? mime) {
    if (mime == null) return true;
    final state = bloc.state;
    // В режиме «Auto» фактическая модель ещё не выбрана: проверяем все
    // настроенные кандидаты, иначе вложение блокировалось бы по модели
    // по умолчанию, даже когда автоматика выбрала бы другую.
    if (state.isAutoModel) return bloc.autoModelAcceptsFile(mime);
    final model = state.effectiveModelId;
    return model != null && state.catalog.acceptsFile(model, mime);
  }

  /// Перед отправкой: файлы без содержимого (после перезапуска) надо прикрепить заново,
  /// бинарные файлы — только моделью, которая их принимает.
  bool _attachmentsReady(ChatBloc bloc, List<AttachmentRef> attachments) {
    final l10n = AppLocalizations.of(context);
    for (final attachment in attachments) {
      if (!attachment.hasContent) {
        AppSnackBar.show(context, l10n.attachNeedReattach(attachment.name));
        return false;
      }
      final mime = attachment.mimeType;
      if (!_modelAccepts(bloc, mime)) {
        AppSnackBar.show(
          context,
          l10n.attachModelNoFile(attachment.name, mime!),
        );
        return false;
      }
    }
    return true;
  }

  /// Форк от выбранного ответа. Задачи выше линии можно перенести: без вопроса
  /// форк молча терял бы напоминания, поставленные в этой ветке.
  Future<void> _forkAt(ChatBloc bloc, ChatMessage message, String title) async {
    // Считаем только задачи выше линии форка: ниже линии они не переносятся.
    final pending = await bloc.pendingScheduledTasks(
      untilMessageId: message.id,
    );
    if (!mounted) return;
    var copyPendingTasks = false;
    if (pending == null) {
      // Проверить не удалось: переносим, чтобы не потерять напоминания молча.
      copyPendingTasks = true;
    } else if (pending > 0) {
      final choice = await askForkTasksChoice(context, pending);
      if (choice == null) return;
      // Пока диалог был открыт, экран могли закрыть: блок уже закрыт.
      if (!mounted) return;
      copyPendingTasks = choice;
    }
    bloc.add(
      ChatForkRequested(
        message.id,
        title: title,
        copyPendingTasks: copyPendingTasks,
      ),
    );
  }

  /// Открывает боковую ветку от сообщения. История до этого места копируется
  /// на сервере, основной чат не меняется; новый экран открывается поверх.
  void _sideChatAt(ChatBloc bloc, ChatMessage message, String title) {
    bloc.add(ChatSideChatRequested(message.id, title: title));
  }

  /// Открывает выбранную боковую ветку.
  ///
  /// Ветки не попадают в общий список, поэтому меню в шапке — единственный
  /// путь к ним из исходного чата.
  void _openSideChat(Chat chat) => openChat(context, chat.id);

  /// Запускает удаление из меню: подтверждение и ошибка живут в
  /// [_deleteSideChat].
  void _deleteSideChatFromMenu(Chat chat) => unawaited(_deleteSideChat(chat));

  /// Удаляет ветку после подтверждения.
  ///
  /// Ветки не попадают в список чатов, поэтому это единственный способ убрать
  /// ненужную, не удаляя исходный чат. После успеха список в шапке обновляется
  /// сразу: строка не должна предлагать переход в удалённый чат.
  Future<void> _deleteSideChat(Chat chat) async {
    final l10n = AppLocalizations.of(context);
    final confirmed = await ConfirmDialog.confirm(
      context,
      title: l10n.commonDelete,
      message: l10n.chatsDeleteConfirm,
      cancelLabel: l10n.commonCancel,
      confirmLabel: l10n.commonDelete,
      destructive: true,
    );
    if (!confirmed || !mounted) return;
    try {
      await context.read<ChatListCubit>().delete(chat.id);
      if (!mounted) return;
      context.read<ChatBloc>().sideChatDeleted(chat.id);
      context.read<WorkspaceChatsCubit>().closeChat(chat.id);
    } on Object catch (error, stack) {
      AppLog.root.warning('cannot delete side chat ${chat.id}', error, stack);
      if (mounted) {
        AppSnackBar.show(context, l10n.chatSideChatDeleteFailed);
      }
    }
  }

  /// Возвращает к исходному чату на месте ответвления.
  ///
  /// Ветку, открытую поверх исходного чата, достаточно закрыть: исходный экран
  /// остался на том же сообщении. Если под веткой исходного нет (её открыли из
  /// списка), открываем чат по id и просим ленту перейти к сообщению.
  void _openOriginalChat(Chat chat) {
    final parentId = chat.parentChatId;
    if (parentId == null) return;
    if (context.router.canPop(ignoreParentRoutes: true)) {
      context.router.pop();
      return;
    }
    openChat(context, parentId, messageId: chat.originMessageId);
  }

  /// Возвращает управление переданным чатом на этот экран.
  ///
  /// Отдельного диалога подтверждения нет: действие снимает чужое владение,
  /// а не меняет содержимое чата, и его можно повторить.
  Future<void> _returnHandoff(ChatBloc bloc) async {
    final released = await bloc.releaseHandoff();
    if (!mounted || released) return;
    AppSnackBar.show(
      context,
      AppLocalizations.of(context).chatHandedOffTakeBackFailed,
    );
  }

  /// Выключает режим слежения и возвращает ввод на этот экран.
  ///
  /// Слежение не забирает управление у источника, поэтому подтверждение не
  /// нужно: это выход из наблюдения, а не передача чата.
  Future<void> _stopFollowing(ChatBloc bloc) async {
    final stopped = await bloc.stopFollowing();
    if (!mounted || stopped) return;
    AppSnackBar.show(
      context,
      AppLocalizations.of(context).chatFollowingStopFailed,
    );
  }

  void _submit(ChatBloc bloc, {required bool steer}) {
    // Пока чат загружается, сообщение ушло бы в чат, который ещё не открыт: текст остаётся в поле.
    if (bloc.state.loading) return;
    final text = _composer.text;
    final attachments = bloc.state.attachments;
    if (text.trim().isEmpty && attachments.isEmpty) return;
    if (!_attachmentsReady(bloc, attachments)) return;
    bloc.add(
      ChatSubmitted(
        text,
        attachments: attachments,
        mentions: _composer.mentions,
        kind: steer ? QueuedPromptKind.steer : QueuedPromptKind.queue,
        // Идентификатор создаётся один раз на действие. Повторная доставка
        // того же события не создаст второе сообщение после потерянного ответа.
        clientMessageId: const Uuid().v4(),
      ),
    );
    // Очистка поля попадает в блок через слушатель и обнуляет черновик этого чата.
    _composer.resetDraft('', const []);
  }

  /// Поиск файлов для `@`-подсказок. Работает только по проекту: новый чат
  /// сначала ищет существующий проект по паре «хост + папка». Если проекта нет,
  /// список не открывается — сканирование workspace в этот момент недоступно.
  static String _mentionScopeOf(ChatState state) =>
      '${state.chatId}\u0000${state.chat?.hostId ?? ''}\u0000'
      '${state.chat?.workspace ?? ''}\u0000${state.project?.id ?? ''}';

  Future<List<WorkspaceEntry>> _searchMentions(String query) async {
    final projectId = _mentionProjectId;
    if (projectId == null) return const [];
    final api = ProfileScope.maybeOf(context)?.chatApi ?? getIt<ChatApi>();
    return api.projects.searchMentions(projectId, query);
  }

  /// Ищет существующий проект для незаписанного чата. Если проекта нет,
  /// `_mentionProjectId` остаётся null и подсказки не открываются: сканировать
  /// workspace в этот момент не по чему.
  Future<void> _resolveMentionProjectForState(ChatState state) async {
    final project = state.project;
    if (project != null) {
      if (mounted) setState(() => _mentionProjectId = project.id);
      return;
    }
    final chat = state.chat;
    if (chat == null || !state.unsaved) {
      if (mounted) setState(() => _mentionProjectId = null);
      return;
    }
    Host? host;
    for (final item in state.hosts) {
      if (item.id == chat.hostId) {
        host = item;
        break;
      }
    }
    if (host == null) return;
    final workspace = explicitProjectWorkspace(host, chat.workspace);
    if (workspace == null) return;
    final key = '${chat.hostId}\u0000$workspace';
    if (_mentionProjectKey == key) return;
    _mentionProjectKey = key;
    final api = ProfileScope.maybeOf(context)?.chatApi ?? getIt<ChatApi>();
    final projectFound = await api.projects
        .find(hostId: chat.hostId, workspace: workspace)
        .catchError((Object _) => null);
    if (!mounted || _mentionScopeKey != _mentionScopeOf(state)) return;
    setState(() => _mentionProjectId = projectFound?.id);
  }

  Future<void> _pickWorkspace(ChatBloc bloc, Chat chat) async {
    final host = bloc.state.hosts
        .where((item) => item.id == chat.hostId)
        .firstOrNull;
    if (host == null) {
      // Без объекта Host нельзя ни назвать диалог, ни выбрать ОС: сообщаем,
      // что список хостов устарел, вместо молчаливого нажатия без эффекта.
      AppSnackBar.show(
        context,
        AppLocalizations.of(context).chatWorkspaceHostMissing,
      );
      return;
    }
    final hostsApi =
        ProfileScope.maybeOf(context)?.hostsApi ?? getIt<HostsApi>();
    final picked = await showHostDirectoryPicker(
      context,
      host: host,
      hostsApi: hostsApi,
      initialPath: chat.workspace,
      allowClear: chat.workspace != null,
    );
    if (picked == null || !mounted) return;
    final trimmed = picked.path?.trim();
    final next = trimmed == null || trimmed.isEmpty ? null : trimmed;
    if (next == chat.workspace) return;
    bloc.add(ChatWorkspaceChanged(next));
  }

  Future<void> _openContext(ChatBloc bloc) => showDialog<void>(
    context: context,
    builder: (_) => BlocProvider.value(
      value: bloc,
      child: BlocBuilder<ChatBloc, ChatState>(
        builder: (dialogContext, state) => ChatContextDialog(
          used: state.promptTokens,
          usedEstimated: state.promptTokensEstimated,
          contextWindowKnown: state.contextWindowKnown,
          limit: state.contextLimit ?? ContextCompactor.defaultContextLength,
          running: state.isRunning,
          breakdown: state.contextBreakdown,
          lastRequestCostUsd: state.lastRequestCostUsd,
          dailyCostUsd: state.dailyCostUsd,
          dailyBudgetUsd: state.dailyBudgetUsd,
          compaction: state.compactionInfo,
          onBudgetChanged: (value) => bloc.add(ChatDailyBudgetChanged(value)),
          onCompact: () => bloc.add(const ChatCompactRequested()),
        ),
      ),
    ),
  );

  Future<void> _pickModel(ChatBloc bloc, ChatState state, Chat chat) async {
    final l10n = AppLocalizations.of(context);
    final picked = await showModelPickerDialog(
      context,
      catalog: bloc.modelCatalog,
      runtime: bloc.modelRuntime,
      pinned: state.pinnedModels,
      currentId: state.isAutoModel ? autoModelId : state.effectiveModelId,
      allowAuto: state.isAutoModel || bloc.autoModelAvailable,
      onTogglePin: (id) => bloc.add(ChatModelPinToggled(id)),
    );
    if (picked == null || !mounted) return;
    final auto = isAutoModelId(picked.id);
    ReasoningPreference? reasoning;
    // У «Auto» нет одной модели и одного набора уровней: спрашивать уровень
    // при переключении бессмысленно. Он остаётся прежним, а агент подбирает
    // допустимый уровень под фактически выбранную модель.
    if (!auto) {
      final capability =
          picked.reasoning ??
          bloc.modelCatalog.state.saved[picked.id]?.reasoning;
      if (capability?.supported != false) {
        reasoning = await showReasoningDialog(
          context,
          modelName: picked.name,
          capability: capability,
          initial: state.chatReasoning,
          defaultPreference: state.defaultReasoning,
          allowInherit: true,
        );
        if (!mounted) return;
      }
    }
    final sameModel = picked.id == chat.model;
    final sameReasoning = reasoning == null || reasoning == state.chatReasoning;
    if (sameModel && sameReasoning) return;
    bloc.add(ChatModelChanged(picked, reasoning: reasoning));
    if (sameModel && reasoning != null) {
      AppSnackBar.show(
        context,
        l10n.chatReasoningSwitched(reasoningLabel(l10n, reasoning)),
      );
      return;
    }
    AppSnackBar.show(
      context,
      reasoning == null
          ? l10n.chatModelSwitched(picked.name)
          : l10n.chatModelAndReasoningSwitched(
              picked.name,
              reasoningLabel(l10n, reasoning),
            ),
    );
  }
}

/// Правка совпадает с уже отправленным сообщением: отдельный черновик не нужен.
bool _sameEdit(ChatMessage message, ChatDraft draft) {
  if (draft.text != message.text) return false;
  if (draft.mentions.length != message.mentions.length) return false;
  for (var i = 0; i < draft.mentions.length; i++) {
    if (draft.mentions[i] != message.mentions[i]) return false;
  }
  if (draft.attachments.length != message.attachments.length) return false;
  for (var i = 0; i < draft.attachments.length; i++) {
    final left = draft.attachments[i];
    final right = message.attachments[i];
    if (left.name != right.name ||
        left.mode != right.mode ||
        left.content != right.content ||
        left.mimeType != right.mimeType ||
        left.sizeBytes != right.sizeBytes ||
        left.bytes != right.bytes) {
      return false;
    }
  }
  return true;
}

/// Название модели для чипа; null — модель не выбрана ни в чате, ни в настройках.
String? _modelLabel(String? id, ModelCatalogState catalog) =>
    id == null ? null : catalog.nameOf(id);

/// Правка сообщения не останавливает ход: кнопка стоп в этой карточке не строится.
void _noop() {
  return;
}

/// Строка настроек чата под полем. Одна и та же у нижнего композера и у правки сообщения:
/// модель, хост и папка принадлежат чату, а не одному сообщению, и меняются сразу.
class _ChatSettings extends StatelessWidget {
  const _ChatSettings({
    required this.state,
    required this.onPickWorkspace,
    required this.onPickModel,
    required this.onOpenContext,
  });

  final ChatState state;
  final VoidCallback onPickWorkspace;
  final VoidCallback onPickModel;
  final VoidCallback onOpenContext;

  /// Меняет хост. Если у чата есть рабочая папка, сначала предлагает перенести
  /// её вместе с чатом: обычная смена хоста оставила бы файлы на старой машине.
  Future<void> _changeHost(
    BuildContext context,
    ChatBloc bloc,
    ChatState state,
    String hostId,
  ) async {
    final chat = state.chat;
    if (chat == null || hostId == chat.hostId || state.readOnly) return;
    final target = state.hosts.where((host) => host.id == hostId).firstOrNull;
    if (target == null) return;
    final workspace = chat.workspace?.trim();
    final canHandoff =
        !state.unsaved &&
        workspace != null &&
        workspace.isNotEmpty &&
        bloc.supportsHostHandoff;
    if (!canHandoff) {
      bloc.add(ChatHostChanged(hostId));
      return;
    }
    final l10n = AppLocalizations.of(context);
    final source = state.hosts
        .where((host) => host.id == chat.hostId)
        .firstOrNull;
    final targetName = hostDisplayName(target, l10n);
    final hostsApi =
        ProfileScope.maybeOf(context)?.hostsApi ?? getIt<HostsApi>();
    final result = await showDialog<HostHandoffResult>(
      context: context,
      builder: (_) => HostHandoffDialog(
        sourceHostName: source == null
            ? chat.hostId
            : hostDisplayName(source, l10n),
        targetHost: target,
        hostsApi: hostsApi,
        check: (path) => bloc.previewHostHandoff(hostId, targetWorkspace: path),
        transfer: (path) => bloc.handoffHost(hostId, targetWorkspace: path),
      ),
    );
    if (result == null || !context.mounted) return;
    AppSnackBar.show(context, l10n.hostHandoffDone(targetName));
  }

  @override
  Widget build(BuildContext context) {
    final chat = state.chat;
    if (chat == null) return const SizedBox.shrink();
    final bloc = context.read<ChatBloc>();
    final l10n = AppLocalizations.of(context);
    final fraction = state.promptTokens == null
        ? null
        : state.promptTokens! /
              (state.contextLimit ?? ContextCompactor.defaultContextLength);
    final reasoning = state.effectiveReasoningEffort;
    final reasoningLabelText = reasoning == null
        ? null
        : reasoningLabel(l10n, ReasoningPreference.fromEffort(reasoning));
    return ModelRuntimeBuilder(
      source: bloc.modelRuntime,
      builder: (context, runtime) => ChatMetaBar(
        hosts: state.hosts,
        hostId: chat.hostId,
        onHostSelected: (id) =>
            unawaited(_changeHost(context, bloc, state, id)),
        workspace: chat.workspace,
        onPickWorkspace: onPickWorkspace,
        modelLabel: state.isAutoModel
            ? l10n.chatModelAuto
            : _modelLabel(state.effectiveModelId, state.catalog),
        modelUnavailable: state.modelUnavailable,
        modelProviderUnavailable: state.modelProviderUnavailable,
        modelProviderDisabled: state.modelProviderDisabled,
        // Спиннер только пока название модели неизвестно: сохранённое показываем сразу.
        modelLoading:
            !state.isAutoModel &&
            state.catalog.initialLoading &&
            !state.catalog.knowsName(state.effectiveModelId),
        modelPending: state.modelPending,
        modelRuntime: state.isAutoModel
            ? null
            : runtime.modelOf(state.effectiveModelId),
        reasoningLabel: reasoningLabelText,
        reasoningActive: reasoning != null && reasoning != ReasoningEffort.none,
        onPickModel: onPickModel,
        contextFraction: fraction,
        onOpenContext: onOpenContext,
        running: state.isRunning,
        projectName: state.project?.name,
        onOpenProject: state.project == null
            ? null
            : () => openProject(context, state.project!.id),
      ),
    );
  }
}

/// Композер на месте сообщения пользователя. Настройки те же, что внизу чата;
/// текст и вложения живут только до отправки или отмены и черновик не трогают.
class _MessageEditComposer extends StatelessWidget {
  const _MessageEditComposer({
    required this.state,
    required this.controller,
    required this.attachments,
    required this.dragging,
    required this.submitting,
    required this.onAttach,
    required this.onRemoveAttachment,
    required this.onSubmit,
    required this.onPark,
    required this.onPickWorkspace,
    required this.onPolicySelected,
    required this.onPickModel,
    required this.onOpenContext,
    required this.onSearchMentions,
    this.keybindings,
  });

  final ChatState state;
  final MentionTextController controller;
  final List<AttachmentRef> attachments;
  final bool dragging;
  final bool submitting;
  final VoidCallback onAttach;
  final void Function(int index) onRemoveAttachment;
  final VoidCallback onSubmit;

  /// Сворачивает правку, не отправляя её. Текст остаётся черновиком.
  final VoidCallback onPark;
  final VoidCallback onPickWorkspace;
  final ValueChanged<PolicyMode> onPolicySelected;
  final VoidCallback onPickModel;
  final VoidCallback onOpenContext;
  final Future<List<WorkspaceEntry>> Function(String query)? onSearchMentions;
  final KeybindingService? keybindings;

  @override
  Widget build(BuildContext context) {
    final chat = state.chat;
    if (chat == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onPark},
      child: ChatComposer(
        state: state,
        controller: controller,
        attachments: attachments,
        dragging: dragging,
        embedded: true,
        editing: true,
        submitting: submitting,
        hint: l10n.messageEditHint,
        workspace: chat.workspace,
        policy: chat.policyMode,
        reasoning: state.chatReasoning,
        reasoningOptions: reasoningOptions(
          state.reasoningCapability,
          allowInherit: true,
        ),
        defaultReasoning: state.defaultReasoning,
        settings: _ChatSettings(
          state: state,
          onPickWorkspace: onPickWorkspace,
          onPickModel: onPickModel,
          onOpenContext: onOpenContext,
        ),
        onSearchMentions: onSearchMentions,
        keybindings: keybindings,
        onAttach: onAttach,
        onPickWorkspace: onPickWorkspace,
        onPolicySelected: onPolicySelected,
        onReasoningSelected: (reasoning) =>
            context.read<ChatBloc>().add(ChatReasoningChanged(reasoning)),
        onRemoveAttachment: onRemoveAttachment,
        onSubmit: (_) => onSubmit(),
        // Остановка и пауза в правке не показываются: кнопки есть только у
        // нижнего композера.
        onStop: _noop,
        onPause: _noop,
      ),
    );
  }
}

/// Стабильный каркас окна чата: шапка, лента, док и композер стоят на одних
/// местах во всех состояниях. Меняются только слоты, а не вся колонка.
class _ChatScaffold extends StatelessWidget {
  const _ChatScaffold({
    required this.header,
    required this.body,
    this.composer,
  });

  final Widget header;
  final Widget body;
  final Widget? composer;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      header,
      Expanded(child: body),
      ?composer,
    ],
  );
}

/// Пустой экран нового чата до готовности блока: только заголовок, без спиннера и заглушек.
class _ChatBlankBody extends StatelessWidget {
  const _ChatBlankBody({this.leading});

  final Widget? leading;

  @override
  Widget build(BuildContext context) => _ChatScaffold(
    header: _Header(
      title: AppLocalizations.of(context).chatsNew,
      leading: leading,
    ),
    body: const SizedBox.shrink(),
  );
}

/// Чат удалён, но маршрут ещё не успел закрыться (или экран открыт вне
/// оболочки): показываем понятное состояние вместо пустой загрузки.
class _ChatDeletedBody extends StatelessWidget {
  const _ChatDeletedBody({this.leading});

  final Widget? leading;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return _ChatScaffold(
      header: _Header(title: l10n.chatsDeleted, leading: leading),
      body: AppEmptyState(
        icon: Icons.delete_outline,
        title: l10n.chatsDeleted,
        message: l10n.chatsDeletedHint,
      ),
    );
  }
}

/// Каркас чата до загрузки: шапка-заглушка, спиннер в ленте и скелет композера.
/// Шапка, лента и композер занимают те же места и размеры, что и в готовом чате.
class _ChatLoadingBody extends StatelessWidget {
  const _ChatLoadingBody({this.leading});

  final Widget? leading;

  @override
  Widget build(BuildContext context) => _ChatScaffold(
    header: _Header(title: null, leading: leading),
    body: const Center(child: CircularProgressIndicator()),
    composer: const ComposerSkeleton(),
  );
}

/// Шапка чата: название и, на узком экране, кнопка «назад» слева. Ни одного управляющего элемента:
/// всё, что меняет поведение агента, находится в композере.
/// Без названия (null) показывает заглушку той же высоты, что и текст.
class _Header extends StatelessWidget {
  const _Header({required this.title, this.leading, this.trailing});

  final String? title;
  final Widget? leading;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final title = this.title;
    return ChatColumn.fixed(
      context,
      Padding(
        padding: const EdgeInsets.only(
          top: AppSpacing.md,
          bottom: AppSpacing.sm,
        ),
        child: Row(
          children: [
            ?leading,
            Expanded(
              child: title == null
                  ? _TitlePlaceholder(style: theme.textTheme.titleMedium)
                  : AnimatedSwitcher(
                      duration: AppDurations.fast,
                      child: Text(
                        title,
                        key: ValueKey(title),
                        style: theme.textTheme.titleMedium,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
            ),
            ?trailing,
          ],
        ),
      ),
    );
  }
}

/// Заглушка названия: неразрывный пробел задаёт ту же высоту строки, что и настоящий текст.
/// Название в шапке центрируется (его обёртка AnimatedSwitcher ставит текст по центру), поэтому
/// заглушка тоже по центру: иначе при появлении названия шапка прыгает.
class _TitlePlaceholder extends StatelessWidget {
  const _TitlePlaceholder({required this.style});

  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Center(
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: AppRadius.smAll,
      ),
      child: SizedBox(
        width: 160,
        child: Text('\u00A0', style: style, maxLines: 1),
      ),
    ),
  );
}
