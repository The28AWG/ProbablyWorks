/// Резервная заглушка для среды без `dart:io` и JS interop.
///
/// На настольных платформах выбирается method channel и молча уходит в
/// `MissingPluginException`; отдельная заглушка нужна только для неизвестной
/// среды, чтобы условный импорт всегда имел реализацию.
library;

import 'package:probably_works/features/voice/data/voice_speech_base.dart';

/// Создаёт no-op синтезатор.
VoiceSpeech createVoiceSpeech() => const _SilentVoiceSpeech();

final class _SilentVoiceSpeech implements VoiceSpeech {
  const _SilentVoiceSpeech();

  @override
  Future<void> speak(String text, {required String locale}) =>
      Future<void>.value();

  @override
  Future<void> stop() => Future<void>.value();

  @override
  Future<void> dispose() => Future<void>.value();
}
