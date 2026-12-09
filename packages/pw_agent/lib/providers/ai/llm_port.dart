/// Порт провайдера ИИ. AgentLoop зависит только от этих типов, не от OpenRouter.
library;

import 'dart:typed_data';

import 'package:equatable/equatable.dart';
import 'package:pw_agent/providers/ai/llm_provider_meta.dart';
import 'package:pw_agent/providers/ai/reasoning.dart';

export 'llm_provider_meta.dart';
export 'reasoning.dart';

enum LlmRole { system, user, assistant, tool }

class LlmToolCall {
  const LlmToolCall({
    required this.id,
    required this.name,
    required this.arguments,
  });

  final String id;
  final String name;

  /// Сырой JSON аргументов, как его вернула модель (может быть битым).
  final String arguments;
}

/// Файл, переданный модели содержимым (base64 в адаптере). Путь на диске не передаётся.
class LlmFilePart {
  const LlmFilePart({
    required this.name,
    required this.mimeType,
    required this.bytes,
  });

  final String name;
  final String mimeType;
  final Uint8List bytes;

  bool get isImage => mimeType.startsWith('image/');
}

class LlmMessage {
  const LlmMessage({
    required this.role,
    this.content = '',
    this.toolCalls = const [],
    this.toolCallId,
    this.files = const [],
  });

  const LlmMessage.system(String content)
    : this(role: LlmRole.system, content: content);
  const LlmMessage.user(String content)
    : this(role: LlmRole.user, content: content);

  final LlmRole role;
  final String content;
  final List<LlmToolCall> toolCalls;
  final String? toolCallId;

  /// Файлы пользователя для multimodal-модели (только user-сообщения).
  final List<LlmFilePart> files;
}

class LlmToolSpec {
  const LlmToolSpec({
    required this.name,
    required this.description,
    required this.parameters,
  });

  final String name;
  final String description;

  /// JSON Schema аргументов.
  final Map<String, dynamic> parameters;
}

class LlmRequest {
  const LlmRequest({
    required this.model,
    required this.messages,
    this.tools = const [],
    this.maxTokens,
    this.temperature,
    this.reasoning,
    this.promptCaching = false,
  });

  final String model;
  final List<LlmMessage> messages;
  final List<LlmToolSpec> tools;
  final int? maxTokens;
  final double? temperature;

  /// Уровень рассуждений после разрешения. Null — поле не отправляется,
  /// провайдер решает сам.
  final ReasoningEffort? reasoning;

  /// Просить провайдера кэшировать общий префикс запроса. Имеет смысл только
  /// для запросов хода агента: system-промпт и старая история между шагами
  /// не меняются, а служебные запросы (сводка, заголовок) одноразовые.
  final bool promptCaching;
}

class LlmUsage {
  const LlmUsage({
    required this.promptTokens,
    required this.completionTokens,
    this.cachedPromptTokens,
    this.cacheWritePromptTokens,
  });

  final int promptTokens;
  final int completionTokens;

  /// Сколько токенов запроса провайдер взял из кэша префикса. Null — провайдер
  /// не сообщил это поле: тогда нельзя отличить «кэша нет» от «не сообщено».
  final int? cachedPromptTokens;

  /// Сколько токенов запроса записано в кэш на этом шаге. Вместе с
  /// [cachedPromptTokens] показывает, записался ли префикс и был ли он прочитан.
  final int? cacheWritePromptTokens;
}

sealed class LlmEvent {
  const LlmEvent();
}

final class LlmTextDelta extends LlmEvent {
  const LlmTextDelta(this.text);

  final String text;
}

/// Рассуждения модели (thinking): отдельно от текста ответа. Нет у моделей без рассуждений.
final class LlmReasoningDelta extends LlmEvent {
  const LlmReasoningDelta(this.text);

  final String text;
}

/// Финал ответа: инструменты целиком (чанки аргументов уже склеены), usage, причина.
final class LlmCompleted extends LlmEvent {
  const LlmCompleted({
    this.finishReason,
    this.toolCalls = const [],
    this.usage,
  });

  final String? finishReason;
  final List<LlmToolCall> toolCalls;
  final LlmUsage? usage;
}

class LlmModelInfo {
  const LlmModelInfo({
    required this.id,
    required this.name,
    this.contextLength,
    this.supportsTools = false,
    this.supportsChat = true,
    this.supportsDecisions = false,
    this.promptPrice,
    this.completionPrice,
    this.created,
    this.inputModalities,
    this.reasoning,
  });

  final String id;
  final String name;
  final int? contextLength;
  final bool supportsTools;

  /// Модель можно использовать как обычную чат-модель (output modality text).
  final bool supportsChat;

  /// Модель принимает Decisions-запросы (см. [LlmDecisionProvider]).
  final bool supportsDecisions;
  final String? promptPrice;
  final String? completionPrice;

  /// Время создания модели в OpenRouter (unix, секунды). Null — неизвестно.
  final int? created;

  /// Входные модальности (`text`, `image`, `file`, ...). Null — неизвестно.
  final List<String>? inputModalities;

  /// Возможности рассуждений. Null — провайдер не сообщил.
  final LlmReasoningCapability? reasoning;

  /// Копия модели с заменённым id: реестр добавляет префикс провайдера.
  LlmModelInfo copyWith({
    String? id,
    String? name,
    int? contextLength,
    bool? supportsTools,
    bool? supportsChat,
    bool? supportsDecisions,
    String? promptPrice,
    String? completionPrice,
    int? created,
    List<String>? inputModalities,
    LlmReasoningCapability? reasoning,
  }) => LlmModelInfo(
    id: id ?? this.id,
    name: name ?? this.name,
    contextLength: contextLength ?? this.contextLength,
    supportsTools: supportsTools ?? this.supportsTools,
    supportsChat: supportsChat ?? this.supportsChat,
    supportsDecisions: supportsDecisions ?? this.supportsDecisions,
    promptPrice: promptPrice ?? this.promptPrice,
    completionPrice: completionPrice ?? this.completionPrice,
    created: created ?? this.created,
    inputModalities: inputModalities ?? this.inputModalities,
    reasoning: reasoning ?? this.reasoning,
  );
}

/// Сведения о ключе сервиса: что показывает экран настроек. Все суммы в USD.
/// Вынесены в `llm_provider_meta.dart`; здесь остались только типы порта.

/// Принимает ли модель файл данного типа: `image/*` требует модальность image,
/// `audio/*` — audio, `video/*` — video, остальное — file.
/// Неизвестные модальности (null) означают «не принимает»: лучше отказать, чем отправить зря.
bool acceptsFileType(List<String>? modalities, String mimeType) {
  if (modalities == null) return false;
  final needed = mimeType.startsWith('image/')
      ? 'image'
      : mimeType.startsWith('audio/')
      ? 'audio'
      : mimeType.startsWith('video/')
      ? 'video'
      : 'file';
  return modalities.contains(needed);
}

/// Выбранная модель с деталями, сохранённая в БД. Показывается до загрузки каталога.
class SavedModel extends Equatable {
  const SavedModel({
    required this.id,
    required this.name,
    this.contextLength,
    this.supportsTools = false,
    this.inputModalities,
    this.reasoning,
  });

  final String id;
  final String name;
  final int? contextLength;
  final bool supportsTools;

  /// Входные модальности; null — модель ещё не описана каталогом.
  final List<String>? inputModalities;

  /// Возможности рассуждений; null — каталог их ещё не описал.
  final LlmReasoningCapability? reasoning;

  @override
  List<Object?> get props => [
    id,
    name,
    contextLength,
    supportsTools,
    inputModalities,
    reasoning,
  ];
}

abstract interface class LlmProvider {
  /// Провайдеры, которые обслуживает этот экземпляр.
  ///
  /// Обычный адаптер возвращает один дескриптор, [LlmProviderRegistry] —
  /// все зарегистрированные. Общие слои читают отсюда id, подписи и префиксы.
  List<LlmProviderDescriptor> get providers;

  /// Стрим ответа. Ошибки выбрасываются как [LlmFailure] (см. core/error).
  ///
  /// Провайдер не повторяет запрос сам: он только помечает ошибку
  /// [LlmFailure.retryable] и, если сервер прислал срок, заполняет
  /// [LlmFailure.retryAfter]. Паузы, лимит попыток и транспортную
  /// классификацию выполняет общий `LlmRetryRunner`
  /// (`providers/ai/llm_retry.dart`).
  Stream<LlmEvent> stream(LlmRequest request);

  /// Список моделей провайдера в его локальных id (без префикса).
  Future<List<LlmModelInfo>> listModels();

  /// Настройки без обращения к сети: включённость, адрес, наличие ключа.
  /// Нужны каталогу и настройкам до первой проверки.
  Future<List<LlmProviderStatus>> configStatuses();

  /// Проверка доступности и статуса. Ошибки возвращаются в
  /// [LlmProviderStatus.error], метод не бросает: один недоступный провайдер
  /// не должен ломать статусы остальных.
  Future<List<LlmProviderStatus>> statuses();
}

/// Вопрос к decide-модели: бинарное решение по тексту [state].
///
/// Провайдер сам решает, как передать вопрос: OpenRouter использует
/// Decisions API с вариантами `yes`/`no`. [question] и критерии должны быть
/// короткими: это служебный запрос перед основным ходом.
final class LlmDecisionRequest {
  const LlmDecisionRequest({
    required this.model,
    required this.state,
    required this.question,
    required this.yesCriteria,
    required this.noCriteria,
  });

  final String model;

  /// Текст, по которому принимается решение. Уже очищен от секретов.
  final String state;
  final String question;
  final String yesCriteria;
  final String noCriteria;
}

/// Ответ decide-модели и его расход.
final class LlmDecision {
  const LlmDecision({
    required this.value,
    this.confidence,
    this.usage,
    this.costUsd,
  });

  /// true — выбран вариант [LlmDecisionRequest.yesCriteria].
  final bool value;
  final double? confidence;
  final LlmUsage? usage;

  /// Точная стоимость запроса, если провайдер её вернул.
  final double? costUsd;
}

/// Необязательная возможность провайдера: отдельный Decisions API для
/// маршрутизации моделей. Провайдеры без неё просто не участвуют в Auto-решении.
abstract interface class LlmDecisionProvider {
  /// Может ли [modelId] обслуживать Decisions-запросы.
  bool supportsDecisions(String modelId);

  /// Задаёт один вопрос decide-модели. Ошибки выбрасываются как [LlmFailure].
  ///
  /// Повторяемость и `Retry-After` размечаются так же, как в [LlmProvider];
  /// решение о повторе принимает вызывающий слой через общий runner.
  Future<LlmDecision> decide(LlmDecisionRequest request);
}

/// Удобная база для провайдеров без собственных настроек и проверки.
///
/// Адаптеру достаточно задать дескриптор, [stream] и [listModels].
/// Статусы по умолчанию описывают включённого провайдера без ключа.
abstract class LlmProviderBase implements LlmProvider {
  const LlmProviderBase(this.descriptor);

  final LlmProviderDescriptor descriptor;

  @override
  List<LlmProviderDescriptor> get providers => [descriptor];

  @override
  Future<List<LlmProviderStatus>> configStatuses() async => [
    LlmProviderStatus(id: descriptor.id),
  ];

  @override
  Future<List<LlmProviderStatus>> statuses() => configStatuses();
}
