import 'package:equatable/equatable.dart';

/// Эфемерная часть открытого чата: текст ответа, рассуждение и живой вывод.
///
/// Эти значения меняются на каждый токен или кусок вывода. Держать их в
/// `ChatState` дорого: экран подписан на состояние целиком и перестраивал бы
/// шапку, панель внимания и композер на каждое изменение. Поэтому они живут
/// отдельно, в `ValueListenable`, а структурное состояние чата меняется только
/// на новые сообщения, шаги и карточки.
final class ChatStreamState extends Equatable {
  const ChatStreamState({
    this.text = '',
    this.reasoning = '',
    this.live = const {},
  });

  /// Пустое состояние: ничего не стримится и живого вывода нет.
  static const empty = ChatStreamState();

  /// Текст ответа, который ещё не стал сообщением.
  final String text;

  /// Рассуждение, которое ещё не стало шагом.
  final String reasoning;

  /// Живой вывод инструментов: id запуска → накопленный текст.
  final Map<String, String> live;

  ChatStreamState copyWith({
    String? text,
    String? reasoning,
    Map<String, String>? live,
  }) => ChatStreamState(
    text: text ?? this.text,
    reasoning: reasoning ?? this.reasoning,
    live: live ?? this.live,
  );

  @override
  List<Object?> get props => [text, reasoning, live];
}
