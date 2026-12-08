import 'package:pw_server/src/api/api_events.dart';
import 'package:pw_server/src/api/api_kernel.dart';

/// Гостевые ссылки на один чат: события для исходного экрана.
extension GuestApiKernel on ApiKernel {
  /// Сообщает исходному экрану о состоянии гостевой ссылки.
  void kEmitGuestHandoffEvent({
    required String name,
    required String chatId,
    required String targetSessionId,
    required Map<String, Object?> data,
  }) {
    if (kStateEvents.isClosed) return;
    kStateEvents.add(
      SseGuestHandoffEvent(
        name: name,
        chatId: chatId,
        targetSessionId: targetSessionId,
        data: data,
      ),
    );
  }
}
