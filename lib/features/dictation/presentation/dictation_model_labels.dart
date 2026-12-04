/// Подписи моделей диктовки.
library;

import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/core/util/byte_size.dart';

/// Чем модель отличается от соседней по каталогу.
String dictationModelHint(AppLocalizations l10n, SpeechModelInfo model) =>
    switch (model.id) {
      'vosk-ru-streaming' => l10n.dictationModelRuHint,
      'zipformer-en-streaming' => l10n.dictationModelEnHint,
      'whisper-tiny' => l10n.dictationModelWhisperHint,
      _ => l10n.dictationModelGenericHint,
    };

/// Заголовок варианта: имя модели и занимаемое место.
String dictationModelOptionTitle(SpeechModelInfo model) =>
    '${model.title} · ${formatByteSize(model.sizeBytes)}';
