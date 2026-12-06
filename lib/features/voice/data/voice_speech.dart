/// Выбор реализации голосового вывода под платформу.
library;

import 'package:probably_works/features/voice/data/voice_speech_base.dart';
import 'package:probably_works/features/voice/data/voice_speech_stub.dart'
    if (dart.library.io) 'package:probably_works/features/voice/data/voice_speech_method_channel.dart'
    if (dart.library.js_interop) 'package:probably_works/features/voice/data/voice_speech_web.dart'
    as impl;

export 'package:probably_works/features/voice/data/voice_speech_base.dart';

/// Создаёт системный синтезатор речи.
///
/// На платформах без реализации возвращается тихий no-op: пульт остаётся
/// работоспособным, а ответ виден текстом.
VoiceSpeech createVoiceSpeech() => impl.createVoiceSpeech();
