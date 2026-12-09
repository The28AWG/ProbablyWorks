import 'dart:async';
import 'dart:convert';

import 'package:openrouter/openrouter.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/util/redactor.dart';
import 'package:pw_agent/core/util/text_clip.dart';
import 'package:pw_agent/providers/ai/llm_port.dart' hide ReasoningEffort;
import 'package:pw_agent/providers/ai/llm_retry.dart';
import 'package:pw_agent/providers/ai/reasoning.dart' as reasoning;
import 'package:pw_agent/providers/ai/text_tool_call_parser.dart';
import 'package:pw_agent/providers/ai/think_tag_parser.dart';

/// Стабильный id провайдера в настройках и API.
const String openRouterProviderId = 'openrouter';

/// Описание OpenRouter для каталога и интерфейса.
const openRouterDescriptor = LlmProviderDescriptor(
  id: openRouterProviderId,
  label: 'OpenRouter',
  requiresApiKey: true,
  supportsApiKey: true,
  supportsBaseUrl: true,
  supportsKeyInfo: true,
  apiKeyExample: 'sk-or-...',
);

/// Адаптер OpenRouter к порту [LlmProvider]. Настройки читаются при каждом
/// вызове, поэтому смена ключа или адреса в Settings действует сразу.
///
/// Если провайдер модели не разобрал tool call, OpenRouter оставляет разметку
/// в `content`. Её забирает [TextToolCallParser] и кладёт в [LlmCompleted.toolCalls].
/// Рассуждения не разбираются: вызов из `<think>` исполнять нельзя.
class OpenRouterLlmProvider implements LlmProvider, LlmDecisionProvider {
  OpenRouterLlmProvider({required this.readConfig, this.clientFactory});

  final Future<LlmProviderConfig> Function() readConfig;

  /// Подмена клиента в тестах: транспорт OpenRouter недоступен снаружи.
  final OpenRouter Function(LlmProviderConfig config)? clientFactory;

  static const _appTitle = 'ProbablyWorks';

  @override
  List<LlmProviderDescriptor> get providers => const [openRouterDescriptor];

  OpenRouter _clientOf(LlmProviderConfig config) {
    final key = config.apiKey;
    if (key == null || key.isEmpty) {
      throw const LlmFailure('OpenRouter API key is not set');
    }
    final factory = clientFactory;
    if (factory != null) return factory(config);
    return OpenRouter(
      apiKey: key,
      baseUrl: config.baseUrl,
      appTitle: _appTitle,
      appCategories: 'cli-agent',
    );
  }

  /// Корень хоста OpenRouter для запросов, у которых версия API своя.
  ///
  /// `v1` и `alpha` — версии API, а не часть хоста: чат живёт по
  /// `/api/v1/chat/completions`, Decisions — по `/api/alpha/decisions`.
  /// Обычный клиент собран с базой `/api/v1`, поэтому для Decisions baseUrl
  /// откатывается до корня. Пользовательский baseUrl может быть прокси,
  /// поэтому отрезаем только известный суффикс `/api/v1`, а не фиксируем хост.
  static String _apiRoot(String? baseUrl) {
    const defaultRoot = 'https://openrouter.ai';
    final raw = (baseUrl == null || baseUrl.isEmpty)
        ? '$defaultRoot/api/v1'
        : baseUrl;
    return raw.replaceFirst(RegExp(r'/api/v1/?$'), '');
  }

  /// Настройки без сети: ключ, адрес и маска.
  @override
  Future<List<LlmProviderStatus>> configStatuses() async {
    final config = await readConfig();
    return [_statusOf(config)];
  }

  /// Проверка ключа запросом метаданных. Список моделей ключ не
  /// подтверждает: он публичный.
  @override
  Future<List<LlmProviderStatus>> statuses() async {
    final config = await readConfig();
    final base = _statusOf(config, checkedAt: DateTime.now());
    if (!config.enabled) return [base];
    if (!config.hasApiKey) {
      return [base.copyWith(error: 'OpenRouter API key is not set')];
    }
    final client = _clientOf(config);
    try {
      final key = (await client.apiKeys.getCurrentKeyMetadata()).data;
      return [
        base.copyWith(
          available: true,
          keyInfo: LlmKeyInfo(
            label: key.label,
            usage: key.usage.toDouble(),
            limit: key.limit?.toDouble(),
            limitRemaining: key.limitRemaining?.toDouble(),
            limitReset: key.limitReset,
            isFreeTier: key.isFreeTier,
            // Строка ISO 8601 в UTC; пустая или неразобранная дата
            // трактуется как бессрочный ключ.
            expiresAt: DateTime.tryParse(key.expiresAt ?? ''),
          ),
        ),
      ];
    } on Object catch (error) {
      return [base.copyWith(error: _messageOf(error))];
    } finally {
      client.close();
    }
  }

  LlmProviderStatus _statusOf(
    LlmProviderConfig config, {
    DateTime? checkedAt,
  }) => LlmProviderStatus(
    id: openRouterProviderId,
    enabled: config.enabled,
    baseUrl: config.baseUrl,
    apiKeySet: config.hasApiKey,
    apiKeyTail: config.apiKeyTail,
    checkedAt: checkedAt,
  );

  @override
  Stream<LlmEvent> stream(LlmRequest request) async* {
    final config = await readConfig();
    final client = _clientOf(config);
    final accumulated = <int, _PartialToolCall>{};
    final thinkTags = ThinkTagParser();
    final textCalls = request.tools.isEmpty
        ? null
        : TextToolCallParser(request.tools);
    String? finishReason;
    LlmUsage? usage;
    // Провайдер обязан прислать finish_reason. Если поток закончился после
    // текста, но без него, соединение оборвалось между чанками: это транспортная
    // ошибка, а не пустой ответ.
    var receivedContent = false;

    List<LlmEvent> show(LlmEvent event) {
      final parser = textCalls;
      if (parser == null || event is! LlmTextDelta) return [event];
      // List инвариантен: куски текста нельзя вернуть как List<LlmEvent> напрямую.
      return [for (final piece in parser.add(event.text)) piece];
    }

    try {
      await for (final response in client.chat.sendStream(
        body: _toRequest(request),
      )) {
        final chunk = response.data;
        final usageValue = chunk.usage;
        if (usageValue != null) {
          usage = LlmUsage(
            promptTokens: usageValue.promptTokens,
            completionTokens: usageValue.completionTokens,
            cachedPromptTokens: usageValue.promptTokensDetails?.cachedTokens,
            cacheWritePromptTokens:
                usageValue.promptTokensDetails?.cacheWriteTokens,
          );
        }
        for (final choice in chunk.choices) {
          final delta = choice.delta;
          final reasoning = delta.reasoning;
          if (reasoning != null && reasoning.isNotEmpty) {
            receivedContent = true;
            yield LlmReasoningDelta(reasoning);
          }
          final text = delta.content;
          if (text != null && text.isNotEmpty) {
            receivedContent = true;
            for (final event in thinkTags.add(text)) {
              for (final piece in show(event)) {
                yield piece;
              }
            }
          }
          for (final call in delta.toolCalls ?? const <ChatStreamToolCall>[]) {
            receivedContent = true;
            accumulated.putIfAbsent(call.indexValue, _PartialToolCall.new)
              ..id ??= call.id
              ..name ??= call.function?.nameValue
              ..arguments.write(call.function?.arguments ?? '');
          }
          if (choice.finishReason != null) {
            finishReason = choice.finishReason!.name;
          }
        }
      }
    } on OpenRouterException catch (error, stack) {
      Error.throwWithStackTrace(llmFailureOf(error), stack);
    } on Exception catch (error, stack) {
      // Включая обрыв сокета, TLS-рукопожатие, таймаут и битый SSE-кадр:
      // провайдер не обязан перечислять все способы, которыми сеть может
      // оборвать ответ. Ловим именно Exception: программные ошибки (Error)
      // должны всплывать как есть, а не выглядеть отказом провайдера.
      Error.throwWithStackTrace(llmFailureOfTransport(error), stack);
    } finally {
      client.close();
    }

    if (finishReason == null && receivedContent) {
      throw const LlmFailure(
        'OpenRouter stream ended before completion',
        retryable: true,
      );
    }

    for (final event in thinkTags.flush()) {
      for (final piece in show(event)) {
        yield piece;
      }
    }
    if (textCalls != null) {
      for (final piece in textCalls.flush()) {
        yield piece;
      }
    }
    final structured = [
      for (final index in accumulated.keys.toList()..sort())
        LlmToolCall(
          id: accumulated[index]!.id ?? 'call_$index',
          name: accumulated[index]!.name ?? '',
          arguments: accumulated[index]!.arguments.toString(),
        ),
    ];
    final calls = mergeToolCalls(structured, textCalls?.calls ?? const []);
    yield LlmCompleted(
      finishReason: finishReason,
      toolCalls: calls,
      usage: usage,
    );
  }

  @override
  bool supportsDecisions(String modelId) => true;

  @override
  Future<LlmDecision> decide(LlmDecisionRequest request) async {
    final config = await readConfig();
    // `alpha` — версия API, как `v1` у чата. Путь Decisions (`/api/alpha/...`)
    // уже содержит версию, а baseUrl обычного клиента — `/api/v1`. Поэтому
    // для этого запроса берём клиент с корневым адресом и вызываем
    // сгенерированный alphaDecisions с его собственным путём.
    final client = _clientOf(
      LlmProviderConfig(
        enabled: config.enabled,
        baseUrl: _apiRoot(config.baseUrl),
        apiKey: config.apiKey,
      ),
    );
    try {
      final response = await client.alphaDecisions.create(
        body: DecisionsRequest(
          model: request.model,
          state: DecisionsRequestStateValue.string(value: request.state),
          questions: {
            'complex': DecisionsRequestQuestionsValueValue.choice(
              value: DecisionsChoiceQuestion(
                type: DecisionsChoiceQuestionTypeValue.choice,
                instructions: DecisionsChoiceQuestionInstructionsValue.string(
                  value: request.question,
                ),
                criteria: {
                  'yes': DecisionsChoiceQuestionCriteriaValueValue.string(
                    value: request.yesCriteria,
                  ),
                  'no': DecisionsChoiceQuestionCriteriaValueValue.string(
                    value: request.noCriteria,
                  ),
                },
              ),
            ),
          },
        ),
      );
      final rawAnswer = response.answers['complex']?.toJson();
      if (rawAnswer is! Map) {
        throw const LlmFailure('decide model returned no answer');
      }
      final answer = Map<String, dynamic>.from(rawAnswer);
      if (answer['type'] != 'choice') {
        throw const LlmFailure('decide model returned no choice');
      }
      final choice = '${answer['choice'] ?? ''}';
      final value = switch (choice.toLowerCase()) {
        'yes' || 'true' || 'strong' => true,
        'no' || 'false' || 'cheap' => false,
        _ => throw LlmFailure('decide model returned unknown choice: $choice'),
      };
      return LlmDecision(
        value: value,
        confidence: switch (answer['confidence']) {
          final num confidence => confidence.toDouble(),
          _ => null,
        },
        usage: LlmUsage(
          promptTokens: response.usage.inputTokens,
          completionTokens: response.usage.outputTokens,
        ),
        costUsd: response.usage.cost?.toDouble(),
      );
    } on OpenRouterException catch (error, stack) {
      Error.throwWithStackTrace(llmFailureOf(error), stack);
    } on Exception catch (error, stack) {
      Error.throwWithStackTrace(llmFailureOfTransport(error), stack);
    } finally {
      client.close();
    }
  }

  @override
  Future<List<LlmModelInfo>> listModels() async {
    final config = await readConfig();
    final client = _clientOf(config);
    try {
      final response = await client.models.list(
        outputModalities: 'text,decisions',
      );
      return [
        for (final model in response.data)
          LlmModelInfo(
            id: model.id,
            name: model.nameValue,
            contextLength: model.contextLength,
            supportsTools: model.supportedParameters.contains(Parameter.tools),
            supportsChat: model.architecture.outputModalities.contains(
              OutputModality.text,
            ),
            supportsDecisions: model.architecture.outputModalities.contains(
              OutputModality.decisions,
            ),
            promptPrice: model.pricing.prompt,
            completionPrice: model.pricing.completion,
            created: model.created,
            inputModalities: [
              for (final modality in model.architecture.inputModalities)
                if (modality != InputModality.unknown_) modality.name,
            ],
            reasoning: _reasoningCapabilityOf(model),
          ),
      ];
    } on OpenRouterException catch (error, stack) {
      Error.throwWithStackTrace(llmFailureOf(error), stack);
    } on Exception catch (error, stack) {
      Error.throwWithStackTrace(llmFailureOfTransport(error), stack);
    } finally {
      client.close();
    }
  }

  ChatRequest _toRequest(LlmRequest request) => ChatRequest(
    model: request.model,
    // Request-level cache_control: OpenRouter ставит breakpoint на последний
    // блок запроса. Замер (test/live/openrouter_cache_live_test.dart) показал,
    // что попадания между шагами есть только тогда, когда последний блок
    // предыдущего шага совпадает с префиксом следующего.
    cacheControl: request.promptCaching
        ? const AnthropicCacheControlDirective(
            type: AnthropicCacheControlDirectiveTypeValue.ephemeral,
          )
        : null,
    messages: [for (final m in request.messages) openRouterMessageOf(m)],
    tools: request.tools.isEmpty
        ? null
        : [for (final t in request.tools) _toTool(t)],
    maxTokens: request.maxTokens,
    temperature: request.temperature,
    reasoning: request.reasoning == null
        ? null
        : ChatRequestReasoningValue(
            effort: _openRouterEffort(request.reasoning!),
          ),
  );

  ChatFunctionTool _toTool(LlmToolSpec spec) => ChatFunctionTool.function(
    value: ChatFunctionToolFunctionFunction(
      type: ChatFunctionToolFunctionFunctionTypeValue.function,
      function: ChatFunctionToolFunctionFunctionFunctionValue(
        nameValue: spec.name,
        description: spec.description,
        parameters: spec.parameters,
      ),
    ),
  );
}

/// Возможности рассуждений из метаданных OpenRouter.
///
/// `reasoning == null` у OpenRouter означает и «модель не умеет», и
/// «динамический роутер». Второй случай отличается по `supported_parameters`:
/// если там есть reasoning, возможности считаем известными, но список уровней
/// неизвестным.
LlmReasoningCapability _reasoningCapabilityOf(Model model) {
  final value = model.reasoning;
  if (value != null) {
    return LlmReasoningCapability(
      supported: true,
      efforts: [
        for (final effort
            in value.supportedEfforts ?? const <ReasoningEffort?>[])
          if (effort != null && effort != ReasoningEffort.unknown_)
            _reasoningEffortOf(effort),
      ].whereType<reasoning.ReasoningEffort>().toList(),
      defaultEffort: _reasoningEffortOf(value.defaultEffort),
      mandatory: value.mandatory,
      supportsMaxTokens: value.supportsMaxTokens ?? false,
    );
  }
  final canReason = model.supportedParameters.any(
    (parameter) =>
        parameter == Parameter.reasoning ||
        parameter == Parameter.reasoningEffort ||
        parameter == Parameter.includeReasoning,
  );
  return LlmReasoningCapability(
    supported: canReason,
    efforts: canReason ? null : const [],
  );
}

/// OpenRouter reasoning effort → доменный уровень. Неизвестное значение
/// отбрасывается: лучше не показывать уровень, чем отправить мусор.
reasoning.ReasoningEffort? _reasoningEffortOf(ReasoningEffort? effort) =>
    switch (effort) {
      ReasoningEffort.none => reasoning.ReasoningEffort.none,
      ReasoningEffort.minimal => reasoning.ReasoningEffort.minimal,
      ReasoningEffort.low => reasoning.ReasoningEffort.low,
      ReasoningEffort.medium => reasoning.ReasoningEffort.medium,
      ReasoningEffort.high => reasoning.ReasoningEffort.high,
      ReasoningEffort.xhigh => reasoning.ReasoningEffort.xhigh,
      ReasoningEffort.max => reasoning.ReasoningEffort.max,
      ReasoningEffort.unknown_ || null => null,
    };

/// Доменный уровень → enum OpenRouter для тела запроса.
ChatRequestReasoningValueEffortValue _openRouterEffort(
  reasoning.ReasoningEffort effort,
) => switch (effort) {
  reasoning.ReasoningEffort.none => ChatRequestReasoningValueEffortValue.none,
  reasoning.ReasoningEffort.minimal =>
    ChatRequestReasoningValueEffortValue.minimal,
  reasoning.ReasoningEffort.low => ChatRequestReasoningValueEffortValue.low,
  reasoning.ReasoningEffort.medium =>
    ChatRequestReasoningValueEffortValue.medium,
  reasoning.ReasoningEffort.high => ChatRequestReasoningValueEffortValue.high,
  reasoning.ReasoningEffort.xhigh => ChatRequestReasoningValueEffortValue.xhigh,
  reasoning.ReasoningEffort.max => ChatRequestReasoningValueEffortValue.max,
};

/// Сообщение порта → сообщение OpenRouter. Файлы уходят частями content (base64 data URL).
ChatMessages openRouterMessageOf(LlmMessage message) => switch (message.role) {
  LlmRole.system => ChatMessages.system(
    value: ChatSystemMessage(
      role: ChatSystemMessageRoleValue.system,
      content: ChatSystemMessageContentValue.string(value: message.content),
    ),
  ),
  LlmRole.user => ChatMessages.user(
    value: ChatUserMessage(
      role: ChatUserMessageRoleValue.user,
      content: message.files.isEmpty
          ? ChatUserMessageContentValue.string(value: message.content)
          : ChatUserMessageContentValue.list(
              value: [
                if (message.content.isNotEmpty)
                  ChatContentItems.text(
                    value: ChatContentText(
                      text: message.content,
                      type: ChatContentTextTypeValue.text,
                    ),
                  ),
                for (final file in message.files) _filePartOf(file),
              ],
            ),
    ),
  ),
  LlmRole.assistant => ChatMessages.assistant(
    value: ChatAssistantMessage(
      role: ChatAssistantMessageRoleValue.assistant,
      content: message.content.isEmpty
          ? null
          : ChatAssistantMessageContentValue.string(value: message.content),
      toolCalls: message.toolCalls.isEmpty
          ? null
          : [
              for (final call in message.toolCalls)
                ChatToolCall(
                  id: call.id,
                  type: ChatToolCallTypeValue.function,
                  function: ChatToolCallFunctionValue(
                    nameValue: call.name,
                    arguments: call.arguments,
                  ),
                ),
            ],
    ),
  ),
  LlmRole.tool => ChatMessages.tool(
    value: ChatToolMessage(
      role: ChatToolMessageRoleValue.tool,
      toolCallId: message.toolCallId ?? '',
      content: ChatToolMessageContentValue.string(value: message.content),
    ),
  ),
};

/// Файл → часть content: изображение как image_url, аудио и видео — свои
/// типы, остальное как file (PDF и т.п.). Всё в data URL.
ChatContentItems _filePartOf(LlmFilePart file) {
  final dataUrl = 'data:${file.mimeType};base64,${base64Encode(file.bytes)}';
  if (file.isImage) {
    return ChatContentItems.imageUrl(
      value: ChatContentImage(
        imageUrl: ChatContentImageImageUrlValue(url: dataUrl),
        type: ChatContentImageTypeValue.imageUrl,
      ),
    );
  }
  if (file.mimeType.startsWith('audio/')) {
    return ChatContentItems.inputAudio(
      value: ChatContentAudio(
        inputAudio: ChatContentAudioInputAudioValue(
          data: base64Encode(file.bytes),
          format: _audioFormat(file.mimeType),
        ),
        type: ChatContentAudioTypeValue.inputAudio,
      ),
    );
  }
  if (file.mimeType.startsWith('video/')) {
    return ChatContentItems.videoUrl(
      value: ChatContentVideo(
        type: ChatContentVideoTypeValue.videoUrl,
        videoUrl: ChatContentVideoInput(url: dataUrl),
      ),
    );
  }
  return ChatContentItems.file(
    value: ChatContentFile(
      file: ChatContentFileFileValue(fileData: dataUrl, filename: file.name),
      type: ChatContentFileTypeValue.file,
    ),
  );
}

/// MIME-тип аудио → формат, который понимает OpenRouter.
String _audioFormat(String mimeType) {
  final subtype = mimeType.split('/').last;
  return switch (subtype) {
    'mpeg' || 'mp3' => 'mp3',
    'wav' || 'x-wav' => 'wav',
    'flac' || 'x-flac' => 'flac',
    'ogg' => 'ogg',
    'mp4' || 'm4a' || 'x-m4a' => 'm4a',
    'webm' => 'webm',
    _ => subtype,
  };
}

/// Ошибка OpenRouter → типизированная [LlmFailure]. Модель, которой нет на сервере, отдаётся с 404.
/// Причину от сервера (поле `error.message` в теле ответа) добавляем к тексту, очищая секреты.
LlmFailure llmFailureOf(OpenRouterException error) {
  final status = error.statusCode;
  final detail = _serverDetail(error.body);
  final message = detail == null
      ? error.message
      : '${error.message}: ${Redactor.redact(detail)}';
  final lower = message.toLowerCase();
  final contextExceeded =
      lower.contains('context') &&
      (lower.contains('length') || lower.contains('maximum'));
  final retryable = status == 429 || (status != null && status >= 500);
  return LlmFailure(
    message,
    statusCode: status,
    retryable: retryable,
    contextLengthExceeded: contextExceeded,
    modelNotFound: status == 404,
    // 429 обычно несёт срок, раньше которого повтор бессмысленен.
    retryAfter: retryAfterFromHeaders(error.headers),
  );
}

/// Текст причины из JSON-тела ошибки. Если тело не JSON (например, страница прокси), берём его начало.
String? _serverDetail(String? body) {
  if (body == null || body.trim().isEmpty) return null;
  try {
    final decoded = jsonDecode(body);
    if (decoded is Map && decoded['error'] is Map) {
      final message = (decoded['error'] as Map)['message'];
      if (message is String && message.isNotEmpty) return message;
    }
    return null;
  } on FormatException {
    return TextClip.headTail(
      body.replaceAll(RegExp(r'\s+'), ' ').trim(),
      maxChars: 160,
    );
  }
}

/// Текст ошибки для статуса: типизированная причина без секретов.
String _messageOf(Object error) => switch (error) {
  final LlmFailure failure => failure.message,
  final OpenRouterException exception => llmFailureOf(exception).message,
  _ => llmFailureOfTransport(error).message,
};

class _PartialToolCall {
  String? id;
  String? name;
  final StringBuffer arguments = StringBuffer();
}
