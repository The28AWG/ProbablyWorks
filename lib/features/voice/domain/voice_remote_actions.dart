/// Действия голосового пульта над агентом.
///
/// Интерфейс уже, чем `AgentApi` и `ChatApi`: пульту нужны только остановка,
/// пауза, продолжение, решения по карточкам и дописывание черновика. Узкий
/// контракт позволяет проверить пульт без живого сервера и не даёт ему
/// случайно получить лишние права.
library;

import 'package:pw_agent/agent/interaction/interaction_broker.dart';

/// Операции, которые пульт выполняет от имени пользователя.
abstract interface class VoiceRemoteActions {
  /// Останавливает ход в чате.
  Future<void> stop(String chatId);

  /// Просит паузу на границе шага.
  Future<void> pause(String chatId);

  /// Продолжает приостановленный ход.
  Future<void> resume(String chatId);

  /// Ожидающие подтверждения указанного чата.
  Future<List<ApprovalRequest>> pendingApprovals(String chatId);

  /// Подтверждает карточку ровно один раз.
  Future<void> approve(String requestId);

  /// Отклоняет карточку. Отказ доступен и без права на опасные действия.
  Future<void> decline(String requestId);

  /// Дописывает текст в черновик, сохраняя вложения и упоминания.
  ///
  /// Реализация сама переживает конфликт ревизии: повторное чтение и одна
  /// повторная попытка. Пульт не должен терять продиктованное из-за того, что
  /// пользователь в это же время печатал на десктопе.
  Future<void> appendDraft(String chatId, String text);
}
