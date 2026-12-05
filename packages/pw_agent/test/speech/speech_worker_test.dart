import 'dart:io';
import 'dart:typed_data';

import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_runtime.dart';
import 'package:pw_agent/agent/speech/speech_worker.dart';
import 'package:test/test.dart';

void main() {
  final nativePath = Platform.environment['PROBABLY_WORKS_SHERPA_PATH'];
  test(
    'worker exchanges versioned model commands and shuts down without weights',
    () async {
      final worker = await SpeechWorker.start(nativePath: nativePath);
      addTearDown(worker.close);
      const online = SpeechModelManifest(
        id: 'test',
        title: 'Test',
        family: SpeechModelFamily.onlineCtc,
        modelType: '',
        languages: [],
        sourceRepo: 'owner/test',
        revision: 'r1',
        assets: [],
      );
      final offline = online.copyWith(family: SpeechModelFamily.offlineCtc);
      // Несовместимое семейство останавливает команду уже в worker-изоляте,
      // после разбора ключа и до обращения к несуществующим весам.
      final wrongFamily = isA<SpeechException>().having(
        (error) => error.message,
        'message',
        contains('family'),
      );
      await expectLater(
        worker.openStream(
          SpeechRuntimeModel(offline, {}, 1),
          sampleRate: 16000,
        ),
        throwsA(wrongFamily),
      );
      worker.retire(online.id);
      await expectLater(
        worker.transcribeOffline(
          const SpeechRuntimeModel(online, {}, 2),
          pcm16: Uint8List(2),
          sampleRate: 16000,
        ),
        throwsA(wrongFamily),
      );
      await worker.close();
      await expectLater(
        worker.validate(const SpeechRuntimeModel(online, {}, 3)),
        throwsStateError,
      );
    },
    skip: nativePath == null
        ? 'set PROBABLY_WORKS_SHERPA_PATH to the bundled native library directory'
        : false,
  );
}
