/// Системный синтез речи на Android и iOS.
///
/// Канал обслуживают `MainActivity.kt` и `AppDelegate.swift`. На настольных
/// платформах обработчика нет: `MissingPluginException` превращается в тихий
/// отказ, потому что голосовой пульт с телефона не должен ломать экран на
/// машине без синтезатора.
library;

import 'package:flutter/services.dart';
import 'package:probably_works/features/voice/data/voice_speech_base.dart';

/// Создаёт синтезатор поверх `probably_works/tts`.
VoiceSpeech createVoiceSpeech() => const MethodChannelVoiceSpeech();

const _channel = MethodChannel('probably_works/tts');

final class MethodChannelVoiceSpeech implements VoiceSpeech {
  const MethodChannelVoiceSpeech();

  @override
  Future<void> speak(String text, {required String locale}) async {
    if (text.trim().isEmpty) return;
    try {
      await _channel.invokeMethod<void>('speak', {
        'text': text,
        'locale': locale,
      });
    } on MissingPluginException {
      // Платформа без обработчика: текст ответа уже на экране.
    } on PlatformException {
      // Синтезатор мог не установиться или не поддержать язык. Это не
      // причина считать саму команду неудачной.
    }
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<void>('stop');
    } on MissingPluginException {
      // Нечего останавливать.
    } on PlatformException {
      // Синтезатор уже освобождён.
    }
  }

  @override
  Future<void> dispose() => stop();
}
