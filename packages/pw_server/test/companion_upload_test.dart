import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/api/companion_upload_api.dart';
import 'package:pw_server/src/api/companion_upload.dart';
import 'package:pw_server/src/web/companion_page.dart';
import 'package:test/test.dart';

void main() {
  group('CompanionUploadRegistry', () {
    test('finds a window by secret and revokes only the owner', () async {
      var now = DateTime.utc(2026, 11, 30, 12);
      final registry = CompanionUploadRegistry(
        now: () => now,
        sweepInterval: const Duration(hours: 1),
      );
      addTearDown(registry.dispose);

      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        maxBytes: 1024,
        maxAttachments: 3,
        allowText: true,
        allowAttachments: true,
      );
      final window = started.window;

      expect(registry.find(started.secret)?.id, window.id);
      expect(registry.find('wrong'), isNull);
      expect(registry.revoke(window.id, 's2'), isNull);
      expect(registry.find(started.secret), isNotNull);
      expect(registry.revoke(window.id, 's1')?.id, window.id);
      expect(registry.find(started.secret), isNull);

      now = now.add(const Duration(minutes: 1));
    });

    test('reports expired windows once', () async {
      var now = DateTime.utc(2026, 11, 30, 12);
      final expired = <CompanionUploadWindow>[];
      final registry = CompanionUploadRegistry(
        now: () => now,
        ttl: const Duration(minutes: 1),
        sweepInterval: const Duration(hours: 1),
      )..onExpired = expired.addAll;
      addTearDown(registry.dispose);

      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        maxBytes: 1024,
        maxAttachments: 3,
        allowText: true,
        allowAttachments: true,
      );
      final window = started.window;
      now = now.add(const Duration(minutes: 2));
      registry
        ..sweep()
        ..sweep();

      expect(expired.single.id, window.id);
      expect(registry.find(started.secret), isNull);
    });

    test('evicting the oldest window reports it as closed', () async {
      var now = DateTime.utc(2026, 11, 30, 12);
      final closed = <CompanionUploadWindow>[];
      final registry = CompanionUploadRegistry(
        now: () => now,
        maxActive: 1,
        sweepInterval: const Duration(hours: 1),
      )..onExpired = closed.addAll;
      addTearDown(registry.dispose);

      final first = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        maxBytes: 1024,
        maxAttachments: 3,
        allowText: true,
        allowAttachments: true,
      );
      now = now.add(const Duration(seconds: 1));
      final second = registry.start(
        chatId: 'c2',
        chatTitle: 'Second',
        sessionId: 's1',
        maxBytes: 1024,
        maxAttachments: 3,
        allowText: true,
        allowAttachments: true,
      );

      expect(registry.byId(first.window.id), isNull);
      expect(registry.byId(second.window.id), isNotNull);
      expect(closed.single.id, first.window.id);
    });

    test('deposit window keeps allowed chats and drops deleted ones', () async {
      final registry = CompanionUploadRegistry(
        sweepInterval: const Duration(hours: 1),
      );
      addTearDown(registry.dispose);
      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        maxBytes: 1024,
        maxAttachments: 3,
        allowText: true,
        allowAttachments: true,
        mode: CompanionUploadMode.deposit,
        targets: const [
          CompanionUploadChat(id: 'c1', title: 'Chat'),
          CompanionUploadChat(id: 'c2', title: 'Second'),
        ],
      );
      final window = started.window;

      expect(window.mode, CompanionUploadMode.deposit);
      expect(window.allowsChat('c1'), isTrue);
      expect(window.allowsChat('c2'), isTrue);
      expect(window.allowsChat('c3'), isFalse);
      expect(window.defaultTarget?.id, 'c1');

      // Удаление одной цели оставляет окно живым, удаление последней — закрывает.
      expect(registry.cleanupChat('c2'), isEmpty);
      expect(registry.byId(window.id)?.allowsChat('c2'), isFalse);
      final closed = registry.cleanupChat('c1');
      expect(closed.single.id, window.id);
      expect(registry.byId(window.id), isNull);
    });

    test('deduplicates repeated upload identifiers', () async {
      final registry = CompanionUploadRegistry(
        sweepInterval: const Duration(hours: 1),
      );
      addTearDown(registry.dispose);
      final started = registry.start(
        chatId: 'c1',
        chatTitle: 'Chat',
        sessionId: 's1',
        maxBytes: 1024,
        maxAttachments: 3,
        allowText: true,
        allowAttachments: true,
      );
      final window = started.window;

      // ignore: cascade_invocations, каждый вызов ниже проверяет отдельное ограничение
      window.rememberUpload('upload-1', 'attachment-1');
      expect(window.recentUploads['upload-1'], 'attachment-1');
      for (var index = 0; index < 40; index++) {
        window.rememberUpload('upload-$index', 'attachment-$index');
      }
      expect(window.recentUploads.length, lessThanOrEqualTo(32));
    });
  });

  group('CompanionUploadStore', () {
    test('memory store keeps bytes until deleted', () async {
      final store = MemoryCompanionUploadStore();
      addTearDown(store.dispose);
      final id = await store.put(Uint8List.fromList([1, 2, 3]));

      expect(await store.read(id), [1, 2, 3]);
      await store.delete(id);
      expect(await store.read(id), isNull);
    });

    test(
      'file store survives a new instance and rejects unknown ids',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'pw-companion-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final first = FileCompanionUploadStore(directory);
        addTearDown(first.dispose);
        final id = await first.put(Uint8List.fromList([4, 5, 6]));

        final second = FileCompanionUploadStore(directory);
        addTearDown(second.dispose);
        expect(await second.read(id), [4, 5, 6]);
        expect(await second.read('../secret'), isNull);
        expect(await second.read(List.filled(64, '0').join()), isNull);
        await second.delete(id);
        expect(await second.read(id), isNull);
      },
    );
  });

  test('companion page substitutes localized strings', () {
    final russian = CompanionPage.render(russian: true);
    final english = CompanionPage.render(russian: false);

    expect(russian, contains('Добавить в чат'));
    expect(english, contains('Add to chat'));
    // Заголовок блока вложений — отдельная строка, а не подпись кнопки выбора.
    expect(english, contains('"attachments":"Attachments"'));
    expect(russian, contains('"attachments":"Вложения"'));
    // Режим deposit выбирает чат, принимает ссылку и показывает предпросмотр.
    expect(english, contains('"chooseChat":"Chat for the context"'));
    expect(russian, contains('"chooseChat":"Чат для контекста"'));
    expect(english, contains('currentTargetId'));
    expect(english, contains("'/deposit'"));
    expect(russian, isNot(contains('__COMPANION_STRINGS__')));
    expect(english, isNot(contains('__COMPANION_STRINGS__')));
    // Секрет не должен попадать в отдаваемый шаблон: он приходит из fragment
    // и читается уже в браузере телефона.
    expect(english, contains('location.hash'));
    // Сообщение об ошибке живёт в отдельной карточке: fatal скрывает #loading.
    expect(english, contains(r"show($('fatalCard'))"));
  });
}
