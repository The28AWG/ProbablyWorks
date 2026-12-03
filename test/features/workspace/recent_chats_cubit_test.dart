import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/core/settings/client_settings.dart';
import 'package:probably_works/features/workspace/presentation/bloc/recent_chats_cubit.dart';

void main() {
  test('recent chats are shown by default', () async {
    final settings = MemoryClientSettings();
    final cubit = RecentChatsCubit(settings);
    addTearDown(cubit.close);

    await cubit.load();

    expect(cubit.state, isTrue);
  });

  test('a saved disabled value hides recent chats', () async {
    final settings = MemoryClientSettings({
      ClientSettingsKeys.showRecentChats: 'false',
    });
    final cubit = RecentChatsCubit(settings);
    addTearDown(cubit.close);

    await cubit.load();

    expect(cubit.state, isFalse);
  });

  test('visibility is saved and can be restored', () async {
    final settings = MemoryClientSettings();
    final cubit = RecentChatsCubit(settings);
    addTearDown(cubit.close);
    await cubit.load();

    await cubit.setVisible(false);

    expect(cubit.state, isFalse);
    expect(settings.values[ClientSettingsKeys.showRecentChats], 'false');

    final restored = RecentChatsCubit(settings);
    addTearDown(restored.close);
    await restored.load();
    expect(restored.state, isFalse);
  });
}
