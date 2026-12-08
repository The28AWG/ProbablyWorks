import 'dart:io';

import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/agent_overview_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_digest_api.dart';
import 'package:pw_agent/agent/api/attention_pause_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/undo_api.dart';
import 'package:pw_server/src/api/api_kernel.dart';

/// Входящие, напоминания и журнал отмены.
extension AttentionApiKernel on ApiKernel {
  UndoApi kRequireUndoApi() {
    final Object backend = kBackend;
    if (backend is UndoApi && backend.supportsUndo) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'undo is not available',
    );
  }

  AgentOverviewApi kRequireAgentOverviewApi() {
    final Object backend = kBackend;
    if (backend is AgentOverviewApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'agent overview API is not available',
    );
  }

  AttentionApi kRequireAttentionApi() {
    final Object backend = kBackend;
    if (backend is AttentionApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention API is not available',
    );
  }

  AttentionSnoozeApi kRequireAttentionSnoozeApi() {
    final Object backend = kBackend;
    if (backend is AttentionSnoozeApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention snooze API is not available',
    );
  }

  AttentionPauseApi kRequireAttentionPauseApi() {
    final Object backend = kBackend;
    if (backend is AttentionPauseApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention pause API is not available',
    );
  }

  AttentionDigestApi kRequireAttentionDigestApi() {
    final Object backend = kBackend;
    if (backend is AttentionDigestApi) return backend;
    throw const AgentApiException(
      HttpStatus.notImplemented,
      'not_supported',
      'attention digest API is not available',
    );
  }

  /// Умеет ли бэкенд вести короткий журнал undo.
  ///
  /// Проверка через [Object], как и у остальных необязательных интерфейсов:
  /// тестовый адаптер без журнала не должен обещать кнопку, которая ответит
  /// `501`. Узкая сборка `LocalChatApi` без журнала тоже не объявляет undo.
  bool get kSupportsUndo {
    final Object backend = kBackend;
    return backend is UndoApi && backend.supportsUndo;
  }
}
