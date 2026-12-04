/// Доступ к Cubit-у диктовки из композера и настроек.
///
/// Cubit создаётся на профиль в рабочей области, поэтому один и тот же
/// экземпляр видят поле ввода и раздел настроек. В узких тестах области нет,
/// и кнопка микрофона просто не показывается.
library;

import 'package:flutter/widgets.dart';
import 'package:probably_works/features/dictation/presentation/dictation_cubit.dart';

class DictationScope extends InheritedWidget {
  const DictationScope({required this.cubit, required super.child, super.key});

  final DictationCubit cubit;

  static DictationCubit? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DictationScope>()?.cubit;

  @override
  bool updateShouldNotify(DictationScope oldWidget) => cubit != oldWidget.cubit;
}
