/// Общая политика повторов запросов к LLM.
///
/// Провайдер отвечает только за классификацию ошибки: бросает [LlmFailure] с
/// [LlmFailure.retryable] и, если сервер прислал `Retry-After`, с
/// [LlmFailure.retryAfter]. Сам повтор выполняет [LlmRetryRunner], поэтому
/// новый провайдер не заводит собственный цикл и не дублирует паузы.
///
/// Транспортные ошибки, которые провайдер не объявил явно (обрыв сокета,
/// TLS-рукопожатие, таймаут, оборванный SSE-поток), классифицируются здесь же.
/// Это важно для стрима: сеть может закрыться между чанками без отдельного
/// кода ответа, и такой обрыв должен приводить к повтору, а не к пустому ответу.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/util/cancel_token.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';

/// Сколько раз и с какими паузами повторять запрос к провайдеру.
///
/// [maxAttempts] считает и первый запрос: значение 4 означает один запрос и
/// три повтора. Пауза растёт вдвое от [baseDelay], но не превышает [maxDelay].
/// Если сервер прислал `Retry-After`, пауза берётся не меньше него; запрос с
/// слишком большим `Retry-After` (больше [maxRetryAfter]) не повторяется, чтобы
/// не держать ход пользователя минутами — вызывающий слой успеет переключиться
/// на запасную модель или показать ошибку.
final class LlmRetryPolicy {
  const LlmRetryPolicy({
    this.maxAttempts = 4,
    this.baseDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 30),
    this.maxRetryAfter = const Duration(seconds: 30),
  }) : assert(maxAttempts > 0, 'maxAttempts must be positive');

  /// Один запрос без повторов: для служебных вызовов с жёстким таймаутом.
  static const disabled = LlmRetryPolicy(maxAttempts: 1);

  /// Короткие повторы для фоновых и вспомогательных запросов.
  static const utility = LlmRetryPolicy(
    maxAttempts: 2,
    maxDelay: Duration(seconds: 2),
    maxRetryAfter: Duration(seconds: 10),
  );

  /// Все попытки, включая первую.
  final int maxAttempts;
  final Duration baseDelay;
  final Duration maxDelay;
  final Duration maxRetryAfter;

  /// Нужно ли повторять [failure] после попытки [attempt] (0 — первый запрос).
  bool canRetry(LlmFailure failure, int attempt) {
    if (!failure.retryable) return false;
    if (attempt + 1 >= maxAttempts) return false;
    final retryAfter = failure.retryAfter;
    if (retryAfter != null && retryAfter > maxRetryAfter) return false;
    return true;
  }

  /// Пауза перед повтором после попытки [attempt].
  ///
  /// Экспонента ограничена [maxDelay]. [retryAfter] от сервера — минимум:
  /// ждать меньше, чем просит сервер, бессмысленно.
  Duration delayFor(int attempt, {Duration? retryAfter}) {
    var millis = baseDelay.inMilliseconds;
    final cap = maxDelay.inMilliseconds;
    for (var i = 0; i < attempt && millis < cap; i++) {
      millis *= 2;
    }
    final backoff = Duration(milliseconds: math.min(millis, cap));
    if (retryAfter != null && retryAfter > backoff) return retryAfter;
    return backoff;
  }
}

/// Исполнитель повторов: единственное место, где запрос к LLM повторяется.
///
/// [run] — для одиночных запросов (decide, служебные вызовы), [stream] — для
/// стрима. Оба метода повторяют только ошибки с [LlmFailure.retryable] и
/// транспортные исключения, которые провайдер мог не объявить.
final class LlmRetryRunner {
  const LlmRetryRunner(this.policy, {this.log});

  final LlmRetryPolicy policy;
  final Logger? log;

  /// Выполняет [attempt], повторяя её по [policy].
  ///
  /// [onRetry] вызывается перед паузой: вызывающий слой сбрасывает накопленный
  /// частичный ответ и показывает пользователю, что запрос повторяется.
  /// [cancel] прерывает и саму попытку (через вызывающий код), и паузу.
  Future<T> run<T>(
    Future<T> Function() attempt, {
    CancelToken? cancel,
    String label = 'LLM request',
    void Function(int attempt, LlmFailure failure)? onRetry,
  }) async {
    for (var attemptIndex = 0; ; attemptIndex++) {
      try {
        return await attempt();
      } on Object catch (error, stack) {
        final failure = _retryFailureOf(error);
        if (failure == null) Error.throwWithStackTrace(error, stack);
        if (!_canRetry(failure, attemptIndex, cancel)) {
          Error.throwWithStackTrace(failure, stack);
        }
        _logRetry(label, attemptIndex, failure);
        onRetry?.call(attemptIndex + 1, failure);
        await _pause(attemptIndex, failure, cancel);
        if (cancel?.isCancelled ?? false) {
          Error.throwWithStackTrace(failure, stack);
        }
      }
    }
  }

  /// Оборачивает стрим провайдера в повторы.
  ///
  /// [onRestart] вызывается, если попытка уже успела отдать чанки: без него
  /// вызывающий слой склеил бы ответы двух разных попыток. Стрим, который
  /// закончился без [LlmCompleted], считается оборванным и повторяется.
  Stream<LlmEvent> stream(
    Stream<LlmEvent> Function() open, {
    CancelToken? cancel,
    String label = 'LLM response',
    void Function()? onRestart,
  }) async* {
    for (var attemptIndex = 0; ; attemptIndex++) {
      var emitted = false;
      var completed = false;
      try {
        await for (final event in open()) {
          if (event is LlmCompleted) completed = true;
          emitted = true;
          yield event;
        }
        if (!completed) {
          throw const LlmFailure(
            'LLM stream ended before completion',
            retryable: true,
          );
        }
        return;
      } on Object catch (error, stack) {
        // LlmCompleted — терминальное событие. Ошибка после него уже не
        // относится к ответу: повтор только продублировал бы готовый текст.
        if (completed) return;
        final failure = _retryFailureOf(error);
        if (failure == null) Error.throwWithStackTrace(error, stack);
        if (!_canRetry(failure, attemptIndex, cancel)) {
          Error.throwWithStackTrace(failure, stack);
        }
        _logRetry(label, attemptIndex, failure);
        if (emitted) onRestart?.call();
        await _pause(attemptIndex, failure, cancel);
        if (cancel?.isCancelled ?? false) {
          Error.throwWithStackTrace(failure, stack);
        }
      }
    }
  }

  bool _canRetry(LlmFailure failure, int attempt, CancelToken? cancel) =>
      !(cancel?.isCancelled ?? false) && policy.canRetry(failure, attempt);

  /// Ошибка, которую имеет смысл повторять: размеченная или транспортная.
  /// Null — неизвестная ошибка: её пробрасываем как есть, чтобы не терять баг
  /// и не выдавать его за отказ провайдера.
  LlmFailure? _retryFailureOf(Object error) {
    if (error is LlmFailure) return error;
    if (!isTransportError(error)) return null;
    return llmFailureOfTransport(error);
  }

  void _logRetry(String label, int attemptIndex, LlmFailure failure) {
    log?.warning(
      '$label: retry ${attemptIndex + 1}/${policy.maxAttempts - 1} '
      'after ${failure.message}',
    );
  }

  /// Ждёт паузу перед повтором. Отмена завершает ожидание досрочно.
  Future<void> _pause(int attempt, LlmFailure failure, CancelToken? cancel) {
    if (cancel?.isCancelled ?? false) return Future<void>.value();
    final delay = policy.delayFor(attempt, retryAfter: failure.retryAfter);
    if (delay <= Duration.zero) return Future<void>.value();
    final paused = Future<void>.delayed(delay);
    if (cancel == null) return paused;
    return Future.any<void>([paused, cancel.whenCancelled]);
  }
}

/// Относится ли [error] к транспорту, который имеет смысл повторить.
///
/// Список шире объявленных провайдером исключений: сеть может закрыть
/// соединение без кода ответа, TLS-рукопожатие может не состояться, а прокси
/// иногда обрывает SSE на середине JSON-кадра.
bool isTransportError(Object error) =>
    error is TimeoutException ||
    error is http.ClientException ||
    error is IOException ||
    error is OSError ||
    error is FormatException;

/// Ошибка запроса к LLM без привязки к провайдеру.
///
/// Уже размеченный [LlmFailure] возвращается как есть. Транспортные исключения
/// `dart:io` и таймауты считаются повторяемыми: сеть может оборваться в любой
/// момент, в том числе между чанками SSE, когда отдельного кода ошибки нет.
/// Неизвестная ошибка остаётся не повторяемой, чтобы не маскировать баг.
LlmFailure llmFailureOfTransport(Object error) {
  if (error is LlmFailure) return error;
  if (error is TimeoutException) {
    final detail = error.message?.trim() ?? '';
    return LlmFailure(
      detail.isEmpty
          ? 'LLM request timed out'
          : 'LLM request timed out: $detail',
      retryable: true,
    );
  }
  if (error is HandshakeException) {
    return LlmFailure(
      'TLS handshake failed: ${error.message}',
      retryable: true,
    );
  }
  if (error is TlsException) {
    return LlmFailure('TLS error: ${error.message}', retryable: true);
  }
  if (error is SocketException) {
    return LlmFailure('Network error: ${error.message}', retryable: true);
  }
  if (error is HttpException) {
    return LlmFailure('HTTP error: ${error.message}', retryable: true);
  }
  if (error is http.ClientException) {
    // `package:http` не наследует IOException: обрыв соединения приходит
    // отдельным типом и без этой ветки считался бы неизвестной ошибкой.
    return LlmFailure('Network error: ${error.message}', retryable: true);
  }
  if (error is FormatException) {
    // Оборванный или искажённый ответ прокси: JSON/SSE-кадр не разобрался.
    return LlmFailure(
      'Malformed LLM response: ${error.message}',
      retryable: true,
    );
  }
  if (error is IOException) {
    return LlmFailure('Network error: $error', retryable: true);
  }
  if (error is OSError) {
    return LlmFailure('Network error: $error', retryable: true);
  }
  return LlmFailure('$error');
}

/// `Retry-After` из заголовков ответа: секунды или HTTP-дата.
///
/// Имена заголовков сравниваются без учёта регистра: `http.Client` на разных
/// платформах нормализует их по-разному.
Duration? retryAfterFromHeaders(Map<String, String> headers) {
  for (final entry in headers.entries) {
    if (entry.key.toLowerCase() != 'retry-after') continue;
    return parseRetryAfter(entry.value);
  }
  return null;
}

/// Разбирает значение `Retry-After`. Null — значение отсутствует или битое.
Duration? parseRetryAfter(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  final seconds = int.tryParse(trimmed);
  if (seconds != null) return Duration(seconds: math.max(0, seconds));
  try {
    final date = HttpDate.parse(trimmed);
    final delta = date.difference(DateTime.now().toUtc());
    return delta.isNegative ? Duration.zero : delta;
  } on Object {
    return null;
  }
}
