import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:probably_works/core/settings/client_settings.dart';

/// Показывать ли кнопку недавних чатов в шапке.
///
/// Настройка принадлежит устройству: один экран может скрыть переключатель, а
/// другой продолжит показывать его. Значение по умолчанию — включено; хранится
/// только явное выключение.
class RecentChatsCubit extends Cubit<bool> {
  RecentChatsCubit(this._settings) : super(true);

  final ClientSettings _settings;

  /// Читает сохранённое значение. Вызывается после создания кубита.
  Future<void> load() async {
    final raw = await _settings.read(ClientSettingsKeys.showRecentChats);
    if (isClosed) return;
    emit(raw != 'false');
  }

  /// Меняет видимость сразу, затем сохраняет её для следующего запуска.
  Future<void> setVisible(bool value) async {
    emit(value);
    await _settings.write(
      ClientSettingsKeys.showRecentChats,
      value ? 'true' : 'false',
    );
  }
}
