import 'dart:convert';
import 'dart:io';

import 'package:pw_agent/agent/domain/draft_crdt.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/agent/state/shared_state.dart';
import 'package:pw_server/src/api/api_access_log.dart';
import 'package:test/test.dart';

import 'support/sync_contract.dart';
import 'support/sync_harness.dart';

void main() {
  group('SSE contract', () {
    test('every event emitted by the server is declared', () {
      final source = _apiSources();
      final names = <String>{
        ..._eventLiterals(source),
        ..._dynamicEventNames(source),
        ..._directEventNames(source),
        'reset',
      }..remove('unknown');

      final declared = {for (final event in sseEvents) event.name};

      expect(
        names.difference(declared),
        isEmpty,
        reason:
            'Сервер отдаёт событие, которого нет в контракте. Добавьте его в '
            'sync_contract.dart и DAEMON.md.',
      );
      expect(
        declared.difference(names),
        isEmpty,
        reason: 'Контракт обещает событие, которое сервер не собирает.',
      );
    });

    test('every declared event is documented in DAEMON.md', () {
      final daemon = _read('docs/agent/DAEMON.md');
      for (final event in sseEvents) {
        expect(
          daemon.contains('`${event.name}`'),
          isTrue,
          reason: 'Событие ${event.name} не описано в DAEMON.md.',
        );
      }
    });

    test('every client-handled event is dispatched by the remote client', () {
      final source = _remoteClientSources();
      final handled = _clientSwitchCases(source);
      final terminal = {'terminalOutput', 'terminalClosed'};
      for (final event in sseEvents) {
        if (event.name == 'reset') {
          expect(handled, contains('reset'));
          continue;
        }
        if (terminal.contains(event.name)) {
          expect(source, contains("'${event.name}'"));
          continue;
        }
        if (!event.clientHandled) {
          expect(
            event.note,
            isNotEmpty,
            reason:
                'Неподписанное событие ${event.name} должно объяснять, почему '
                'его не разбирает клиент.',
          );
          expect(handled, isNot(contains(event.name)));
          continue;
        }
        expect(
          handled,
          contains(event.name),
          reason:
              'Клиент не разбирает ${event.name}: новое окно молча не '
              'синхронизируется.',
        );
      }
    });

    test('SSE envelope has eventId and seq', () async {
      final harness = SyncHarness();
      addTearDown(harness.dispose);
      await harness.start();
      final b = await harness.handshake(clientId: 'b');
      final sseB = await harness.openSse(b);
      addTearDown(sseB.close);

      harness.emit(const AgentTurnStarted('c1'));
      final event = await sseB.next('turnStarted');
      expect(event.id, '${b.instanceId}:${event.data['seq']}');
      expect(event.data['eventId'], event.id);
      expect(event.data['seq'], isA<int>());
    });
  });

  group('shared resources', () {
    test('contract covers every SharedResource', () {
      final covered = {for (final item in sharedResources) item.resource};
      expect(covered, SharedResource.values.toSet());
    });

    test('every resource names a snapshot and a consistency rule', () {
      for (final item in sharedResources) {
        expect(
          item.snapshot,
          isNotEmpty,
          reason: 'У ${item.resource.area} нет маршрута снимка.',
        );
        expect(
          item.revision != null || item.note.isNotEmpty,
          isTrue,
          reason:
              'У ${item.resource.area} нет ревизии и не объяснено, чем '
              'защищены изменения.',
        );
      }
    });

    test('every resource area is documented', () {
      final daemon = _read('docs/agent/DAEMON.md');
      for (final item in sharedResources) {
        expect(
          daemon.contains('`${item.resource.area}`'),
          isTrue,
          reason: 'Область ${item.resource.area} не описана в DAEMON.md.',
        );
      }
    });

    for (final item in sharedResources) {
      test('${item.resource.area} reaches both windows', () async {
        final harness = SyncHarness();
        addTearDown(harness.dispose);
        await harness.start();
        final a = await harness.handshake(clientId: 'a');
        final b = await harness.handshake(clientId: 'b');
        final sseA = await harness.openSse(a);
        final sseB = await harness.openSse(b);
        addTearDown(sseA.close);
        addTearDown(sseB.close);

        harness.publish(item.resource);

        final first = await harness.expectArea(sseA, item.resource);
        final second = await harness.expectArea(sseB, item.resource);
        expect(first.data['area'], item.resource.area);
        expect(second.data['area'], item.resource.area);
        expect(second.data['eventId'], isA<String>());
        expect(second.data['seq'], isA<int>());
      });
    }
  });

  group('mutating route contract', () {
    test('every documented mutating route is in the matrix', () {
      final documented = _documentedMutatingRoutes();
      final declared = {for (final route in mutatingRoutes) route.key};
      expect(
        documented.difference(declared),
        isEmpty,
        reason:
            'Маршрут меняет состояние, но не описан в матрице синхронизации.',
      );
      expect(
        declared.difference(documented),
        isEmpty,
        reason: 'Матрица обещает маршрут, которого нет в DAEMON.md.',
      );
    });

    test('every route has a valid signal', () {
      for (final route in mutatingRoutes) {
        final signal = route.signal;
        if (signal.startsWith('area:')) {
          expect(
            sharedResourceFor(signal.replaceFirst('area:', '')),
            isNotNull,
            reason: '${route.key} ссылается на неизвестную область.',
          );
        } else if (signal.startsWith('event:')) {
          expect(
            sseEventFor(signal.replaceFirst('event:', '')),
            isNotNull,
            reason: '${route.key} ссылается на неизвестное событие.',
          );
        } else if (signal.startsWith('addressed:')) {
          expect(
            sseEventFor(signal.replaceFirst('addressed:', '')),
            isNotNull,
            reason: '${route.key} ссылается на неизвестное адресное событие.',
          );
        } else if (signal.startsWith('stream:')) {
          expect(
            sseEventFor(signal.replaceFirst('stream:', '')),
            isNotNull,
            reason: '${route.key} ссылается на неизвестный поток.',
          );
        } else {
          expect(
            signal == 'session' || signal.startsWith('local:'),
            isTrue,
            reason: '${route.key} использует неизвестный тип сигнала.',
          );
        }
      }
    });

    test('every mutating handler in ApiServer is in the matrix', () {
      final source = _apiSources();
      final handlers = _mutatingHandlers(source);
      final declared = {for (final route in mutatingRoutes) route.handler};
      expect(
        handlers.difference(declared),
        isEmpty,
        reason:
            'В ApiServer появился изменяющий обработчик без строки в матрице.',
      );
    });

    test('every matrix handler is still declared in ApiServer', () {
      final source = _apiSources();
      for (final route in mutatingRoutes) {
        expect(
          _declaresMethod(source, route.handler),
          isTrue,
          reason:
              '${route.key} ссылается на ${route.handler}, которого больше нет: '
              'обновите матрицу или верните обработчик.',
        );
      }
    });

    test('a call expression is not a handler declaration', () {
      // Тело вызова не должно приниматься за объявление: иначе проверка матрицы
      // проходила бы, пока в исходниках остался только вызов с тем же именем.
      const call = '''
Future<void> route() {
  return send(request, chatId);
}
''';
      expect(_declaresMethod(call, '_send'), isFalse);
      expect(
        _declaresMethod('Future<void> send(HttpRequest request) {', '_send'),
        isTrue,
      );
      expect(
        _declaresMethod(
          '  void kRequireChatOwner(HttpRequest request, String chatId) {',
          '_requireChatOwner',
        ),
        isTrue,
      );
    });

    test('every mutating branch of a dispatcher is accounted for', () {
      final source = _apiSources();
      final counts = _mutatingBranchCounts(source);
      for (final entry in mutatingBranchBudget.entries) {
        expect(
          counts[entry.key] ?? 0,
          entry.value,
          reason:
              'Изменилось число изменяющих веток в ${entry.key}. Новый маршрут '
              'добавьте в mutatingRoutes и DAEMON.md, затем обновите '
              'mutatingBranchBudget.',
        );
      }
      final unknown = counts.keys
          .where((handler) => !mutatingBranchBudget.containsKey(handler))
          .toList();
      expect(
        unknown,
        isEmpty,
        reason:
            'В ApiServer появился изменяющий диспетчер без записи в '
            'mutatingBranchBudget.',
      );
    });

    test('routes are unique', () {
      final keys = <String>{};
      for (final route in mutatingRoutes) {
        expect(keys.add(route.key), isTrue, reason: 'Дубль ${route.key}.');
      }
    });
  });

  group('two-client harness', () {
    late SyncHarness harness;
    late SyncSession a;
    late SyncSession b;
    late SseReader sseA;
    late SseReader sseB;
    // Отдельные nullable-ссылки для teardown: если setUp упадёт до открытия
    // потока, поздние поля не будут прочитаны и не замаскируют ошибку.
    SyncHarness? createdHarness;
    SseReader? openedA;
    SseReader? openedB;

    setUp(() async {
      final created = SyncHarness();
      createdHarness = created;
      harness = created;
      await created.start();
      a = await created.handshake(clientId: 'client-a');
      b = await created.handshake(clientId: 'client-b');
      sseA = await created.openSse(a);
      openedA = sseA;
      sseB = await created.openSse(b);
      openedB = sseB;
    });

    tearDown(() async {
      await openedA?.close();
      await openedB?.close();
      await createdHarness?.dispose();
    });

    test('a chat rename reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PATCH',
        '/api/v1/chats/c1',
        body: {'title': 'Renamed'},
      );
      expect(status, HttpStatus.noContent);
      final event = await sseB.next('chatChanged');
      expect(event.data['chatId'], 'c1');
    });

    test('a read cursor reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/chats/c1/read',
        body: {'seq': 2},
      );
      expect(status, HttpStatus.ok);
      final event = await sseB.next('chatReadChanged');
      expect(event.data['chatId'], 'c1');
      expect(event.data['lastReadSeq'], 2);
      expect(event.data['unreadCount'], 0);
    });

    test('a draft reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/chats/c1/draft',
        body: {'text': 'hello'},
      );
      expect(status, HttpStatus.ok);
      final event = await sseB.next('draftChanged');
      expect(event.data['chatId'], 'c1');
      expect(event.data['revision'], 1);
    });

    test('a CRDT draft edit reaches the other window', () async {
      final state = DraftCrdtState.fromText('hello')
          .editText('hello', 'hello from A', siteId: 'a');
      final (status, body) = await harness.request(
        a,
        'PUT',
        '/api/v1/chats/c1/draft/crdt',
        body: {'state': state.toJson()},
      );
      expect(status, HttpStatus.ok);
      expect((jsonDecode(body) as Map)['text'], 'hello from A');

      final event = await sseB.next('draftCrdtChanged');
      expect(event.data['chatId'], 'c1');
      expect(event.data['revision'], 1);
      expect(event.data['draftRevision'], 1);
      expect(DraftCrdtState.fromJson(event.data['state']).text, 'hello from A');
    });

    test('a draft cursor marks the sender as own', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/chats/c1/draft/presence',
        body: {'offset': 3},
      );
      expect(status, HttpStatus.noContent);

      final forA = await sseA.next('draftPresenceChanged');
      expect(forA.data['sessionId'], ApiAccessLog.fingerprint(a.id));
      expect(forA.data['own'], isTrue);

      final forB = await sseB.next('draftPresenceChanged');
      expect(forB.data['sessionId'], ApiAccessLog.fingerprint(a.id));
      expect(forB.data['own'], isFalse);
      // Сырой id сессии не должен уходить в поток: иначе другое окно может
      // выдать себя за него через заголовок сессии.
      expect(forB.data['sessionId'], isNot(a.id));
    });

    test('an approval decision reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/approvals/a1/decision',
        body: {'action': 'allowOnce'},
      );
      expect(status, HttpStatus.noContent);
      final event = await sseB.next('approvalResolved');
      expect(event.data['requestId'], 'a1');
      expect(event.data['action'], 'allowOnce');
      expect((event.data['origin'] as Map)['deviceName'], isNotNull);
    });

    test('a deleted chat reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'DELETE',
        '/api/v1/chats/c1',
      );
      expect(status, HttpStatus.ok);
      final event = await sseB.next('chatDeleted');
      expect(event.data['chatId'], 'c1');
    });

    test('a sent message reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/chats/c1/messages',
        body: {'text': 'hello', 'clientMessageId': 'm-1'},
      );
      expect(status, HttpStatus.accepted);
      final event = await sseB.next('messageAdded');
      expect(event.data['chatId'], 'c1');
      expect((event.data['message'] as Map)['text'], 'hello');
      expect(harness.sent.single.$3, 'm-1');
    });

    test('a queue change reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PATCH',
        '/api/v1/chats/c1/queue/q2',
        body: {'expectedRevision': 3, 'position': 0},
      );
      expect(status, HttpStatus.noContent);
      final event = await sseB.next('queueChanged');
      expect(event.data['chatId'], 'c1');
      expect(event.data['queueRevision'], 4);
      expect((event.data['items'] as List).first['id'], 'q2');
    });

    test('a stale queue revision is rejected', () async {
      final (status, body) = await harness.request(
        a,
        'PATCH',
        '/api/v1/chats/c1/queue/q2',
        body: {'expectedRevision': 1, 'position': 0},
      );
      expect(status, HttpStatus.conflict);
      expect((jsonDecode(body) as Map)['error']['code'], 'queue_conflict');
    });

    test('a pause request reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/chats/c1/turn/pause',
      );
      expect(status, HttpStatus.accepted);
      final event = await sseB.next('pauseChanged');
      expect(event.data['chatId'], 'c1');
      expect(event.data['requested'], isTrue);
    });

    test('an attention snooze reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/attention/c1/snooze',
        body: {'until': '2026-12-01T09:00:00Z'},
      );
      expect(status, HttpStatus.noContent);
      final event = await sseB.next('chatStatusChanged');
      expect(event.data['items'], isA<List>());
      expect(harness.snoozed.single.$1, 'c1');
    });

    test('an undo journal change reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/actions/a1/undo',
      );
      expect(status, HttpStatus.ok);
      final event = await sseB.next('undoChanged');
      expect(event.data['actions'], isA<List>());
    });

    test('a model runtime change reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/models/runtime/load',
        body: {'model': 'local:m'},
      );
      expect(status, HttpStatus.noContent);
      final event = await sseB.next('modelRuntime');
      expect(event.data['runtime'], isA<Map>());
    });

    test('a local model change reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/models/files/import',
        body: {'path': '/tmp/model.gguf'},
      );
      expect(status, HttpStatus.ok);
      final event = await sseB.next('localModels');
      expect(event.data['models'], isA<List>());
    });

    test('host mutation reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/hosts/h1',
        body: {'name': 'Host 1', 'kind': 'local'},
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.hosts);
    });

    test('project mutation reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/projects/p1',
        body: {
          'hostId': 'local',
          'name': 'Project',
          'workspace': '/tmp/project',
          'workspaceKey': '/tmp/project',
        },
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.projects);
    });

    test('settings mutation reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/settings/theme',
        body: {'value': 'dark'},
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.settings);
    });

    test('model catalog mutation reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/models/remember',
        body: {
          'ids': ['m'],
        },
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.models);
    });

    test('MCP mutation reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/mcp/servers/s1',
        body: {'name': 'Server', 'transport': 'stdio', 'command': 'run'},
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.mcp);
    });

    test('plugin mutation reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/plugins/enabled',
        body: {
          'ids': ['p'],
          'enabled': true,
        },
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.plugins);
    });

    test('push settings reach the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/push',
        body: {'enabled': true, 'relayUrl': 'https://relay.test'},
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.push);
    });

    test('data reset reaches the other window', () async {
      final (status, _) = await harness.request(
        a,
        'POST',
        '/api/v1/data/settings/reset',
      );
      expect(status, HttpStatus.noContent);
      await harness.expectArea(sseB, SharedResource.data);
    });

    test('presence changes reach the other window', () async {
      final (status, _) = await harness.request(
        a,
        'PUT',
        '/api/v1/client/session',
        body: {
          'focused': true,
          'activeChatId': 'c1',
          'presenceRevision': 1,
          'visibility': 'foreground',
        },
      );
      expect(status, HttpStatus.ok);
      final event = await sseB.next('clientSessionsChanged');
      expect(event.data['presenceRevision'], isA<int>());
      expect(event.data['sessions'], isA<List>());
    });

    test('a move handoff reaches the target and blocks the source', () async {
      final (status, body) = await harness.request(
        a,
        'POST',
        '/api/v1/client/handoff',
        body: {'chatId': 'c1', 'targetSession': b.fingerprint, 'mode': 'move'},
      );
      expect(status, HttpStatus.accepted);
      final handoffId = (jsonDecode(body) as Map)['handoffId'] as String;

      final requested = await sseB.next('handoffRequested');
      expect(requested.data['chatId'], 'c1');
      expect(requested.data['handoffId'], handoffId);

      final (acceptStatus, _) = await harness.request(
        b,
        'POST',
        '/api/v1/client/handoff/$handoffId/accept',
      );
      expect(acceptStatus, HttpStatus.ok);
      final accepted = await sseA.next('handoffAccepted');
      expect(accepted.data['handoffId'], handoffId);

      final (writeStatus, writeBody) = await harness.request(
        a,
        'PATCH',
        '/api/v1/chats/c1',
        body: {'title': 'stale'},
      );
      expect(writeStatus, HttpStatus.conflict);
      expect(
        (jsonDecode(writeBody) as Map)['error']['code'],
        'chat_handed_off',
      );
    });

    test(
      'a mirror handoff enables follow and leaving restores input',
      () async {
        final (status, body) = await harness.request(
          a,
          'POST',
          '/api/v1/client/handoff',
          body: {
            'chatId': 'c1',
            'targetSession': b.fingerprint,
            'mode': 'mirror',
          },
        );
        expect(status, HttpStatus.accepted);
        final handoffId = (jsonDecode(body) as Map)['handoffId'] as String;
        await sseB.next('handoffRequested');
        final (acceptStatus, _) = await harness.request(
          b,
          'POST',
          '/api/v1/client/handoff/$handoffId/accept',
        );
        expect(acceptStatus, HttpStatus.ok);
        final accepted = await sseA.next('handoffAccepted');
        expect(accepted.data['mode'], 'mirror');

        final (writeStatus, writeBody) = await harness.request(
          b,
          'PATCH',
          '/api/v1/chats/c1',
          body: {'title': 'observer'},
        );
        expect(writeStatus, HttpStatus.conflict);
        expect(
          (jsonDecode(writeBody) as Map)['error']['code'],
          'follow_mode_read_only',
        );

        final (stopStatus, _) = await harness.request(
          b,
          'DELETE',
          '/api/v1/client/follow',
        );
        expect(stopStatus, HttpStatus.noContent);
        final (writeAgain, _) = await harness.request(
          b,
          'PATCH',
          '/api/v1/chats/c1',
          body: {'title': 'again'},
        );
        expect(writeAgain, HttpStatus.noContent);
      },
    );

    test('two tabs share clientId but not sessionId', () async {
      final tab = await harness.handshake(clientId: 'client-a');
      expect(tab.id, isNot(a.id));
      expect(tab.clientId, a.clientId);
      final sessions = harness.sessions.list();
      expect(sessions, hasLength(3));
      expect(
        sessions.where((session) => session.clientId == 'client-a'),
        hasLength(2),
      );
    });

    test('reconnect replays missed events', () async {
      harness.emit(const AgentTurnStarted('c1'));
      final started = await sseB.next('turnStarted');
      await sseB.close();

      harness.emit(const AgentTurnFinished('c1', TurnEnd.completed));

      final replay = await harness.openSse(b, lastEventId: started.id);
      addTearDown(replay.close);
      expect(replay.response.headers.value('x-sse-replay'), 'replayed');
      final finished = await replay.next('turnFinished');
      expect(finished.data['chatId'], 'c1');
      expect(finished.data['seq'], greaterThan(started.data['seq'] as int));
    });

    test('restart changes instanceId and invalidates old sessions', () async {
      final restarted = SyncHarness();
      addTearDown(restarted.dispose);
      await restarted.start();
      final fresh = await restarted.handshake(clientId: 'client-a');
      expect(fresh.instanceId, isNot(a.instanceId));

      final (status, body) = await restarted.request(a, 'GET', '/api/v1/chats');
      expect(status, HttpStatus.gone);
      expect((jsonDecode(body) as Map)['error']['code'], 'session_expired');
    });
  });
}

/// Читает файл репозитория из каталога пакета или из корня.
File _repoFile(String path) {
  for (final candidate in [File(path), File('../../$path'), File('../$path')]) {
    if (candidate.existsSync()) return candidate;
  }
  throw StateError('File not found: $path');
}

String _read(String path) => _repoFile(path).readAsStringSync();

/// Исходники HTTP API после разделения по доменам.
///
/// Контракт смотрит на все маршруты, а не только на [ApiServer]: обработчики
/// переехали в `routes/`, события — в `api_events.dart`.
///
/// Файлы собираются из всех существующих корней, а не из первого найденного:
/// тесты запускаются и из корня репозитория, и из каталога пакета. Если корней
/// нет, это ошибка конфигурации, а не пустой контракт.
String _apiSources() {
  final roots = [
    for (final relative in ['packages/pw_server/lib/src/api', 'lib/src/api'])
      if (Directory(relative).existsSync()) Directory(relative),
  ];
  if (roots.isEmpty) throw StateError('API sources not found');
  final buffer = StringBuffer();
  for (final dir in roots) {
    final files =
        dir
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final file in files) {
      buffer.writeln(file.readAsStringSync());
    }
  }
  return buffer.toString();
}

/// Исходники удалённого клиента после разделения по доменам.
///
/// Фасад остаётся в `remote_agent_api.dart`, а обработчики событий и адаптеры
/// живут в `remote/`. Контракт должен видеть весь клиент, а не только фасад.
String _remoteClientSources() {
  final main = _repoFile('packages/pw_client/lib/src/remote_agent_api.dart');
  final buffer = StringBuffer()..writeln(main.readAsStringSync());
  final dir = Directory('${main.parent.path}/remote');
  if (!dir.existsSync()) return buffer.toString();
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  for (final file in files) {
    buffer.writeln(file.readAsStringSync());
  }
  return buffer.toString();
}

/// Имя обработчика в матрице по-прежнему с подчёркиванием.
String _legacyHandler(String name) {
  if (name.startsWith('_')) return name;
  if (name.startsWith('k') &&
      name.length > 2 &&
      name[1] == name[1].toUpperCase()) {
    // ignore: avoid-substring, имена обработчиков состоят из ASCII
    return '_${name[1].toLowerCase()}${name.substring(2)}';
  }
  final legacy = '_$name';
  final known = {
    for (final route in mutatingRoutes) route.handler,
    ...mutatingBranchBudget.keys,
  };
  return known.contains(legacy) ? legacy : name;
}

/// Имена событий из литералов сериализатора `_event`.
Set<String> _eventLiterals(String source) {
  final region = _between(
    source,
    '(String, Map<String, Object?>) sseEvent(',
    'final class SseChatChanged',
  );
  final names = {
    for (final match in RegExp(
      r"\(\s*'([a-zA-Z][a-zA-Z0-9]*)'",
    ).allMatches(region))
      match.group(1)!,
  };
  // Черновики карточек собираются отдельной функцией.
  final drafts = _between(
    source,
    '(String, Map<String, Object?>) interactionDraftEvent(',
    'Map<String, Object?> approvalJson(',
  );
  names.addAll({
    for (final match in RegExp(
      r"\(\s*'([a-zA-Z][a-zA-Z0-9]*)'",
    ).allMatches(drafts))
      match.group(1)!,
  });
  return names;
}

/// Имена адресных событий, которые передаются строкой `name:`.
Set<String> _dynamicEventNames(String source) => {
  for (final match in RegExp(
    r"name: '([a-zA-Z][a-zA-Z0-9]*)'",
  ).allMatches(source))
    match.group(1)!,
};

/// Имена событий, записанных в поток напрямую, минуя сериализатор `_event`.
///
/// `writeEntry` принимает и переменную, поэтому берём только литералы в
/// нескольких строках после вызова. Так `turnSnapshot` и события терминала не
/// выпадают из проверки.
Set<String> _directEventNames(String source) {
  final lines = source.split('\n');
  final names = <String>{};
  final eventLiteral = RegExp(r"event: '([a-zA-Z][a-zA-Z0-9]*)'");
  final terminal = RegExp(r"writeTerminalEvent\(\s*'([a-zA-Z][a-zA-Z0-9]*)'");
  String window(int start, int length) {
    final end = start + length < lines.length ? start + length : lines.length;
    return lines.sublist(start, end).join('\n');
  }

  for (var i = 0; i < lines.length; i++) {
    if (lines[i].contains('writeEntry(')) {
      names.addAll({
        for (final match in eventLiteral.allMatches(window(i, 8)))
          match.group(1)!,
      });
    }
    if (lines[i].contains('writeTerminalEvent(')) {
      names.addAll({
        for (final match in terminal.allMatches(window(i, 4))) match.group(1)!,
      });
    }
  }
  return names;
}

/// Имена событий, которые разбирает удалённый клиент.
Set<String> _clientSwitchCases(String source) {
  final region = _between(
    source,
    'void _dispatch(String event, String raw',
    'Project _project(',
  );
  return {
    for (final match in RegExp(
      r"case '([a-zA-Z][a-zA-Z0-9]*)'",
    ).allMatches(region))
      match.group(1)!,
  };
}

/// Изменяющие маршруты из блока API в DAEMON.md.
Set<String> _documentedMutatingRoutes() {
  final lines = _read('docs/agent/DAEMON.md').split('\n');
  final start = lines.indexOf('## API');
  var index = start;
  while (index < lines.length && !lines[index].startsWith('```')) {
    index++;
  }
  index++;
  final routes = <String>{};
  while (index < lines.length && !lines[index].startsWith('```')) {
    final match = RegExp(r'^(GET|POST|PUT|PATCH|DELETE)\s+(/\S+)')
        .firstMatch(lines[index]);
    if (match != null && match.group(1) != 'GET') {
      final path = match.group(2)!.split('?').first;
      routes.add('${match.group(1)} $path');
    }
    index++;
  }
  return routes;
}

/// Изменяющие обработчики, найденные по веткам `request.method`.
///
/// Для вложенных маршрутов без отдельного `return _handler(` берётся
/// объемлющий метод. Служебные проверки таймаута, сессии и монитора не
/// считаются маршрутами.
Set<String> _mutatingHandlers(String source) {
  final lines = source.split('\n');
  final handlers = <String>{};
  for (var i = 0; i < lines.length; i++) {
    if (!RegExp(r"request\.method == '(POST|PUT|PATCH|DELETE)'")
        .hasMatch(lines[i])) {
      continue;
    }
    final inline = RegExp(
      r'return (_\w+)\(',
    ).firstMatch(lines.sublist(i, (i + 20).clamp(0, lines.length)).join('\n'));
    if (inline != null) {
      handlers.add(_legacyHandler(inline.group(1)!));
      continue;
    }
    final routed = RegExp(
      r'return \w+\.(\w+)\(',
    ).firstMatch(lines.sublist(i, (i + 20).clamp(0, lines.length)).join('\n'));
    if (routed != null) {
      handlers.add(_legacyHandler(routed.group(1)!));
      continue;
    }
    final enclosing = _enclosingMethod(lines, i);
    if (enclosing == null ||
        _routeHelpers.contains(enclosing) ||
        _dispatchers.contains(enclosing)) {
      continue;
    }
    handlers.add(enclosing);
  }
  // Возврат в диспетчер (`return _routeClient`) не является обработчиком.
  handlers
    ..remove('_route')
    ..remove('_routeClient')
    ..remove('_routeDevicePush');
  return handlers;
}

/// Служебные методы с проверкой `request.method`, которые не являются
/// маршрутами: таймаут, исключение сессии и права монитора.
const _routeHelpers = {
  '_routeTimeoutFor',
  '_sessionExempt',
  '_monitorMayMutate',
};

/// Диспетчеры: их ветки учитываются в бюджете, но сами не являются обработчиками.
const _dispatchers = {
  '_route',
  '_routeClient',
  '_routeChats',
  '_routeDevicePush',
};

/// Имя метода, внутри которого находится строка [index].
String? _enclosingMethod(List<String> lines, int index) {
  for (var j = index; j >= 0; j--) {
    final match = RegExp(
      r'\s*(?:Future<[^;{]*>|void|bool|Duration|String\??)\s+(_\w+)\(',
    ).firstMatch(lines[j]);
    if (match != null) return _legacyHandler(match.group(1)!);
    final pub = RegExp(
      r'\s*(?:Future<[^;{]*>|void|bool|Duration|String\??)\s+(\w+)\(',
    ).firstMatch(lines[j]);
    if (pub != null && !lines[j].trimLeft().startsWith('//')) {
      return _legacyHandler(pub.group(1)!);
    }
  }
  return null;
}

/// Число изменяющих маршрутов по методам-диспетчерам.
///
/// Маршрут — это сравнение `request.method == 'POST|PUT|PATCH|DELETE'`.
/// Строка `PUT || PATCH` считается двумя маршрутами. Для `_routeCompanion`
/// проверка записана отрицанием (`method != 'POST'`), поэтому его ветки
/// считаются по `case` внутри общего `switch`.
Map<String, int> _mutatingBranchCounts(String source) {
  final lines = source.split('\n');
  final counts = <String, int>{};
  final branch = RegExp(r"request\.method == '(POST|PUT|PATCH|DELETE)'");
  for (var i = 0; i < lines.length; i++) {
    for (final _ in branch.allMatches(lines[i])) {
      final enclosing = _enclosingMethod(lines, i);
      if (enclosing == null || _routeHelpers.contains(enclosing)) continue;
      counts.update(enclosing, (value) => value + 1, ifAbsent: () => 1);
    }
  }
  final companion = _between(
    source,
    'Future<void> routeCompanion(',
    '/// Проверяет секрет из QR',
  );
  final companionBranches = RegExp(r"case '[a-zA-Z][a-zA-Z0-9]*':")
      .allMatches(companion)
      .length;
  if (companionBranches > 0) {
    counts[_legacyHandler('_routeCompanion')] = companionBranches;
  }
  return counts;
}

/// Объявлен ли в исходнике метод с именем [name].
///
/// Проверка привязана к началу строки и требует тип возвращаемого значения:
/// иначе вызов `return send(...)` или `await send(...)` считался бы
/// объявлением и тест матрицы пропускал бы исчезнувший обработчик.
bool _declaresMethod(String source, String name) {
  final names = {
    name,
    // ignore: avoid-substring, имена обработчиков состоят из ASCII
    if (name.startsWith('_')) name.substring(1),
    if (name.startsWith('_') && name.length > 1)
      // ignore: avoid-substring, имена обработчиков состоят из ASCII
      'k${name[1].toUpperCase()}${name.substring(2)}',
  };
  for (final candidate in names) {
    final found = RegExp(
      r'^[ \t]*(?:static[ \t]+)?'
      r'(?:Future<[^\n{;]*>\??|void|bool|int|String\??|Duration|'
      r'Map<[^\n{;]*>\??|List<[^\n{;]*>\??|Set<[^\n{;]*>\??|'
      r'[A-Z][\w<>,? ]*)'
      r'[ \t]+'
      '${RegExp.escape(candidate)}'
      r'[ \t]*\(',
      multiLine: true,
    ).hasMatch(source);
    if (found) return true;
  }
  return false;
}

String _between(String source, String start, String end) {
  final parts = source.split(start);
  if (parts.length < 2) throw StateError('Start not found: $start');
  final tail = parts.skip(1).join(start);
  final body = tail.split(end).first;
  if (body.length == tail.length) throw StateError('End not found: $end');
  return body;
}
