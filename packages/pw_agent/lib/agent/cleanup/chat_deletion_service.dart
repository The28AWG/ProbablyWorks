import 'package:injectable/injectable.dart';
import 'package:pw_agent/agent/api/chat_run_stopper.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/exec/exec_log_store.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/project/project_lifecycle.dart';
import 'package:pw_agent/agent/turn/turn_changeset_service.dart';
import 'package:pw_agent/core/data/chat_repository.dart';
import 'package:pw_agent/core/data/settings_repository.dart';

/// Полное удаление чата: строки базы, логи, снимки файлов и аренда карточек.
///
/// Один общий путь для удаления из списка чатов и для очистки истории.
/// Каскад внешних ключей убирает сообщения и задачи, но файлы лежат вне
/// SQLite, поэтому каждому потомку нужна своя очистка.
@lazySingleton
class ChatDeletionService {
  ChatDeletionService(
    this._chats,
    this._settings,
    this._broker,
    this._logs,
    this._turnChangesets,
    this._projects,
    this._stopper,
  );

  final ChatRepository _chats;
  final SettingsRepository _settings;
  final InteractionBroker _broker;
  final ExecLogStore _logs;
  final TurnChangesetService _turnChangesets;
  final ProjectLifecycleService _projects;
  final ChatRunStopper _stopper;

  /// Мягко удаляет чат вместе со скрытыми потомками и возвращает id скрытых
  /// строк.
  ///
  /// Данные и файлы остаются на месте: короткое окно undo должно вернуть чат
  /// целиком, а не пустую оболочку. Ход останавливается сразу, а карточки
  /// снимаются: продолжать работу в скрытом чате нельзя. Новая строка с
  /// `deletedAt` появится в списке только после [purge].
  Future<List<String>> softDelete(String chatId, {DateTime? at}) async {
    final marked = await markDeleted(chatId, at: at);
    await afterSoftDelete(chatId, marked);
    return marked;
  }

  /// Помечает чат и потомков скрытыми, не трогая запуски и карточки.
  ///
  /// Отдельно от [afterSoftDelete]: сервис undo фиксирует метку и снимок в
  /// одной транзакции, а побочные эффекты выполняет после коммита.
  Future<List<String>> markDeleted(String chatId, {DateTime? at}) =>
      _chats.softDeleteChat(chatId, (at ?? DateTime.now()).toUtc());

  /// Останавливает ход и снимает карточки после мягкого удаления.
  ///
  /// Открытый экран закрывается даже для уже скрытого чата: событие всё
  /// равно нужно, иначе окно продолжало бы показывать пустую запись.
  Future<void> afterSoftDelete(String rootId, List<String> marked) async {
    if (marked.isEmpty) {
      _stopper.notifyChatDeleted(rootId);
      return;
    }
    for (final id in marked) {
      await _stopper.stopChat(id);
      _broker.clearChatGrants(id);
    }
    _stopper.notifyChatDeleted(rootId);
  }

  /// Физически удаляет мягко удалённый чат после истечения окна undo.
  ///
  /// Тот же путь, что у обычного удаления, но поиск дерева включает скрытые
  /// строки: иначе после мягкого удаления потомки уже не находились бы.
  ///
  /// Видимый чат не трогается: снимок журнала не должен удалять объект,
  /// который успели восстановить или который никогда не скрывали.
  Future<List<String>> purge(String chatId) async {
    if (!await _chats.isSoftDeleted(chatId)) return const [];
    final tree = await _chats.chatAndDescendants(chatId, includeDeleted: true);
    if (tree.isEmpty) return const [];
    return deleteTree(tree);
  }

  /// Останавливает ход и удаляет чат вместе со скрытыми потомками:
  /// субагентами и боковыми ветками.
  ///
  /// Отсутствующий чат не считается ошибкой: список мог устареть, а повторное
  /// удаление уже удалённого не должно ломать очистку остальных.
  ///
  /// Возвращает id всех удалённых чатов, включая скрытых потомков: вызывающий
  /// (HTTP-маршрут) публикует `chatDeleted` по каждому из них. Для уже
  /// отсутствующего чата возвращается его собственный id — открытый экран
  /// всё равно нужно закрыть.
  Future<List<String>> delete(String chatId) async {
    final tree = await _chats.chatAndDescendants(chatId);
    if (tree.isEmpty) {
      // Чат уже удалён, но открытый экран мог остаться: повторное удаление
      // из другого окна должно закрыть его, а не промолчать.
      _stopper.notifyChatDeleted(chatId);
      return [chatId];
    }
    return deleteTree(tree);
  }

  /// Удаляет уже собранное дерево чатов.
  ///
  /// [tree] должен идти от самых глубоких потомков к корню: очистке истории
  /// выгодно собрать его один раз на снимке базы, а не читать все чаты для
  /// каждого корня.
  ///
  /// Возвращает id удалённых чатов в порядке [tree].
  Future<List<String>> deleteTree(List<Chat> tree) async {
    if (tree.isEmpty) return const [];
    final projectIds = <String>{for (final chat in tree) ?chat.projectId};
    for (final chat in tree) {
      await _stopper.stopChat(chat.id);
    }
    // Дети идут раньше родителя: к моменту удаления родителя его потомков
    // уже нет, и рекурсия в репозитории ничего не пропустит.
    for (final chat in tree) {
      await _chats.deleteChat(chat.id);
      await _settings.deleteChatData(chat.id);
      _broker.clearChatGrants(chat.id);
      await _logs.deleteChat(chat.id);
      await _turnChangesets.store.deleteChat(chat.id);
      // Открытый экран этого чата должен закрыться, а не перечитывать
      // пустую запись. Уведомление идёт после очистки данных: к этому
      // моменту повторное чтение уже не вернёт удалённый чат.
      _stopper.notifyChatDeleted(chat.id);
    }
    for (final projectId in projectIds) {
      await _projects.releaseIfEmpty(projectId);
    }
    return [for (final chat in tree) chat.id];
  }
}
