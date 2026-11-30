import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:pw_agent/agent/api/chat_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/run_control.dart';
import 'package:pw_agent/agent/exec/live_output_bus.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/host/host_terminal.dart';

/// Чат с живым запуском в PTY и свободным терминалом.
///
/// [following] добавляет текущее представление, которое следит за другим
/// экраном: такой экран видит вывод, но управлять терминалом не может.
ChatState _state({bool following = false}) => ChatState(
  chatId: 'c',
  chat: Chat(
    id: 'c',
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
  runs: [
    ToolRun(
      id: 'r1',
      chatId: 'c',
      messageId: 'm1',
      toolName: 'run_command',
      argsJson: '{}',
      command: 'sleep 10',
      status: ToolRunStatus.running,
      startedAt: DateTime(2026),
      control: const RunControlState(
        runId: 'r1',
        chatId: 'c',
        kind: RunControlKind.terminal,
        generation: 1,
      ),
    ),
  ],
  clientSessions: following
      ? [_currentSession(followSession: 'source')]
      : const [],
);

ClientSessionView _currentSession({String? followSession}) {
  final at = DateTime(2026);
  return ClientSessionView(
    id: 'self',
    deviceId: 'device',
    clientApp: 'ProbablyWorks',
    clientVersion: '1.0.0',
    clientBuild: '1',
    clientPlatform: 'linux',
    createdAt: at,
    lastSeenAt: at,
    expiresAt: at.add(const Duration(minutes: 1)),
    focused: true,
    online: true,
    current: true,
    followSession: followSession,
  );
}

/// Блок чата без БД: состояние задано целиком, реестр подменён.
final class _RunBloc extends ChatBloc {
  _RunBloc(ChatState seed, ChatApi hub)
    : super(
        hub,
        LiveOutputBus(),
        ChatDraftStore(_DiscardingChats()),
        initialState: seed,
      );
}

void main() {
  test('a following screen sees the lease but cannot control it', () {
    final bloc = _RunBloc(_state(following: true), _RunHub());
    addTearDown(bloc.close);

    final binding = bloc.terminalFor('r1');

    // Слежение не отменяет показ вывода: экран остаётся наблюдателем и знает,
    // на каком устройстве управление.
    expect(binding, isNotNull);
    expect(binding!.control!.isFree, isTrue);
    // Сервер отклонил бы claim с `follow_mode_read_only`, поэтому кнопок нет.
    expect(binding.onTakeControl, isNull);
    expect(binding.onRequestControl, isNull);
    expect(binding.onReleaseControl, isNull);
  });

  test('a normal screen can take a free terminal', () {
    final bloc = _RunBloc(_state(), _RunHub());
    addTearDown(bloc.close);

    final binding = bloc.terminalFor('r1');

    expect(binding, isNotNull);
    expect(binding!.onTakeControl, isNotNull);
    expect(binding.onReleaseControl, isNull);
  });
}

/// Агент с реестром запусков: остальное блоку не нужно — чат задан состоянием.
final class _RunHub implements ChatApi {
  @override
  final ExecStore registry = _RunRegistry();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatApi is not available in this test');
}

/// Реестр с одним живым PTY. Владелец lease не проверяется: тест смотрит,
/// какие действия получает экран.
final class _RunRegistry implements ExecStore {
  @override
  HostTerminal? terminal(
    String chatId,
    String runId, {
    RunControlState? control,
  }) => _FakeTerminal();

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ExecStore is not used in this test');
}

final class _FakeTerminal implements HostTerminal {
  /// Ввод и размер запоминаются: тест проверяет действия экрана, а не PTY.
  final writes = <Uint8List>[];
  final sizes = <(int, int)>[];

  @override
  Stream<Uint8List> attach() => const Stream.empty();

  @override
  Future<int?> get pid async => 1;

  @override
  Future<int?> get exitCode async => 0;

  @override
  void write(Uint8List data) => writes.add(data);

  @override
  void resize(int columns, int rows) => sizes.add((columns, rows));
}

/// Черновики в тесте не сохраняются.
final class _DiscardingChats implements ChatRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('ChatRepository is not used in this test');
}
