import 'dart:convert';

import 'package:pw_agent/agent/dictation/dictation_editor_service.dart';
import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/app_database.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:test/test.dart';

/// Скриптованный LLM: каждый вызов отдаёт очередной ответ.
class _EditorLlm extends LlmProviderBase {
  _EditorLlm() : super(const LlmProviderDescriptor(id: 'test', label: 'Test'));

  final script = <List<LlmEvent>>[];
  final requests = <LlmRequest>[];

  @override
  Stream<LlmEvent> stream(LlmRequest request) {
    // Сохраняем снимок сообщений: сервис дописывает ответы в тот же список.
    requests.add(
      LlmRequest(
        model: request.model,
        messages: List.unmodifiable(request.messages),
        tools: request.tools,
        maxTokens: request.maxTokens,
        temperature: request.temperature,
        reasoning: request.reasoning,
        promptCaching: request.promptCaching,
      ),
    );
    return Stream.fromIterable(script.removeAt(0));
  }

  @override
  Future<List<LlmModelInfo>> listModels() async => const [];
}

LlmToolCall _patch(
  List<Map<String, Object?>> operations, {
  String kind = 'edit',
  String summary = '',
  String id = 'p1',
}) => LlmToolCall(
  id: id,
  name: DictationEditorService.applyPatchName,
  arguments: jsonEncode({
    'kind': kind,
    'summary': summary,
    'operations': operations,
  }),
);

void main() {
  late AppDatabase db;
  late SettingsRepository settings;
  late _EditorLlm llm;
  late DictationEditorService editor;

  setUp(() async {
    db = openInMemoryDatabase();
    settings = SettingsRepository(db);
    await settings.preload();
    await settings.write(SettingsRepository.keyDefaultModel, 'fake/model');
    llm = _EditorLlm();
    editor = DictationEditorService(settings, llm);
  });

  tearDown(() => db.close());

  test('appends normalized speech to the draft', () async {
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch(
            [
              {'op': 'append', 'text': 'Как дела?'},
            ],
            kind: 'dictate',
            summary: 'Добавлено',
          ),
        ],
      ),
    ]);

    final result = await editor.edit(
      text: 'Привет',
      transcript: 'эээ как дела',
    );

    expect(result.changed, isTrue);
    expect(result.text, 'Привет Как дела?');
    expect(result.decision.kind, DictationEditKind.dictate);
    expect(result.decision.summary, 'Добавлено');
    // Успешный патч не требует второго обращения к модели.
    expect(llm.requests, hasLength(1));
  });

  test('replaces an earlier assumption and keeps undone history', () async {
    final undone = DictationDecision(
      id: 'd0',
      rawText: 'однажды в эээ пору',
      kind: DictationEditKind.dictate,
      status: DictationEditStatus.undone,
      createdAt: DateTime.utc(2026, 12, 6),
      summary: 'Дополнено по контексту',
    );
    final applied = DictationDecision(
      id: 'd1',
      rawText: 'однажды в зимнюю пору',
      kind: DictationEditKind.edit,
      status: DictationEditStatus.applied,
      createdAt: DateTime.utc(2026, 12, 6, 0, 1),
      summary: 'Исправлено',
    );
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'replace', 'old': 'студёную зимнюю', 'new': 'летнюю'},
          ], summary: 'Исправлено'),
        ],
      ),
    ]);

    final result = await editor.edit(
      text: 'Однажды в студёную зимнюю пору',
      transcript: 'эээ нет это была летняя пора',
      decisions: [undone, applied],
      previousText: 'Однажды в пору',
    );

    expect(result.text, 'Однажды в летнюю пору');
    expect(llm.requests, hasLength(1));
    final prompt = llm.requests.first.messages.last.content;
    expect(prompt, contains('[undone] dictate'));
    expect(prompt, contains('[applied] edit'));
    expect(prompt, contains('Однажды в пору'));
  });

  test('an invalid patch is reported to the model and retried', () async {
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'replace', 'old': 'missing', 'new': 'text'},
          ]),
        ],
      ),
    ]);
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'append', 'text': 'мир'},
          ], summary: 'Добавлено'),
        ],
      ),
    ]);

    final result = await editor.edit(text: 'Привет', transcript: 'мир');

    expect(result.text, 'Привет мир');
    expect(llm.requests, hasLength(2));
    final toolResult = llm.requests[1].messages.last;
    expect(toolResult.role, LlmRole.tool);
    expect(toolResult.content, contains('not found'));
  });

  test('no tool call leaves the draft unchanged', () async {
    llm.script.add([const LlmCompleted()]);

    final result = await editor.edit(text: 'Привет', transcript: 'эээ');

    expect(result.changed, isFalse);
    expect(result.text, 'Привет');
    expect(result.decision.kind, DictationEditKind.noop);
  });

  test('an empty patch does not change the draft or retry', () async {
    llm.script.add([
      LlmCompleted(
        toolCalls: [_patch(const [], kind: 'noop', summary: 'Нечего менять')],
      ),
    ]);

    final result = await editor.edit(text: 'Привет', transcript: 'эээ');

    expect(result.changed, isFalse);
    expect(result.text, 'Привет');
    expect(result.decision.kind, DictationEditKind.noop);
    expect(result.decision.summary, 'Нечего менять');
    expect(llm.requests, hasLength(1));
  });

  test('a draft over the limit is rejected before the model request', () async {
    await expectLater(
      editor.edit(
        text: 'x' * (DictationEditLimits.maxTextChars + 1),
        transcript: 'привет',
      ),
      throwsA(
        isA<SpeechException>().having(
          (error) => error.code,
          'code',
          'edit_too_large',
        ),
      ),
    );
    expect(llm.requests, isEmpty);
  });

  test('a missing model rejects the edit', () async {
    await settings.write(SettingsRepository.keyDefaultModel, null);

    await expectLater(
      editor.edit(text: 'Привет', transcript: 'мир'),
      throwsA(
        isA<SpeechException>().having(
          (error) => error.code,
          'code',
          'edit_unavailable',
        ),
      ),
    );
  });

  test('the dictation model wins over the utility chain', () async {
    await settings.write(SettingsRepository.keyDictationModel, 'fast/model');
    await settings.write(SettingsRepository.keyMemoryModel, 'memory/model');
    await settings.write(SettingsRepository.keyTitleModel, 'title/model');
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'append', 'text': 'мир'},
          ], summary: 'Добавлено'),
        ],
      ),
    ]);

    await editor.edit(text: 'Привет', transcript: 'мир');

    expect(llm.requests.single.model, 'fast/model');
  });

  test('without a dictation model the memory model is used', () async {
    await settings.write(SettingsRepository.keyMemoryModel, 'memory/model');
    await settings.write(SettingsRepository.keyTitleModel, 'title/model');
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'append', 'text': 'мир'},
          ], summary: 'Добавлено'),
        ],
      ),
    ]);

    await editor.edit(text: 'Привет', transcript: 'мир');

    expect(llm.requests.single.model, 'memory/model');
  });

  test('the dictation model keeps its own reasoning level', () async {
    await settings.write(SettingsRepository.keyDictationModel, 'fast/model');
    await settings.write(SettingsRepository.keyDictationReasoning, 'high');
    await settings.write(SettingsRepository.keyMemoryReasoning, 'low');
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'append', 'text': 'мир'},
          ], summary: 'Добавлено'),
        ],
      ),
    ]);

    await editor.edit(text: 'Привет', transcript: 'мир');

    expect(llm.requests.single.reasoning, ReasoningEffort.high);
  });

  test('the default reasoning is used without a dictation model', () async {
    await settings.write(SettingsRepository.keyDefaultReasoning, 'medium');
    llm.script.add([
      LlmCompleted(
        toolCalls: [
          _patch([
            {'op': 'append', 'text': 'мир'},
          ], summary: 'Добавлено'),
        ],
      ),
    ]);

    await editor.edit(text: 'Привет', transcript: 'мир');

    expect(llm.requests.single.reasoning, ReasoningEffort.medium);
  });
}
