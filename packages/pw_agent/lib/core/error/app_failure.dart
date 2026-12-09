/// Типизированные ошибки приложения. Сообщения не содержат секретов.
sealed class AppFailure implements Exception {
  const AppFailure(this.message);

  final String message;

  @override
  String toString() => '$runtimeType: $message';
}

/// Ошибка без платформенной специфики: например, сообщение удалённого агента.
final class GenericFailure extends AppFailure {
  const GenericFailure(super.message);
}

/// Ошибка провайдера ИИ (OpenRouter и т.п.).
final class LlmFailure extends AppFailure {
  const LlmFailure(
    super.message, {
    this.statusCode,
    this.retryable = false,
    this.contextLengthExceeded = false,
    this.modelNotFound = false,
    this.retryAfter,
  });

  final int? statusCode;
  final bool retryable;
  final bool contextLengthExceeded;

  /// `Retry-After` сервера: минимальная пауза перед повтором. Null — сервер
  /// срок не сообщил, работает экспоненциальная пауза политики ретраев.
  final Duration? retryAfter;

  /// Провайдер не знает модель: её убрали из OpenRouter, хотя в кеше она ещё есть.
  final bool modelNotFound;
}

/// Ошибка исполнения на Host.
final class HostFailure extends AppFailure {
  const HostFailure(super.message, {this.kind = HostFailureKind.spawnFailed});

  final HostFailureKind kind;
}

enum HostFailureKind {
  spawnFailed,
  connectionLost,
  hostKeyMismatch,
  hostKeyRejected,
  authFailed,
}

/// Действие запрещено политикой. Не обходится настройками и AGENTS.md.
