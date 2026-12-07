import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/ui/ui.dart';
import 'package:pw_agent/agent/domain/draft_crdt.dart';

/// Пара цветов каретки: фон и контрастный текст подписи.
typedef DraftCursorColor = ({Color background, Color foreground});

/// Рисует каретки других окон поверх поля ввода.
///
/// Текст поля и слой курсоров лежат в одном [Stack], поэтому координаты
/// считаются тем же [TextPainter], что и у строки. Позиция берётся из
/// [TextPainter.getOffsetForCaret] и сдвигается на вертикальный отступ поля.
/// Если текст прокручен, верхние строки могут не совпасть: это подсказка
/// присутствия, а не выделение и не часть документа.
class DraftCursorOverlay extends StatelessWidget {
  const DraftCursorOverlay({
    required this.text,
    required this.cursors,
    required this.textStyle,
    required this.verticalPadding,
    this.palette,
    super.key,
  });

  final String text;
  final List<DraftCursor> cursors;
  final TextStyle? textStyle;
  final double verticalPadding;

  /// Цвета кареток. `null` — взять из темы.
  final List<DraftCursorColor>? palette;

  @override
  Widget build(BuildContext context) {
    if (cursors.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final names = cursors.map((cursor) => cursor.deviceName).join(', ');
    return Semantics(
      label: names,
      child: IgnorePointer(
        child: CustomPaint(
          painter: _CursorPainter(
            text: text,
            cursors: cursors,
            style: DefaultTextStyle.of(context).style.merge(textStyle),
            labelStyle: theme.textTheme.labelSmall,
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            verticalPadding: verticalPadding,
            palette: palette ?? _themePalette(theme.colorScheme),
          ),
        ),
      ),
    );
  }

  /// Каретки берут семантические цвета темы вместе с парным цветом текста,
  /// поэтому подпись остаётся читаемой и в светлой, и в тёмной теме.
  static List<DraftCursorColor> _themePalette(ColorScheme scheme) => [
    (background: scheme.primary, foreground: scheme.onPrimary),
    (background: scheme.tertiary, foreground: scheme.onTertiary),
    (background: scheme.secondary, foreground: scheme.onSecondary),
    (background: scheme.error, foreground: scheme.onError),
  ];
}

class _CursorPainter extends CustomPainter {
  _CursorPainter({
    required this.text,
    required this.cursors,
    required this.style,
    required this.labelStyle,
    required this.textDirection,
    required this.textScaler,
    required this.verticalPadding,
    required this.palette,
  });

  final String text;
  final List<DraftCursor> cursors;
  final TextStyle style;
  final TextStyle? labelStyle;
  final TextDirection textDirection;
  final TextScaler textScaler;
  final double verticalPadding;
  final List<DraftCursorColor> palette;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || palette.isEmpty) return;
    final body = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout(maxWidth: size.width);
    for (final cursor in cursors) {
      final offset = cursor.offset.clamp(0, text.length);
      final caret = body.getOffsetForCaret(
        TextPosition(offset: offset),
        Rect.zero,
      );
      final colors = palette[cursor.sessionId.hashCode.abs() % palette.length];
      final left = caret.dx
          .clamp(0.0, math.max(0.0, size.width - AppSpacing.xs / 2))
          .toDouble();
      final top = verticalPadding + caret.dy;
      final height = body.preferredLineHeight;
      canvas.drawRect(
        Rect.fromLTWH(left, top, AppSpacing.xs / 2, height),
        Paint()..color = colors.background,
      );
      _paintLabel(canvas, cursor.deviceName, colors, left, top, height, size);
    }
  }

  void _paintLabel(
    Canvas canvas,
    String name,
    DraftCursorColor colors,
    double caretX,
    double caretTop,
    double caretHeight,
    Size size,
  ) {
    if (name.isEmpty) return;
    final label = TextPainter(
      text: TextSpan(
        text: name,
        style: (labelStyle ?? const TextStyle()).copyWith(
          fontWeight: FontWeight.w600,
          color: colors.foreground,
        ),
      ),
      textDirection: textDirection,
      textScaler: textScaler,
      maxLines: 1,
      ellipsis: '…',
    )..layout(maxWidth: math.max(0, size.width - AppSpacing.sm));
    final labelX = (caretX - label.width / 2)
        .clamp(0.0, math.max(0.0, size.width - label.width - AppSpacing.xs))
        .toDouble();
    var labelY = caretTop - label.height - AppSpacing.xs / 2;
    if (labelY < 0) labelY = caretTop + caretHeight + AppSpacing.xs / 4;
    final rect = Rect.fromLTWH(
      labelX - AppSpacing.xs / 2,
      labelY - AppSpacing.xs / 4,
      label.width + AppSpacing.xs,
      label.height + AppSpacing.xs / 2,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(rect, const Radius.circular(AppRadius.sm)),
      Paint()..color = colors.background,
    );
    label.paint(canvas, Offset(labelX, labelY));
  }

  @override
  bool shouldRepaint(_CursorPainter oldDelegate) =>
      oldDelegate.text != text ||
      oldDelegate.style != style ||
      oldDelegate.labelStyle != labelStyle ||
      oldDelegate.verticalPadding != verticalPadding ||
      !listEquals(oldDelegate.palette, palette) ||
      !_sameCursors(oldDelegate.cursors, cursors);

  static bool _sameCursors(List<DraftCursor> a, List<DraftCursor> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}
