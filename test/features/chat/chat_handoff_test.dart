import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_view.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:probably_works/test_support/seeded_chat_bloc.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';

/// Чат 'c' без передачи: базовое состояние для проверки входа в список экранов.
ChatState _openChatState() => ChatState(
  chatId: 'c',
  chat: Chat(
    id: 'c',
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
);

/// Состояние чата 'c', переданного экрану iPhone.
///
/// Поля, не относящиеся к передаче, минимальны: блок не открывает чат, а
/// работает с уже загруженным состоянием.
ChatState _handedOffState() =>
    _openChatState().copyWith(handedOffTo: 'iPhone', handedOffHandoffId: 'h1');

void main() {
  test('taking the chat back releases the handoff', () async {
    final hub = _HandoffHub();
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_handedOffState(), hub: hub);
    addTearDown(bloc.close);

    expect(await bloc.releaseHandoff(), isTrue);

    expect(hub.cancelled, ['h1']);
    expect(hub.refreshes, 1);
    await bloc.stream.firstWhere((state) => !state.handedOff);
    expect(bloc.state.handedOffHandoffId, isNull);
  });

  test('a reconnect re-reads who owns the chat', () async {
    final hub = _HandoffHub();
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_handedOffState(), hub: hub);
    addTearDown(bloc.close);

    // Пока SSE был закрыт, другой экран отпустил управление (или сервер
    // перезапустился и владение потерялось). Без перечитывания источник
    // остался бы только для чтения навсегда.
    hub.reconnect();

    await bloc.stream.firstWhere((state) => !state.handedOff);
    expect(bloc.state.handedOffHandoffId, isNull);
  });

  test('a resumed stream reloads a chat that was not loaded', () async {
    final hub = _HandoffHub();
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_openChatState(), hub: hub);
    addTearDown(bloc.close);

    // Поток продолжился с журнала: загруженный чат догнали бы повторённые
    // события, но этот снимок не успел прийти до обрыва, и без перечитывания
    // экран остался бы пустым.
    hub.resume();
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(hub.chatReads, 1);
  });

  test('an already released handoff still frees the chat', () async {
    final hub = _HandoffHub(
      cancelError: const AgentApiException(
        409,
        'handoff_unavailable',
        'the handoff is no longer active',
      ),
    );
    final bloc = SeededChatBloc(_handedOffState(), hub: hub);
    addTearDown(bloc.close);

    // Записи уже нет: другой экран отпустил управление раньше. Чат свободен,
    // поэтому для пользователя это успех, а не ошибка.
    expect(await bloc.releaseHandoff(), isTrue);

    await bloc.stream.firstWhere((state) => !state.handedOff);
  });

  test('a failed release keeps the chat read-only', () async {
    final hub = _HandoffHub(
      cancelError: const AgentApiException(503, 'unavailable', 'offline'),
    );
    final bloc = SeededChatBloc(_handedOffState(), hub: hub);
    addTearDown(bloc.close);

    expect(await bloc.releaseHandoff(), isFalse);
    expect(bloc.state.handedOff, isTrue);
    expect(hub.refreshes, 0);
  });

  test('handoff carries the position saved on this device', () async {
    final hub = _HandoffHub();
    addTearDown(hub.dispose);
    final settings = MemoryClientSettings({
      '${ClientSettingsKeys.chatAnchorPrefix}c': '12',
    });
    final bloc = SeededChatBloc(_openChatState(), hub: hub, settings: settings);
    addTearDown(bloc.close);

    final problem = await bloc.handoffTo('target', ClientHandoffMode.move);

    expect(problem, isNull);
    // Целевой экран откроет чат там, где пользователь остановился, а не в
    // конце: якорь уходит вместе с запросом.
    expect(hub.requestedAnchor, 12);
  });

  test(
    'a third screen sees the chat read-only without a release action',
    () async {
      final hub = _HandoffHub()
        ..active = [
          ClientHandoffOwnerView(
            handoffId: 'h2',
            chatId: 'c',
            ownerSessionId: 'other',
            ownerDeviceName: 'iPhone',
            mode: ClientHandoffMode.move,
            generation: 1,
            acceptedAt: DateTime(2026),
            ownedByCurrent: false,
          ),
        ];
      addTearDown(hub.dispose);
      final bloc = SeededChatBloc(_openChatState(), hub: hub);
      addTearDown(bloc.close);

      // Экран не участвовал в передаче: писать нельзя, но и снимать чужую
      // передачу сервер не даст, поэтому кнопки возврата нет.
      hub.reconnect();

      final handedOff = await bloc.stream.firstWhere(
        (state) => state.handedOff,
      );
      expect(handedOff.handedOffTo, 'iPhone');
      expect(handedOff.handedOffHandoffId, isNull);
    },
  );

  test('a second handoff drops a stale release action', () async {
    final hub = _HandoffHub()
      ..active = [
        ClientHandoffOwnerView(
          handoffId: 'h2',
          chatId: 'c',
          ownerSessionId: 'other',
          ownerDeviceName: 'Tablet',
          mode: ClientHandoffMode.move,
          generation: 2,
          acceptedAt: DateTime(2026),
          ownedByCurrent: false,
          canRelease: false,
        ),
      ];
    addTearDown(hub.dispose);
    // Состояние пришло из прежней передачи: id возврата в нём ещё есть.
    final bloc = SeededChatBloc(_handedOffState(), hub: hub);
    addTearDown(bloc.close);

    hub.reconnect();
    final state = await bloc.stream.firstWhere(
      (item) => item.handedOffTo == 'Tablet',
    );

    // Экран больше не участник передачи: баннер остаётся, а кнопки возврата
    // нет — иначе она отправляла бы запрос по чужой, уже закрытой записи.
    expect(state.handedOffHandoffId, isNull);
  });

  testWidgets('the screen list stays reachable without other screens', (
    tester,
  ) async {
    // Обычный сценарий передачи: чат открыт только здесь, а уйти он должен на
    // экран, где его ещё нет. Кнопка списка экранов не должна исчезать из-за
    // отсутствия соседей.
    final hub = _HandoffHub();
    addTearDown(hub.dispose);
    final bloc = SeededChatBloc(_openChatState(), hub: hub);
    addTearDown(bloc.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: BlocProvider<ChatBloc>.value(
          value: bloc,
          child: const Scaffold(body: ChatBody()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byIcon(Icons.devices_outlined), findsOneWidget);
  });
}

/// Агент с передачей чата: отдаёт снимок без владельцев и запоминает отмену.
final class _HandoffHub implements ChatReconnectApi, ClientHandoffApi {
  _HandoffHub({this.cancelError});

  /// Ошибка отмены. Null — сервер принимает запрос.
  final AgentApiException? cancelError;

  final cancelled = <String>[];
  var refreshes = 0;

  /// Позиция ленты из последнего запроса передачи.
  int? requestedAnchor;

  /// Владельцы, которые вернёт следующий снимок.
  List<ClientHandoffOwnerView> active = const [];

  final _reconnects = StreamController<void>.broadcast();
  final _resumes = StreamController<void>.broadcast();

  /// Сколько раз блок пытался прочитать снимок чата.
  var chatReads = 0;

  /// Имитирует восстановление SSE: блок обязан перечитать владельца чата.
  void reconnect() => _reconnects.add(null);

  /// Имитирует продолжение потока с журнала без полной сверки.
  void resume() => _resumes.add(null);

  /// Останавливает поток; вызывается из `tearDown` теста.
  Future<void> dispose() async {
    await _reconnects.close();
    await _resumes.close();
  }

  /// Считает чтения чата, но не отдаёт снимок: тест проверяет сам факт
  /// перечитывания после продолжения потока.
  @override
  ChatStore get chatStore => _CountingChatStore(this);

  @override
  bool get supportsHandoff => true;

  @override
  bool get supportsWorkspace => false;

  @override
  Stream<ClientHandoffEvent> get handoffEvents =>
      const Stream<ClientHandoffEvent>.empty();

  @override
  Future<ClientHandoffSnapshot> refreshHandoffs() async {
    refreshes++;
    return ClientHandoffSnapshot(active: active, revision: refreshes);
  }

  @override
  Future<void> cancelHandoff(String handoffId) async {
    if (cancelError case final error?) throw error;
    cancelled.add(handoffId);
  }

  @override
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) async {
    requestedAnchor = anchorSeq;
    final at = DateTime(2026);
    return ClientHandoffRequestView(
      id: 'h1',
      chatId: chatId,
      chatTitle: 'Chat',
      fromSessionId: 'source',
      fromDeviceName: 'Mac',
      toSessionId: targetSessionId,
      mode: mode,
      anchorSeq: anchorSeq,
      createdAt: at,
      expiresAt: at.add(const Duration(minutes: 2)),
    );
  }

  @override
  Future<void> acceptHandoff(String handoffId) =>
      throw UnimplementedError('not used in this test');

  @override
  Future<void> declineHandoff(String handoffId) =>
      throw UnimplementedError('not used in this test');

  @override
  Stream<void> get reconnects => _reconnects.stream;

  @override
  Stream<void> get resumes => _resumes.stream;

  // Остальное ChatApi этому блоку не нужно: чат уже загружен состоянием.
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

/// Считает чтения чата и сразу сообщает, что снимка нет.
final class _CountingChatStore implements ChatStore {
  _CountingChatStore(this.hub);

  final _HandoffHub hub;

  @override
  Future<Chat?> chat(String id) async {
    hub.chatReads++;
    // Снимок не нужен: тест проверяет только попытку перечитывания.
    throw UnsupportedError('chat is not loaded in this test');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatStore is not available in this test');
}
