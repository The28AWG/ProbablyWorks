import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:probably_works/features/chat/presentation/widgets/draft_cursor_overlay.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';

void main() {
  testWidgets('подписывает чужие каретки именем устройства', (tester) async {
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: DefaultTextStyle(
          style: const TextStyle(fontSize: 16),
          child: SizedBox(
            width: 300,
            height: 80,
            child: DraftCursorOverlay(
              text: 'hello world',
              textStyle: const TextStyle(fontSize: 16),
              verticalPadding: 10,
              cursors: [
                DraftCursor(
                  chatId: 'c1',
                  sessionId: 'phone',
                  deviceName: 'iPhone',
                  offset: 6,
                  updatedAt: DateTime.now(),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    expect(find.byType(CustomPaint), findsWidgets);
    expect(find.bySemanticsLabel('iPhone'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('без чужих курсоров не рисует слой', (tester) async {
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: SizedBox(
          width: 300,
          height: 80,
          child: DraftCursorOverlay(
            text: 'hello',
            textStyle: TextStyle(fontSize: 16),
            verticalPadding: 10,
            cursors: [],
          ),
        ),
      ),
    );

    expect(find.byType(CustomPaint), findsNothing);
  });
}
