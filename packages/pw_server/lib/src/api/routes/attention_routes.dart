import 'dart:async';
import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/domain/notification_pause.dart';
import 'package:pw_server/src/api/api_codec.dart';
import 'package:pw_server/src/api/api_kernel.dart';
import 'package:pw_server/src/api/support/attention_support.dart';
import 'package:pw_server/src/api/support/device_support.dart';

/// Входящие, откладывание и общая пауза уведомлений.
///
/// Класс не импортирует другие маршруты: общее состояние и чужие операции
/// доступны только через [ApiKernel].
final class AttentionRoutes {
  AttentionRoutes(this.kernel);

  /// Состояние сервера, сессии и сборка ответов.
  final ApiKernel kernel;

  /// Входящие: сводный снимок и ручное скрытие проблемы.
  ///
  /// Отдельный маршрут, а не поле в `GET /chats`: старый клиент не должен
  /// получать тяжёлые карточки, а новый экран — перечитывать весь список
  /// чатов ради одного счётчика.
  Future<void> routeAttention(HttpRequest request, List<String> rest) async {
    if (rest.length == 1 && rest.first == 'digest' && request.method == 'GET') {
      final api = kernel.kRequireAttentionDigestApi();
      final digest = await api.attentionDigest();
      return kernel.kJson(
        request.response,
        HttpStatus.ok,
        attentionDigestJson(digest),
      );
    }
    final api = kernel.kRequireAttentionApi();
    if (rest.isEmpty && request.method == 'GET') {
      final snapshot = await api.attention();
      return kernel.kJson(
        request.response,
        HttpStatus.ok,
        attentionJson(
          snapshot,
          capabilities: kernel.kRequestCapabilities(request),
          approvalPolicy: kernel.kRequestApprovalPolicy(request),
          currentSessionId: kernel.kRequestSession(request)?.id,
        ),
      );
    }
    // Общая пауза уведомлений. Срок и причину выбирает клиент: «до утра» —
    // это утро в его часовом поясе.
    if (rest.length == 1 && rest.first == 'pause') {
      final pauseApi = kernel.kRequireAttentionPauseApi();
      if (request.method == 'PUT') {
        final body = await kernel.kBody(request);
        await pauseApi.pauseNotifications(
          _utcDeadline(body),
          reason: _pauseReason(body['reason']),
        );
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
      if (request.method == 'DELETE') {
        await pauseApi.resumeNotifications();
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
    }
    // Напоминание о чате. `rest.first` — chatId; срок приходит в теле, чтобы
    // клиент сам выбрал «через час» или «завтра утром» и не зависел от часов
    // сервера.
    if (rest.length == 2 && rest.last == 'snooze') {
      final snoozeApi = kernel.kRequireAttentionSnoozeApi();
      if (request.method == 'PUT') {
        final body = await kernel.kBody(request);
        await snoozeApi.snoozeAttention(rest.first, _utcDeadline(body));
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
      if (request.method == 'DELETE') {
        await snoozeApi.unsnoozeAttention(rest.first);
        return kernel.kJson(request.response, HttpStatus.noContent, {});
      }
    }
    if (rest.length == 1 && request.method == 'DELETE') {
      await api.dismissAttention(
        rest.first,
        origin: kernel.kActionOrigin(request),
      );
      return kernel.kJson(request.response, HttpStatus.noContent, {});
    }
    throw const AgentApiException(
      HttpStatus.notFound,
      'not_found',
      'unknown attention endpoint',
    );
  }

  /// Срок из тела `PUT /attention/{chatId}/snooze` и `PUT /attention/pause`.
  ///
  /// Принимается ISO-8601 с часовым поясом или без: без пояса время считается
  /// UTC, чтобы одинаковый запрос из разных часовых поясов не сдвигал срок.
  DateTime _utcDeadline(Map<String, dynamic> body) {
    final raw = kernel.kString(body, 'until');
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) {
      throw const AgentApiException(
        HttpStatus.badRequest,
        'bad_field',
        'expected ISO-8601 date field "until"',
      );
    }
    if (parsed.isUtc) return parsed;
    // `DateTime.parse` без пояса возвращает локальное время. Для контракта
    // такие поля — UTC, поэтому берём те же календарные значения как UTC.
    return DateTime.utc(
      parsed.year,
      parsed.month,
      parsed.day,
      parsed.hour,
      parsed.minute,
      parsed.second,
      parsed.millisecond,
      parsed.microsecond,
    );
  }

  /// Причина паузы из тела запроса. Неизвестное значение — ошибка, а не тихая
  /// подмена: клиент и сервер должны одинаково понимать подпись.
  static NotificationPauseReason _pauseReason(Object? raw) {
    if (raw == null) return NotificationPauseReason.focus;
    if (raw is String) {
      for (final reason in NotificationPauseReason.values) {
        if (reason.name == raw) return reason;
      }
    }
    throw const AgentApiException(
      HttpStatus.badRequest,
      'bad_field',
      'unknown notification pause reason',
    );
  }
}
