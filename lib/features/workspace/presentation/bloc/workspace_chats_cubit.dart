import 'package:equatable/equatable.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Открытые чаты и активный раздел рабочей области.
///
/// Это не транспорт подписок и не история навигации: пользователь решает,
/// какие чаты держать открытыми, а при handoff этот набор переносится на
/// другой экран. Активный раздел и проект нужны, чтобы вернуть не только ленту,
/// но и место работы.
class WorkspaceChatsState extends Equatable {
  const WorkspaceChatsState({
    this.openChatIds = const [],
    this.openChatTitles = const {},
    this.activeChatId,
    this.activeArea = ClientWorkspaceArea.chats,
    this.activeProjectId,
  });

  /// Открытые чаты, свежие сверху. Активный чат входит в список и обычно
  /// стоит первым.
  final List<String> openChatIds;

  /// Подписи открытых чатов, если сервер успел прислать их в handoff.
  ///
  /// Нужны до того, как целевой экран загрузит список чатов: иначе список
  /// недавних показывал бы «Новый чат» для каждого перенесённого чата. Это
  /// запасной источник: список отдаёт предпочтение свежим названиям из чатов,
  /// чтобы переименование сразу меняло подпись. Кэш остаётся нужен боковым веткам —
  /// их нет в списке.
  final Map<String, String> openChatTitles;

  /// Чат, который пользователь видит сейчас. Null — открыт стартовый экран
  /// или другой раздел.
  final String? activeChatId;

  /// Раздел оболочки, который видит пользователь.
  final ClientWorkspaceArea activeArea;

  /// Проект, открытый в разделе проектов.
  final String? activeProjectId;

  /// Есть ли что показывать в списке недавних чатов.
  ///
  /// Один чат не нужен: он уже на экране, а кнопка только занимала бы место.
  bool get hasMultipleChats => openChatIds.length > 1;

  /// Снимок для handoff и присутствия. Заголовки берутся из уже известных:
  /// сервер всё равно заменит их актуальными названиями.
  ClientWorkspace get workspace => ClientWorkspace(
    chats: [
      for (final id in openChatIds)
        ClientWorkspaceChat(id: id, title: openChatTitles[id] ?? ''),
    ],
    activeChatId: activeChatId,
    activeArea: activeArea,
    activeProjectId: activeProjectId,
  );

  WorkspaceChatsState copyWith({
    List<String>? openChatIds,
    Map<String, String>? openChatTitles,
    String? activeChatId,
    bool clearActiveChat = false,
    ClientWorkspaceArea? activeArea,
    String? activeProjectId,
    bool clearActiveProject = false,
  }) => WorkspaceChatsState(
    openChatIds: openChatIds ?? this.openChatIds,
    openChatTitles: openChatTitles ?? this.openChatTitles,
    activeChatId: clearActiveChat ? null : (activeChatId ?? this.activeChatId),
    activeArea: activeArea ?? this.activeArea,
    activeProjectId: clearActiveProject
        ? null
        : (activeProjectId ?? this.activeProjectId),
  );

  @override
  List<Object?> get props => [
    openChatIds,
    openChatTitles,
    activeChatId,
    activeArea,
    activeProjectId,
  ];
}

/// Управляет набором открытых чатов и активным местом работы.
///
/// Список ограничен: «рабочая область» — это контекст, а не свалка всех чатов,
/// когда-либо открытых за день. Старые записи вытесняются, активный чат
/// остаётся всегда.
class WorkspaceChatsCubit extends Cubit<WorkspaceChatsState> {
  WorkspaceChatsCubit() : super(const WorkspaceChatsState());

  /// Сколько чатов держать открытыми. Ограничение совпадает с серверным:
  /// столько же чатов переносит handoff рабочей области.
  static const maxOpenChats = 12;

  /// Чаты, которые уже были в списке: только их исчезновение означает
  /// удаление. Чат, которого список ещё не видел, не трогаем — его мог только
  /// что восстановить handoff, а снимок списка ещё не догнал сервер.
  Set<String> _knownChatIds = const {};

  /// Запоминает, куда пользователь перешёл.
  ///
  /// Вызывается из presence-lifecycle на каждое изменение маршрута. Активный
  /// чат поднимается в начало: список отсортирован по последнему посещению.
  /// При переполнении вытесняется самый давно просмотренный, то есть
  /// последний элемент.
  void observeNavigation({
    String? activeChatId,
    required ClientWorkspaceArea activeArea,
    String? activeProjectId,
  }) {
    final open = [...state.openChatIds];
    if (activeChatId != null) {
      open
        ..remove(activeChatId)
        ..insert(0, activeChatId);
      while (open.length > maxOpenChats) {
        open.removeLast();
      }
    }
    final sameChat = state.activeChatId == activeChatId;
    final sameArea = state.activeArea == activeArea;
    final sameProject = state.activeProjectId == activeProjectId;
    if (sameChat &&
        sameArea &&
        sameProject &&
        _sameOrder(open, state.openChatIds)) {
      return;
    }
    emit(
      WorkspaceChatsState(
        openChatIds: open,
        // Заголовки вытесненных чатов больше не нужны.
        openChatTitles: {
          for (final entry in state.openChatTitles.entries)
            if (open.contains(entry.key)) entry.key: entry.value,
        },
        activeChatId: activeChatId,
        activeArea: activeArea,
        activeProjectId: activeProjectId,
      ),
    );
  }

  /// Запоминает заголовок открытого чата.
  ///
  /// Нужно боковым веткам: они не входят в основной список, поэтому список
  /// недавних не найдёт их подпись в `ChatListCubit`. Заголовок приходит
  /// от открытого экрана чата. Пустой не запоминается — до загрузки лучше
  /// показать «Новый чат», чем пустую вкладку.
  void rememberTitle(String chatId, String title) {
    if (title.isEmpty || state.openChatTitles[chatId] == title) return;
    emit(
      state.copyWith(openChatTitles: {...state.openChatTitles, chatId: title}),
    );
  }

  /// Убирает чат из рабочей области. Маршрут закрывает вызывающая сторона:
  /// кубит не знает про навигацию.
  void closeChat(String chatId) {
    if (!state.openChatIds.contains(chatId)) return;
    final open = [
      for (final id in state.openChatIds)
        if (id != chatId) id,
    ];
    emit(
      state.copyWith(
        openChatIds: open,
        openChatTitles: {
          for (final entry in state.openChatTitles.entries)
            if (entry.key != chatId) entry.key: entry.value,
        },
        clearActiveChat: state.activeChatId == chatId,
      ),
    );
  }

  /// Очищает список недавних чатов.
  ///
  /// Активный раздел и проект остаются: убираются только чаты, а не место
  /// работы. Маршрут на стартовый экран переводит вызывающая сторона.
  void clearAll() {
    if (state.openChatIds.isEmpty) return;
    emit(
      state.copyWith(
        openChatIds: const [],
        openChatTitles: const {},
        clearActiveChat: true,
      ),
    );
  }

  /// Убирает из области чаты, которые исчезли из списка.
  ///
  /// Вызывается по изменениям списка чатов: удалённый на другом экране чат не
  /// должен оставаться фантомной вкладкой и уходить в presence и handoff.
  /// Удаляем только то, что список уже видел раньше: чат, которого он ещё не
  /// успел показать, мог только что прийти с handoff.
  void retainChats(Set<String> knownChatIds) {
    // Пустой список — не загруженный или временно очищенный на обрыве:
    // рабочую область по нему не чистим.
    if (knownChatIds.isEmpty) return;
    final removed = _knownChatIds.difference(knownChatIds);
    _knownChatIds = {...knownChatIds};
    if (removed.isEmpty) return;
    final open = [
      for (final id in state.openChatIds)
        if (!removed.contains(id)) id,
    ];
    if (_sameOrder(open, state.openChatIds)) return;
    emit(
      state.copyWith(
        openChatIds: open,
        openChatTitles: {
          for (final entry in state.openChatTitles.entries)
            if (!removed.contains(entry.key)) entry.key: entry.value,
        },
        clearActiveChat:
            state.activeChatId != null && removed.contains(state.activeChatId),
      ),
    );
  }

  /// Заменяет рабочую область принятой с другого экрана.
  ///
  /// Активный чат ставится первым: если в наборе больше чатов, пользователь
  /// сразу видит, куда его перенесли, а остальные открываются из списка.
  void restore(ClientWorkspace workspace) {
    final open = <String>[];
    final titles = <String, String>{};
    final active = workspace.activeChatId;
    if (active != null && active.isNotEmpty) open.add(active);
    for (final chat in workspace.chats) {
      if (chat.id.isEmpty) continue;
      if (chat.title.isNotEmpty) titles[chat.id] = chat.title;
      if (open.contains(chat.id) || open.length >= maxOpenChats) continue;
      open.add(chat.id);
    }
    titles.removeWhere((id, _) => !open.contains(id));
    emit(
      WorkspaceChatsState(
        openChatIds: open,
        openChatTitles: titles,
        activeChatId: active,
        activeArea: workspace.activeArea ?? ClientWorkspaceArea.chats,
        activeProjectId: workspace.activeProjectId,
      ),
    );
  }

  /// Забывает рабочую область: например, при смене профиля.
  void clear() => emit(const WorkspaceChatsState());

  /// Сравнивает порядок id: список недавних не должен переставляться без
  /// изменения последнего посещения.
  static bool _sameOrder(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var index = 0; index < a.length; index++) {
      if (a[index] != b[index]) return false;
    }
    return true;
  }
}
