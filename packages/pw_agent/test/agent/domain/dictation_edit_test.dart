import 'package:pw_agent/agent/domain/dictation_edit.dart';
import 'package:test/test.dart';

Map<String, Object?> _decisionJson({
  String kind = 'edit',
  String status = 'applied',
}) => {
  'id': 'd1',
  'rawText': 'нет, это была летняя пора',
  'kind': kind,
  'status': status,
  'createdAt': '2026-12-06T10:00:00.000Z',
  'summary': 'Исправлено',
};

void main() {
  test('round-trips a decision', () {
    final decision = DictationDecision(
      id: 'd1',
      rawText: 'нет, это была летняя пора',
      kind: DictationEditKind.edit,
      status: DictationEditStatus.applied,
      createdAt: DateTime.utc(2026, 12, 6, 10),
      summary: 'Исправлено',
    );

    expect(DictationDecision.fromJson(decision.toJson()), decision);
  });

  test('rejects an unknown kind instead of resetting history', () {
    expect(
      () => DictationDecision.fromJson(_decisionJson(kind: 'rewrite')),
      throwsFormatException,
    );
  });

  test('rejects an unknown status instead of resetting history', () {
    expect(
      () => DictationDecision.fromJson(_decisionJson(status: 'skipped')),
      throwsFormatException,
    );
  });

  test('rejects an unparsable timestamp', () {
    final json = _decisionJson()..['createdAt'] = 'yesterday';
    expect(() => DictationDecision.fromJson(json), throwsFormatException);
  });

  test('parses a request with decisions and a previous draft', () {
    final request = DictationEditRequest.fromJson({
      'text': 'Однажды в зимнюю пору',
      'transcript': 'эээ нет это была летняя пора',
      'decisions': [_decisionJson()],
      'previousText': 'Однажды в пору',
    });

    expect(request.text, 'Однажды в зимнюю пору');
    expect(request.transcript, 'эээ нет это была летняя пора');
    expect(request.decisions.single.id, 'd1');
    expect(request.previousText, 'Однажды в пору');
  });

  test('rejects a decision without required fields', () {
    expect(
      () => DictationEditRequest.fromJson({
        'text': 'Черновик',
        'transcript': 'фраза',
        'decisions': [
          {'kind': 'edit', 'status': 'applied'},
        ],
      }),
      throwsFormatException,
    );
  });
}
