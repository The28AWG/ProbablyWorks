import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/agent/loop/auto_model.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';
import 'package:test/test.dart';

const _cheap = 'cheap/model';
const _strong = 'strong/model';
const _default = 'default/model';
const _decide = 'decide/model';

ModelCatalogState _catalog({
  bool strongTools = true,
  bool cheapTools = true,
  bool defaultTools = true,
  bool strongImage = true,
  bool cheapImage = true,
  bool defaultImage = true,
  bool decideDecisions = true,
}) => ModelCatalogState(
  models: [
    LlmModelInfo(
      id: _cheap,
      name: 'Cheap',
      supportsTools: cheapTools,
      inputModalities: ['text', if (cheapImage) 'image'],
    ),
    LlmModelInfo(
      id: _decide,
      name: 'Decide',
      supportsDecisions: decideDecisions,
    ),
    LlmModelInfo(
      id: _strong,
      name: 'Strong',
      supportsTools: strongTools,
      inputModalities: ['text', if (strongImage) 'image'],
    ),
    LlmModelInfo(
      id: _default,
      name: 'Default',
      supportsTools: defaultTools,
      inputModalities: ['text', if (defaultImage) 'image'],
    ),
  ],
);

void main() {
  group('task complexity', () {
    test('a short routine request stays cheap', () {
      final assessment = assessTaskComplexity(
        prompt: 'переименуй переменную',
        threshold: SettingsRepository.autoModelDefaultThreshold,
      );

      expect(assessment.score, 0);
      expect(assessment.isComplex, isFalse);
      expect(assessment.reasons, isEmpty);
    });

    test('a long code request crosses the default threshold', () {
      final assessment = assessTaskComplexity(
        prompt:
            'Разберись, почему падает этот код:\n'
            '```dart\n${'final x = 1;\n' * 100}```',
        threshold: SettingsRepository.autoModelDefaultThreshold,
      );

      expect(assessment.score, greaterThanOrEqualTo(2));
      expect(assessment.isComplex, isTrue);
      expect(assessment.reasons, contains('code or diff'));
      expect(assessment.reasons, contains('complex task wording'));
    });

    test('attachments and many mentions raise the score', () {
      final assessment = assessTaskComplexity(
        prompt: 'сравни файлы',
        threshold: 1,
        attachments: 3,
        mentions: 8,
      );

      expect(assessment.score, 4);
      expect(assessment.isComplex, isTrue);
      expect(assessment.reasons, contains('multiple attachments (3)'));
      expect(assessment.reasons, contains('many file mentions (8)'));
    });

    test('a long or compacted history is a complexity signal', () {
      final assessment = assessTaskComplexity(
        prompt: 'продолжай',
        threshold: 2,
        historyMessages: 100,
        compacted: true,
      );

      expect(assessment.score, 3);
      expect(assessment.isComplex, isTrue);
      expect(assessment.reasons, contains('very long history (100 messages)'));
      expect(assessment.reasons, contains('compacted history'));
    });

    test('the threshold changes the decision without changing the score', () {
      final prompt = 'разберись с кодом\n```dart\nfinal x = 1;\n```';
      final balanced = assessTaskComplexity(prompt: prompt, threshold: 2);
      final strong = assessTaskComplexity(prompt: prompt, threshold: 1);

      expect(balanced.score, strong.score);
      expect(balanced.isComplex, isTrue);
      expect(strong.isComplex, isTrue);
      expect(
        assessTaskComplexity(
          prompt: prompt,
          threshold: SettingsRepository.autoModelMaxThreshold,
        ).isComplex,
        isFalse,
      );
    });
  });

  group('automatic model choice', () {
    Future<AutoModelSelection?> resolve({
      String selection = 'yes',
      String strong = _strong,
      String cheap = _cheap,
      String decideModel = _decide,
      AutoModelDecideMode decideMode = AutoModelDecideMode.off,
      AutoModelDecider? decide,
      ModelCatalogState? catalog,
      int score = 0,
      List<String> requiredMimeTypes = const [],
      Map<String, String?>? extra,
    }) {
      final values = <String, String?>{
        SettingsRepository.keyAutoModelSelection: selection,
        SettingsRepository.keyAutoModelStrong: strong,
        SettingsRepository.keyAutoModelCheap: cheap,
        SettingsRepository.keyAutoModelDecide: decideModel,
        SettingsRepository.keyAutoModelDecideMode: decideMode.settingValue,
        ...?extra,
      };
      return resolveAutoModel(
        readSetting: (key) async => values[key],
        catalog: catalog ?? _catalog(),
        defaultModel: _default,
        assessment: assessTaskComplexity(
          prompt: 'task',
          threshold: SettingsRepository.autoModelDefaultThreshold,
        ).copyWithScore(score),
        prompt: 'task',
        requiredMimeTypes: requiredMimeTypes,
        decide: decide,
      );
    }

    test('is disabled unless the user enables it', () async {
      expect(await resolve(selection: ''), isNull);
      expect(await resolve(selection: 'no'), isNull);
    });

    test('an empty strong model disables the choice', () async {
      expect(await resolve(strong: ''), isNull);
    });

    test('routine requests use the cheap model', () async {
      final choice = await resolve(score: 0);

      expect(choice?.model, _cheap);
      expect(choice?.strong, isFalse);
    });

    test('complex requests use the strong model', () async {
      final choice = await resolve(score: 2);

      expect(choice?.model, _strong);
      expect(choice?.strong, isTrue);
    });

    test('an empty cheap model falls back to the default model', () async {
      final choice = await resolve(cheap: '', score: 0);

      expect(choice?.model, _default);
    });

    test('a strong model without tool calling is not chosen', () async {
      final choice = await resolve(
        score: 2,
        catalog: _catalog(strongTools: false),
      );

      expect(choice, isNull);
    });

    test(
      'a cheap model without tool calling falls back to the default',
      () async {
        final choice = await resolve(
          score: 0,
          catalog: _catalog(cheapTools: false),
        );

        expect(choice?.model, _default);
      },
    );

    test(
      'the default model is checked when both cheap and default are used',
      () async {
        final choice = await resolve(
          cheap: '',
          score: 0,
          catalog: _catalog(defaultTools: false),
        );

        expect(choice, isNull);
      },
    );

    test(
      'the same cheap and strong model is used instead of the default',
      () async {
        final choice = await resolve(strong: _cheap, score: 2);

        expect(choice?.model, _cheap);
        expect(choice?.strong, isTrue);
      },
    );

    test('a model that cannot accept the attachment is not chosen', () async {
      final choice = await resolve(
        score: 2,
        requiredMimeTypes: ['image/png'],
        catalog: _catalog(cheapImage: true, strongImage: false),
      );

      // По сложности нужна сильная модель, но картинку она не принимает.
      expect(choice?.model, _cheap);
      expect(choice?.strong, isFalse);
    });

    test(
      'an attachment blocks the choice when no configured model accepts it',
      () async {
        final choice = await resolve(
          score: 2,
          requiredMimeTypes: ['image/png'],
          catalog: _catalog(
            cheapImage: false,
            strongImage: false,
            defaultImage: false,
          ),
        );

        expect(choice, isNull);
      },
    );

    test(
      'the default model accepts the attachment when cheap is empty',
      () async {
        final choice = await resolve(
          cheap: '',
          score: 2,
          requiredMimeTypes: ['image/png'],
          catalog: _catalog(
            cheapImage: false,
            strongImage: false,
            defaultImage: true,
          ),
        );

        expect(choice?.model, _default);
      },
    );

    test('off mode never calls the decide model', () async {
      var calls = 0;
      final choice = await resolve(
        score: 1,
        decideMode: AutoModelDecideMode.off,
        decide: (request) async {
          calls++;
          return const LlmDecision(value: true);
        },
      );

      expect(calls, 0);
      expect(choice?.model, _cheap);
    });

    test('balanced mode asks only near the threshold', () async {
      var calls = 0;
      const decision = LlmDecision(value: true);
      Future<LlmDecision?> decide(LlmDecisionRequest _) async {
        calls++;
        return decision;
      }

      final clear = await resolve(
        score: 0,
        decideMode: AutoModelDecideMode.balanced,
        decide: decide,
      );
      final ambiguous = await resolve(
        score: 1,
        decideMode: AutoModelDecideMode.balanced,
        decide: decide,
      );

      expect(clear?.model, _cheap);
      expect(ambiguous?.model, _strong);
      expect(calls, 1);
    });

    test('generous mode asks on every Auto turn', () async {
      var calls = 0;
      final choice = await resolve(
        score: 0,
        decideMode: AutoModelDecideMode.generous,
        decide: (request) async {
          calls++;
          return const LlmDecision(value: true);
        },
      );

      expect(calls, 1);
      expect(choice?.model, _strong);
    });

    test('the decide model can override the heuristic', () async {
      final strong = await resolve(
        score: 1,
        decideMode: AutoModelDecideMode.balanced,
        decide: (request) async => const LlmDecision(value: true),
      );
      final cheap = await resolve(
        score: 2,
        decideMode: AutoModelDecideMode.balanced,
        decide: (request) async => const LlmDecision(value: false),
      );

      expect(strong?.model, _strong);
      expect(cheap?.model, _cheap);
    });

    test('a decide error keeps the heuristic choice', () async {
      final choice = await resolve(
        score: 0,
        decideMode: AutoModelDecideMode.generous,
        decide: (request) async => throw StateError('decide failed'),
      );

      expect(choice?.model, _cheap);
    });

    test('an unusable decide model is not called', () async {
      var calls = 0;
      final choice = await resolve(
        score: 0,
        decideMode: AutoModelDecideMode.generous,
        catalog: _catalog(decideDecisions: false),
        decide: (request) async {
          calls++;
          return const LlmDecision(value: true);
        },
      );

      expect(calls, 0);
      expect(choice?.model, _cheap);
    });

    test('an empty decide model is not called', () async {
      var calls = 0;
      final choice = await resolve(
        score: 0,
        decideModel: '',
        decideMode: AutoModelDecideMode.generous,
        decide: (request) async {
          calls++;
          return const LlmDecision(value: true);
        },
      );

      expect(calls, 0);
      expect(choice?.model, _cheap);
    });
  });
}

/// Удобная копия оценки с другим счётом: тесты проверяют решение, а не
/// повторный разбор текста.
extension on TaskComplexityAssessment {
  TaskComplexityAssessment copyWithScore(int score) => TaskComplexityAssessment(
    score: score,
    threshold: threshold,
    reasons: const [],
  );
}
