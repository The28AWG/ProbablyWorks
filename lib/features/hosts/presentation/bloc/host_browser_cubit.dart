import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/core/settings/client_settings.dart';

/// Скрывать ли записи, начинающиеся с точки, в файловом менеджере Host.
///
/// Настройка принадлежит устройству: она не меняет содержимое Host и не
/// синхронизируется между экранами. Отсутствие значения — скрывать; показ
/// хранится как `'false'`, чтобы сброс настроек возвращал безопасное поведение.
///
/// Функции общие для настройки и диалога выбора папки: диалог может открыться
/// там, где [HostBrowserCubit] не создан (например, из формы хоста), но
/// значение по умолчанию должно совпадать в обоих местах.
Future<bool> readHideHiddenHostEntries(ClientSettings settings) async =>
    await settings.read(ClientSettingsKeys.hideHiddenHostEntries) != 'false';

/// Сохраняет выбор «скрывать скрытые» для следующего открытия диалога.
Future<void> writeHideHiddenHostEntries(ClientSettings settings, bool value) =>
    settings.write(
      ClientSettingsKeys.hideHiddenHostEntries,
      value ? 'true' : 'false',
    );

/// Общие правила файлового менеджера: показывать ли скрытые папки и файлы.
///
/// Значение применяется сразу после переключения в настройках интерфейса и
/// сохраняется для следующего открытия диалога.
class HostBrowserCubit extends Cubit<bool> {
  HostBrowserCubit(this._settings) : super(true);

  final ClientSettings _settings;

  /// Читает сохранённое значение. Вызывается после создания кубита.
  Future<void> load() async {
    final value = await readHideHiddenHostEntries(_settings);
    if (isClosed) return;
    emit(value);
  }

  /// Скрывать ли записи, начинающиеся с точки. Значение применяется сразу,
  /// затем сохраняется для следующего открытия диалога.
  Future<void> setHideHidden(bool value) async {
    emit(value);
    await writeHideHiddenHostEntries(_settings, value);
  }
}
