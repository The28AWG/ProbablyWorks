import 'package:logging/logging.dart';
import 'package:pw_agent/agent/domain/auto_model_routing.dart';
import 'package:pw_agent/core/data/settings_repository.dart';
import 'package:pw_agent/core/util/redactor.dart';
import 'package:pw_agent/core/util/text_clip.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/model_catalog.dart';

/// Оценка сложности запроса для автоматического выбора модели.
///
/// Оценка детерминированная: те же сигналы и порог всегда дают тот же выбор.
/// Это важнее «умной» классификации другой моделью: выбор не тратит токены,
/// не зависит от доступности классификатора и объясняется в логе.
final class TaskComplexityAssessment {
  const TaskComplexityAssessment({
    required this.score,
    required this.threshold,
    required this.reasons,
  });

  /// Сумма весов сработавших сигналов.
  final int score;

  /// Порог, при котором запрос считается сложным.
  final int threshold;

  /// Человекочитаемые причины: попадают в лог и документацию.
  final List<String> reasons;

  /// Нужна ли сильная модель.
  bool get isComplex => score >= threshold;

  /// Оценка близка к порогу: детерминированных сигналов уже недостаточно.
  bool get isAmbiguous => (score - threshold).abs() <= 1;

  /// Нужно ли спрашивать decide-модель в режиме [mode].
  bool needsDecision(AutoModelDecideMode mode) => switch (mode) {
    AutoModelDecideMode.off => false,
    AutoModelDecideMode.balanced => isAmbiguous,
    AutoModelDecideMode.generous => true,
  };

  /// Причины одной строкой для журнала.
  String get explanation =>
      reasons.isEmpty ? 'no complexity signals' : reasons.join(', ');
}

/// Автоматически выбранная модель и оценка, на которой основан выбор.
final class AutoModelSelection {
  const AutoModelSelection({
    required this.model,
    required this.assessment,
    required this.strong,
  });

  final String model;
  final TaskComplexityAssessment assessment;

  /// true — выбрана сильная модель, false — дешёвая.
  final bool strong;
}

/// Регулярные признаки кода: блок, diff или трассировка стека.
///
/// Это не разбор языка, а сигнал «запрос про код»: длинные вставки и diff
/// чаще требуют модели с большим окном и лучшим следованием инструкциям.
final _codePattern = RegExp(
  r'```|(?:^|\n)\s*(?:diff --git|@@|\+\+\+ |--- )'
  r'|Traceback \(most recent call last\)'
  r'|\.dart:\d+:\d+',
  multiLine: true,
);

/// Слова, которые в задачах этого приложения обычно означают разбор,
/// проектирование или изменение поведения, а не короткий вопрос.
final _complexPattern = RegExp(
  r'(?:architect|refactor|investigat|analy[sz]|diagnos|design|implement|migrat|optimi[sz]|securit|vulnerab|root\s+cause|debug|multi[-\s]?step)'
  r'|(?:архитектур|рефактор|исследу|проанализ|диагност|спроект|реализу|миграц|оптимиз|безопасн|уязвим|причин|разберись|расследу|сложн[а-яё]*\s+задач)',
  caseSensitive: false,
  unicode: true,
);

/// Считает сложность запроса по тексту и размеру истории.
///
/// [prompt] — последнее сообщение пользователя. [attachments] и [mentions]
/// относятся к нему же. [historyMessages] — вся история, которую видит модель:
/// длинный разговор повышает требования к окну и качеству модели. [compacted]
/// означает, что часть истории уже заменена сводкой: детали потеряны, и
/// ошибиться в них дороже.
///
/// Возвращает оценку с суммой весов и причинами. Сложность — `score >= threshold`.
TaskComplexityAssessment assessTaskComplexity({
  required String prompt,
  required int threshold,
  int attachments = 0,
  int mentions = 0,
  int historyMessages = 0,
  bool compacted = false,
}) {
  var score = 0;
  final reasons = <String>[];

  void add(int weight, String reason) {
    score += weight;
    reasons.add(reason);
  }

  final length = prompt.trim().length;
  if (length >= 4000) {
    add(2, 'very long request ($length chars)');
  } else if (length >= 1200) {
    add(1, 'long request ($length chars)');
  }
  if (attachments >= 3) {
    add(2, 'multiple attachments ($attachments)');
  } else if (attachments > 0) {
    add(1, 'attachment');
  }
  if (mentions >= 8) {
    add(2, 'many file mentions ($mentions)');
  } else if (mentions >= 3) {
    add(1, 'file mentions ($mentions)');
  }
  if (_codePattern.hasMatch(prompt)) add(1, 'code or diff');
  if (_complexPattern.hasMatch(prompt)) add(1, 'complex task wording');
  if (historyMessages >= 100) {
    add(2, 'very long history ($historyMessages messages)');
  } else if (historyMessages >= 40) {
    add(1, 'long history ($historyMessages messages)');
  }
  if (compacted) add(1, 'compacted history');

  return TaskComplexityAssessment(
    score: score,
    threshold: threshold,
    reasons: List.unmodifiable(reasons),
  );
}

/// Вызов decide-модели для уточнения маршрута.
typedef AutoModelDecider = Future<LlmDecision?> Function(
  LlmDecisionRequest request,
);

const _decideQuestion =
    'Pick the model tier for this request. When unsure, pick strong.';
const _decideYesCriteria =
    'Complex request: multiple steps, architecture, refactoring, debugging, '
    'migration, security, long code, analysis, or conflicting requirements.';
const _decideNoCriteria =
    'Routine request: a short question, rename, lookup, one small edit, or a '
    'single action without a long plan.';

/// Выбирает дешёвую или сильную модель по [assessment].
///
/// Возвращает null, если автоматический выбор выключен, сильная модель не
/// задана или подходящая модель недоступна каталогу. Модель без tool calling
/// не выбирается: агент не должен получить инструменты молча или упасть на
/// первом шаге. [requiredMimeTypes] — типы вложений текущего запроса: модель,
/// которая их не принимает, не выбирается, иначе ход упадёт на проверке файлов
/// уже после выбора.
///
/// [decide] вызывается только когда это разрешает режим
/// [SettingsRepository.keyAutoModelDecideMode], задана пригодная decide-модель
/// и [assessment] требует уточнения. Любая ошибка decide-модели оставляет
/// детерминированное решение.
///
/// Явный выбор пользователя и fallback сюда не попадают: вызывающая сторона
/// проверяет их раньше. [defaultModel] — запасная дешёвая модель, если
/// отдельная дешёвая не настроена или недоступна.
Future<AutoModelSelection?> resolveAutoModel({
  required Future<String?> Function(String key) readSetting,
  required ModelCatalogState catalog,
  required String? defaultModel,
  required TaskComplexityAssessment assessment,
  required String prompt,
  int attachments = 0,
  int mentions = 0,
  int historyMessages = 0,
  bool compacted = false,
  List<String> requiredMimeTypes = const [],
  AutoModelDecider? decide,
  Logger? log,
}) async {
  if (await readSetting(SettingsRepository.keyAutoModelSelection) != 'yes') {
    return null;
  }
  final strongConfigured =
      (await readSetting(SettingsRepository.keyAutoModelStrong))?.trim() ?? '';
  if (strongConfigured.isEmpty) return null;
  final strong = _usableModel(strongConfigured, catalog);
  if (strong == null) {
    log?.warning(
      'auto model skipped: strong model $strongConfigured is unavailable '
      'or has no tool calling',
    );
    return null;
  }
  final cheapConfigured =
      (await readSetting(SettingsRepository.keyAutoModelCheap))?.trim() ?? '';
  final cheap =
      _usableModel(cheapConfigured, catalog) ??
      _usableModel(defaultModel, catalog);
  if (cheap == null) {
    log?.warning(
      'auto model skipped: cheap model '
      '${cheapConfigured.isEmpty ? defaultModel : cheapConfigured} '
      'is unavailable or has no tool calling',
    );
    return null;
  }
  final decideMode = AutoModelDecideMode.parse(
    await readSetting(SettingsRepository.keyAutoModelDecideMode),
  );
  final decideModel =
      (await readSetting(SettingsRepository.keyAutoModelDecide))?.trim() ?? '';
  var strongChosen = assessment.isComplex;
  if (decide != null &&
      isDecideModelUsable(decideModel, catalog) &&
      assessment.needsDecision(decideMode)) {
    try {
      final decision = await decide(
        LlmDecisionRequest(
          model: decideModel,
          state: _decisionState(
            prompt: prompt,
            assessment: assessment,
            attachments: attachments,
            mentions: mentions,
            historyMessages: historyMessages,
            compacted: compacted,
          ),
          question: _decideQuestion,
          yesCriteria: _decideYesCriteria,
          noCriteria: _decideNoCriteria,
        ),
      );
      if (decision != null) {
        strongChosen = decision.value;
        log?.info(
          'auto model decision: ${decision.value ? 'strong' : 'cheap'} '
          'by $decideModel'
          '${decision.confidence == null ? '' : ' (confidence ${decision.confidence!.toStringAsFixed(2)})'}',
        );
      }
    } on Object catch (error) {
      log?.warning('auto model decision skipped: $error');
    }
  }
  final desired = strongChosen ? strong : cheap;
  final alternate = strongChosen ? cheap : strong;
  // Если нужная по сложности модель не принимает вложения, берём другую
  // настроенную: лучше продолжить ход на менее подходящей модели, чем упасть
  // на проверке файлов. Когда не принимает ни одна, возвращаем null — дальше
  // работает прежняя цепочка (модель по умолчанию).
  final chosen = _acceptsFiles(desired, requiredMimeTypes, catalog)
      ? desired
      : _acceptsFiles(alternate, requiredMimeTypes, catalog)
      ? alternate
      : null;
  if (chosen == null) {
    log?.warning(
      'auto model skipped: no configured model accepts attachments '
      '${requiredMimeTypes.join(', ')}',
    );
    return null;
  }
  return AutoModelSelection(
    model: chosen,
    assessment: assessment,
    strong: chosen == strong,
  );
}

/// Подходит ли модель для автоматического выбора: известна каталогу и умеет
/// вызывать инструменты.
///
/// Используется интерфейсом, чтобы не показывать «Auto», когда настроенная
/// сильная модель удалена или не умеет работать с инструментами.
bool isAutoModelUsable(String? id, ModelCatalogState catalog) =>
    _usableModel(id, catalog) != null;

/// Принимает ли модель [id] файл типа [mimeType] и подходит ли она автоматике.
///
/// Нужна проверке вложений до отправки: в режиме «Auto» фактическая модель
/// ещё не выбрана, поэтому нельзя ориентироваться только на модель по умолчанию.
bool autoModelAcceptsFile(
  String? id,
  String mimeType,
  ModelCatalogState catalog,
) {
  final model = _usableModel(id, catalog);
  return model != null && catalog.acceptsFile(model, mimeType);
}

/// Подходит ли [id] для decide-модели: модель известна каталогу и поддерживает
/// Decisions API.
bool isDecideModelUsable(String? id, ModelCatalogState catalog) {
  final value = id?.trim() ?? '';
  if (value.isEmpty) return false;
  return catalog.modelOf(value)?.supportsDecisions ?? false;
}

/// Короткое состояние для decide-модели: запрос и детерминированные сигналы.
///
/// Текст обрезается до 4000 символов: классификация не должна отправлять всю
/// историю или огромную вставку в ещё один платный запрос.
String _decisionState({
  required String prompt,
  required TaskComplexityAssessment assessment,
  required int attachments,
  required int mentions,
  required int historyMessages,
  required bool compacted,
}) => [
  'User request:',
  TextClip.headTail(Redactor.redact(prompt), maxChars: 4000),
  '',
  'Heuristic score: ${assessment.score}, threshold: ${assessment.threshold}.',
  'Signals: ${assessment.explanation}.',
  'Attachments: $attachments; file mentions: $mentions.',
  'History messages: $historyMessages.',
  'History compacted: ${compacted ? 'yes' : 'no'}.',
].join('\n');

/// Модель из каталога, которая точно умеет вызывать инструменты.
String? _usableModel(String? id, ModelCatalogState catalog) {
  final value = id?.trim() ?? '';
  if (value.isEmpty) return null;
  final live = catalog.modelOf(value);
  final saved = catalog.saved[value];
  final supportsTools = live?.supportsTools ?? saved?.supportsTools;
  return supportsTools == true ? value : null;
}

/// Принимает ли [model] все типы вложений из [mimeTypes].
bool _acceptsFiles(
  String model,
  List<String> mimeTypes,
  ModelCatalogState catalog,
) => mimeTypes.every((mimeType) => catalog.acceptsFile(model, mimeType));
