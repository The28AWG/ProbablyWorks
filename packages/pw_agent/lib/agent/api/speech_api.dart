/// Общий API локальной диктовки.
///
/// Клиент записывает PCM16 16 кГц и отправляет его агенту. Агент владеет
/// моделью sherpa-onnx и возвращает текст, поэтому распознавание одинаково
/// работает во встроенном режиме, в демоне и из браузера. Тот же API применяет
/// готовую фразу к черновику: нормализация и голосовые команды правки тоже
/// выполняются на агенте, а не в интерфейсе.
library;

import 'dart:typed_data';

import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:pw_agent/agent/domain/speech.dart';

/// Один поток распознавания.
///
/// [addPcm16] можно вызывать из колбэка записи; реализация не блокирует
/// вызывающий код. [finish] останавливает приём, дожидается итогового текста
/// и закрывает поток. [cancel] освобождает ресурсы без ожидания результата.
abstract interface class SpeechStreamHandle {
  /// Промежуточные и итоговые события. Итог приходит один раз перед закрытием.
  Stream<SpeechStreamEvent> get events;

  /// Добавляет кусок PCM16LE mono. [sampleRate] задан при открытии потока.
  void addPcm16(Uint8List bytes);

  /// Завершает поток и возвращает окончательный текст.
  Future<String> finish();

  /// Отменяет поток.
  Future<void> cancel();
}

/// API моделей и распознавания.
///
/// Выбор модели относится к хосту агента, поэтому каталог общий для всех
/// устройств профиля. Звук и промежуточный текст по сети не сохраняются.
abstract interface class SpeechApi {
  /// Каталог моделей, прогресс установки и выбранная модель.
  Future<SpeechCatalog> speechCatalog();

  /// Список файлов репозитория Hugging Face.
  Future<SpeechRepository> inspectSpeechRepository(String repo);

  /// Сохраняет манифест новой или изменяемой модели.
  ///
  /// После сохранения модель ещё не готова: файлы скачиваются отдельно и
  /// проходят проверку. Прогресс и статусы видны в [speechCatalog].
  Future<void> saveSpeechModel(SpeechModelManifest manifest);

  /// Начинает скачивание файлов модели.
  Future<void> installSpeechModel(String id);

  /// Запускает фоновую проверку конфигурации модели на синтетическом сигнале.
  ///
  /// Завершение вызова означает приём задания. Результат (`ready` или
  /// `error`) приходит через [speechCatalog]. Это не проверка языка и качества:
  /// пустой текст считается успехом.
  Future<void> validateSpeechModel(String id);

  /// Останавливает скачивание, если оно идёт.
  Future<void> cancelSpeechModelInstall(String id);

  /// Удаляет файлы модели.
  Future<void> removeSpeechModel(String id);

  /// Запоминает модель по умолчанию.
  Future<void> selectSpeechModel(String id);

  /// Расшифровывает готовый PCM16LE mono.
  Future<String> transcribeSpeech({
    required String modelId,
    required Uint8List pcm16,
    int sampleRate = 16000,
  });

  /// Применяет новую фразу к черновику поля ввода.
  ///
  /// Сервис нормализует речь и, если фраза является командой, меняет уже
  /// существующий текст. Черновик и история решений передаются с каждым
  /// запросом: клиент владеет сессией и может отменить правку без запроса к
  /// модели. Ошибка — [SpeechException], текст пользователя не меняется.
  Future<DictationEditResult> editDictation(DictationEditRequest request);

  /// Открывает потоковое распознавание. Модель должна быть потоковой.
  ///
  /// [sampleRate] — частота записанного звука. sherpa-onnx ресемплирует его
  /// под модель, поэтому браузер может присылать 48 кГц.
  Future<SpeechStreamHandle> openSpeechStream(
    String modelId, {
    int sampleRate = 16000,
  });
}
