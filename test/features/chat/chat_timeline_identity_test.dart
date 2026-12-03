import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_bloc.dart';
import 'package:probably_works/features/chat/presentation/bloc/chat_stream.dart';
import 'package:probably_works/features/chat/presentation/widgets/chat_timeline.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/core/domain/host.dart';

ChatMessage _msg(int i) => ChatMessage(
  id: 'm$i',
  chatId: 'c',
  seq: i,
  role: i.isEven ? MessageRole.user : MessageRole.assistant,
  createdAt: DateTime(2026),
  text: i.isEven ? 'Question $i' : 'Answer $i',
);

ChatState _state() => ChatState(
  chatId: 'c',
  chat: Chat(
    id: 'c',
    hostId: 'local',
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  ),
  hosts: [
    Host(
      id: 'local',
      name: 'Local',
      kind: HostKind.local,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
  ],
  messages: [for (var i = 1; i <= 6; i++) _msg(i)],
  runs: [
    ToolRun(
      id: 'r1',
      chatId: 'c',
      messageId: 'm6',
      toolName: 'run_command',
      argsJson: '{}',
      command: 'make',
      status: ToolRunStatus.running,
      startedAt: DateTime(2026),
    ),
  ],
  isRunning: true,
);

class _TestApp extends StatelessWidget {
  const _TestApp(this.state, {this.stream});

  final ChatState state;
  final ValueListenable<ChatStreamState>? stream;

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: AppTheme.light,
    locale: const Locale('en'),
    localizationsDelegates: appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: SizedBox(
        height: 800,
        child: ChatTimeline(state: state, stream: stream),
      ),
    ),
  );
}

void main() {
  testWidgets(
    'an expanded step keeps its output state when the chat state rebuilds',
    (tester) async {
      final stream = ValueNotifier(const ChatStreamState(live: {'r1': 'a'}));
      addTearDown(stream.dispose);
      await tester.pumpWidget(_TestApp(_state(), stream: stream));
      await tester.pumpAndSettle();
      if (find.byType(CommandOutput).evaluate().isEmpty) {
        await tester.tap(find.text('make'));
        await tester.pumpAndSettle();
      }

      final before = tester.element(find.byType(CommandOutput));
      stream.value = const ChatStreamState(live: {'r1': 'a\nb'});
      await tester.pump();
      stream.value = const ChatStreamState(live: {'r1': 'a\nb\nc'});
      await tester.pumpAndSettle();

      expect(
        identical(tester.element(find.byType(CommandOutput)), before),
        isTrue,
      );
    },
  );
}
