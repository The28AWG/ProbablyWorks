/// Проверка связки хранилища, проверки модели и нативных потоков sherpa.
/// Исходная установка доступна только для чтения; в CI без весов тест пропускается.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pw_agent/agent/domain/speech.dart';
import 'package:pw_agent/agent/speech/speech_model_catalog.dart';
import 'package:pw_agent/agent/speech/speech_service.dart';
import 'package:pw_agent/core/config/app_paths.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/db/db_connection.dart';
import 'package:pw_agent/core/security/secret_store.dart';
import 'package:test/test.dart';

void main() {
  final source = Platform.environment['PW_SPEECH_VOSK_DIR'];
  test(
    'keeps an active native stream alive across model replacement',
    () async {
      final temp = await Directory.systemTemp.createTemp('pw-speech-native');
      addTearDown(() => temp.delete(recursive: true));
      final paths = AppPaths.forSupport(temp);
      final model = speechModelById(defaultSpeechModelId);
      final directory = Directory(p.join(paths.speech.path, model.id));
      await directory.create(recursive: true);
      for (final file in model.assets) {
        await File(p.join(source!, file.path))
            .copy(p.join(directory.path, file.path));
      }
      final db = openInMemoryDatabase();
      addTearDown(db.close);
      final settings = SettingsRepository(db);
      await settings.preload();
      final service = SpeechService(paths, settings, MemorySecretStore());
      addTearDown(service.shutdown);

      Future<void> validate() async {
        await service.validate(model.id);
        while (true) {
          final info = (await service.catalog()).model(model.id)!;
          if (!info.validating) {
            expect(
              info.status,
              SpeechModelStatus.ready,
              reason: info.validationError,
            );
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }

      await validate();
      final first = await service.openStream(model.id);
      addTearDown(first.cancel);
      final silence = Uint8List(32000);
      first.addPcm16(silence);
      await service.saveManifest(model.copyWith(title: 'Reinstalled'));
      await validate();
      final second = await service.openStream(model.id);
      addTearDown(second.cancel);
      second.addPcm16(silence);
      expect(await first.finish(), isEmpty);
      expect(await second.finish(), isEmpty);
    },
    skip: source == null
        ? 'Задайте PW_SPEECH_VOSK_DIR с файлами русского пресета'
        : false,
  );
}
