/// Голосовой вывод в браузере через Web Speech API.
library;

import 'package:probably_works/features/voice/data/voice_speech_base.dart';
import 'package:web/web.dart' as web;

/// Создаёт браузерный синтезатор.
VoiceSpeech createVoiceSpeech() => const WebVoiceSpeech();

final class WebVoiceSpeech implements VoiceSpeech {
  const WebVoiceSpeech();

  @override
  Future<void> speak(String text, {required String locale}) async {
    if (text.trim().isEmpty) return;
    try {
      // Новая команда прерывает старый ответ: очередь фраз на телефоне
      // звучала бы как задержанный голос из прошлого.
      web.window.speechSynthesis.cancel();
      final utterance = web.SpeechSynthesisUtterance(text)
        ..lang = locale
        ..rate = 1;
      web.window.speechSynthesis.speak(utterance);
    } on Object {
      // Браузер без Web Speech API или запрет autoplay: текст уже на экране.
      return;
    }
  }

  @override
  Future<void> stop() async {
    try {
      web.window.speechSynthesis.cancel();
    } on Object {
      return;
    }
  }

  @override
  Future<void> dispose() => stop();
}
