import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/test_support/seeded_chat_bloc.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';

ChatState _state() => ChatState(
  chatId: 'c',
  chat: Chat(
    id: 'c',
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
);

void main() {
  test('rememberAnchor keeps the position on this device', () async {
    final settings = MemoryClientSettings();
    final bloc = SeededChatBloc(_state(), settings: settings);
    addTearDown(bloc.close);

    bloc.rememberAnchor(14);
    await pumpEventQueue();

    expect(settings.values['${ClientSettingsKeys.chatAnchorPrefix}c'], '14');
  });

  test('the end of the timeline clears the saved anchor', () async {
    final settings = MemoryClientSettings({
      '${ClientSettingsKeys.chatAnchorPrefix}c': '14',
    });
    final bloc = SeededChatBloc(_state(), settings: settings);
    addTearDown(bloc.close);

    bloc.rememberAnchor(null);
    await pumpEventQueue();

    expect(
      settings.values.containsKey('${ClientSettingsKeys.chatAnchorPrefix}c'),
      isFalse,
    );
  });

  test('a deleted chat does not get a new anchor', () async {
    final settings = MemoryClientSettings();
    final bloc = SeededChatBloc(
      _state().copyWith(chatDeleted: true),
      settings: settings,
    );
    addTearDown(bloc.close);

    // Лента удалённого чата размонтируется и может прислать последнюю
    // позицию уже после `forget`. Настройки не должны снова получить ключ.
    bloc.rememberAnchor(14);
    await pumpEventQueue();

    expect(
      settings.values.containsKey('${ClientSettingsKeys.chatAnchorPrefix}c'),
      isFalse,
    );
  });
}
