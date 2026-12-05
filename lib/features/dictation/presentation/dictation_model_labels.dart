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

/// Название семейства модели для интерфейса.
String speechFamilyLabel(AppLocalizations l10n, SpeechModelFamily family) =>
    switch (family) {
      SpeechModelFamily.onlineTransducer => l10n.speechFamilyOnlineTransducer,
      SpeechModelFamily.onlineCtc => l10n.speechFamilyOnlineCtc,
      SpeechModelFamily.onlineParaformer => l10n.speechFamilyOnlineParaformer,
      SpeechModelFamily.offlineWhisper => l10n.speechFamilyWhisper,
      SpeechModelFamily.offlineTransducer => l10n.speechFamilyOfflineTransducer,
      SpeechModelFamily.offlineParaformer => l10n.speechFamilyOfflineParaformer,
      SpeechModelFamily.offlineSenseVoice => l10n.speechFamilySenseVoice,
      SpeechModelFamily.offlineCtc => l10n.speechFamilyOfflineCtc,
    };

/// Название роли файла.
String speechRoleLabel(SpeechAssetRole role) => switch (role) {
  SpeechAssetRole.encoder => 'Encoder',
  SpeechAssetRole.decoder => 'Decoder',
  SpeechAssetRole.joiner => 'Joiner',
  SpeechAssetRole.tokens => 'Tokens',
  SpeechAssetRole.model => 'Model',
  SpeechAssetRole.extra => 'Extra',
};
