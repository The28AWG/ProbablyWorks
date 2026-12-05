import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';
import 'package:probably_works/features/dictation/presentation/widgets/hugging_face_model_dialog.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';

const _oldDigest =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _newDigest =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

const _manifest = SpeechModelManifest(
  id: 'my-model',
  title: 'My title',
  family: .onlineCtc,
  modelType: 'custom',
  languages: ['ru'],
  sourceRepo: 'owner/original',
  revision: 'old',
  assets: [
    SpeechAsset(
      role: .model,
      path: 'special.onnx',
      sizeBytes: 2,
      sha256: _oldDigest,
    ),
    SpeechAsset(role: .tokens, path: 'vocabulary.txt', sizeBytes: 3),
  ],
);

const _newFiles = SpeechRepository(
  repoId: 'owner/original',
  revision: 'new',
  files: [
    SpeechRepositoryFile(
      path: 'special.onnx',
      sizeBytes: 4,
      sha256: _newDigest,
    ),
    SpeechRepositoryFile(path: 'vocabulary.txt', sizeBytes: 3),
    SpeechRepositoryFile(path: 'model.int8.onnx', sizeBytes: 5),
  ],
);

class _EditorCubit extends Fake implements DictationCubit {
  Future<SpeechRepository> repository = Future.value(_newFiles);
  final saved = <SpeechModelManifest>[];
  final installed = <String>[];
  Object? saveError;
  String? installError;
  Completer<void>? saving;

  @override
  Future<SpeechRepository> inspectRepository(String repo) => repository;

  @override
  Future<void> saveModel(SpeechModelManifest manifest) async {
    saved.add(manifest);
    if (saveError case final error?) throw error;
    await saving?.future;
  }

  @override
  Future<String?> installModel(String id) async {
    installed.add(id);
    return installError;
  }
}

Future<void> _open(
  WidgetTester tester,
  _EditorCubit cubit, {
  Size size = const Size(1200, 900),
  double keyboard = 0,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Builder(
        builder: (context) => Scaffold(
          body: FilledButton(
            onPressed: () =>
                showHuggingFaceModelDialog(context, cubit, manifest: _manifest),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

bool _enabled(WidgetTester tester, String label) => tester
    .widget<FilledButton>(
      find.ancestor(
        of: find.text(label),
        matching: find.byWidgetPredicate((widget) => widget is FilledButton),
      ),
    )
    .enabled;

Finder _loadButton(String tooltip) => find.ancestor(
  of: find.byTooltip(tooltip),
  matching: find.byType(IconButton),
);

bool _loadEnabled(WidgetTester tester, String tooltip) =>
    tester.widget<IconButton>(_loadButton(tooltip)).onPressed != null;

void main() {
  const save = 'Save and download';
  const load = 'Show files';

  testWidgets(
    'reload keeps chosen paths, but takes size and SHA from the new revision',
    (tester) async {
      final gate = Completer<SpeechRepository>();
      final cubit = _EditorCubit()..repository = gate.future;
      await _open(tester, cubit);
      expect(_enabled(tester, save), isFalse);
      gate.complete(_newFiles);
      await tester.pumpAndSettle();
      await tester.tap(find.text(save));
      await tester.pumpAndSettle();
      final manifest = cubit.saved.single;
      expect(manifest.id, _manifest.id);
      expect(manifest.family, _manifest.family);
      expect(manifest.revision, 'new');
      expect(
        manifest.assetFor(.model),
        const SpeechAsset(
          role: .model,
          path: 'special.onnx',
          sizeBytes: 4,
          sha256: _newDigest,
        ),
      );
      expect(cubit.installed, [_manifest.id]);
      expect(find.byType(Dialog), findsNothing);
    },
  );

  testWidgets(
    'a disappeared path must be assigned again, even if a candidate exists',
    (tester) async {
      final cubit = _EditorCubit()
        ..repository = Future.value(
          const SpeechRepository(
            repoId: 'owner/original',
            revision: 'new',
            files: [
              SpeechRepositoryFile(path: 'model.int8.onnx', sizeBytes: 5),
              SpeechRepositoryFile(path: 'vocabulary.txt', sizeBytes: 3),
            ],
          ),
        );
      await _open(tester, cubit);
      expect(find.text('Missing: Model'), findsOneWidget);
      expect(_enabled(tester, save), isFalse);
    },
  );

  testWidgets(
    'a changed repository cannot save stale files or guessed metadata',
    (tester) async {
      final cubit = _EditorCubit();
      await _open(tester, cubit);
      expect(_enabled(tester, save), isTrue);
      await tester.enterText(
        find.byType(TextField).first,
        'https://huggingface.co/owner/english-ctc',
      );
      await tester.pump();
      expect(_enabled(tester, save), isFalse);
      final gate = Completer<SpeechRepository>();
      cubit.repository = gate.future;
      await tester.tap(find.byTooltip(load));
      await tester.pump();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(_loadEnabled(tester, load), isFalse);
      gate.completeError(const SpeechException('not_found', 'not found'));
      await tester.pumpAndSettle();
      expect(find.text('not found'), findsOneWidget);
      await tester.tap(find.text(save));
      expect(cubit.saved, isEmpty);
      cubit.repository = Future.value(
        const SpeechRepository(
          repoId: 'owner/english-ctc',
          revision: 'latest',
          files: [
            SpeechRepositoryFile(path: 'model.onnx', sizeBytes: 10),
            SpeechRepositoryFile(path: 'tokens.txt', sizeBytes: 3),
          ],
        ),
      );
      await tester.tap(find.byTooltip(load));
      await tester.pumpAndSettle();
      expect(find.text('owner/english-ctc'), findsOneWidget);
      await tester.tap(find.text(save));
      await tester.pumpAndSettle();
      final manifest = cubit.saved.single;
      expect(manifest.sourceRepo, 'owner/english-ctc');
      expect(manifest.title, 'english-ctc');
      expect(manifest.modelType, 'ctc');
      expect(manifest.languages, ['en']);
    },
  );

  testWidgets('save and install errors keep the draft open and allow retry', (
    tester,
  ) async {
    final cubit = _EditorCubit()
      ..saveError = const SpeechException('save_failed', 'disk full');
    await _open(tester, cubit);
    await tester.tap(find.text(save));
    await tester.pumpAndSettle();
    expect(find.text('disk full'), findsOneWidget);
    expect(cubit.installed, isEmpty);
    final gate = Completer<void>();
    cubit
      ..saveError = null
      ..saving = gate
      ..installError = 'download refused';
    await tester.tap(find.text(save));
    await tester.pump();
    expect(_enabled(tester, save), isFalse);
    expect(_loadEnabled(tester, load), isFalse);
    expect(
      tester
          .widgetList<AppTextField>(find.byType(AppTextField))
          .any((field) => field.enabled),
      isFalse,
    );
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('download refused'), findsOneWidget);
    expect(find.text(_manifest.title), findsOneWidget);
    cubit.installError = null;
    await tester.tap(find.text(save));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('keeps the load action inside the repository field', (
    tester,
  ) async {
    final cubit = _EditorCubit();
    await _open(tester, cubit);
    final field = tester.getRect(find.byType(AppTextField).first);
    final button = tester.getRect(_loadButton(load));
    expect(field.contains(button.center), isTrue);
  });

  testWidgets('fits a narrow phone even with the keyboard open', (
    tester,
  ) async {
    final cubit = _EditorCubit();
    await _open(tester, cubit, size: const Size(320, 480), keyboard: 280);
    expect(find.byType(Dialog), findsOneWidget);
    expect(
      tester.widget<Dialog>(find.byType(Dialog)).clipBehavior,
      Clip.antiAlias,
    );
    // Диалог целиком прокручивается: до нижней кнопки можно добраться.
    await tester.drag(
      find.byType(SingleChildScrollView).first,
      const Offset(0, -600),
    );
    await tester.pumpAndSettle();
    expect(find.text(save), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('keeps focus when the keyboard changes the body layout', (
    tester,
  ) async {
    final cubit = _EditorCubit();
    await _open(tester, cubit, size: const Size(600, 600));
    await tester.tap(find.byType(EditableText).first);
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<EditableText>(find.byType(EditableText).first)
          .focusNode
          .hasFocus,
      isTrue,
    );
    expect(tester.takeException(), isNull);
  });
}
