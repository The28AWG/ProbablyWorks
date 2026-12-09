import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:pw_agent/core/error/app_failure.dart';
import 'package:pw_agent/core/util/cancel_token.dart';
import 'package:pw_agent/providers/ai/llm_port.dart';
import 'package:pw_agent/providers/ai/llm_retry.dart';
import 'package:test/test.dart';

void main() {
  LlmFailure transportFailure() => llmFailureOfTransport(
    const SocketException('connection closed before full header was received'),
  );

  group('LlmRetryPolicy', () {
    test('retries only retryable failures within the attempt limit', () {
      const policy = LlmRetryPolicy(maxAttempts: 3);
      expect(policy.canRetry(transportFailure(), 0), isTrue);
      expect(policy.canRetry(transportFailure(), 1), isTrue);
      expect(policy.canRetry(transportFailure(), 2), isFalse);
      expect(policy.canRetry(const LlmFailure('bad request'), 0), isFalse);
    });

    test('does not retry when Retry-After is longer than the limit', () {
      const policy = LlmRetryPolicy(maxRetryAfter: Duration(seconds: 30));
      final failure = LlmFailure(
        'slow down',
        retryable: true,
        retryAfter: const Duration(seconds: 60),
      );
      expect(policy.canRetry(failure, 0), isFalse);
    });

    test('grows the delay exponentially and caps it', () {
      const policy = LlmRetryPolicy(
        baseDelay: Duration(seconds: 1),
        maxDelay: Duration(seconds: 5),
      );
      expect(policy.delayFor(0), const Duration(seconds: 1));
      expect(policy.delayFor(1), const Duration(seconds: 2));
      expect(policy.delayFor(2), const Duration(seconds: 4));
      expect(policy.delayFor(3), const Duration(seconds: 5));
      expect(policy.delayFor(10), const Duration(seconds: 5));
    });

    test('server Retry-After wins over the backoff', () {
      const policy = LlmRetryPolicy(baseDelay: Duration(seconds: 1));
      expect(
        policy.delayFor(0, retryAfter: const Duration(seconds: 7)),
        const Duration(seconds: 7),
      );
      expect(
        policy.delayFor(3, retryAfter: const Duration(milliseconds: 100)),
        const Duration(seconds: 8),
      );
    });

    test('disabled policy never retries', () {
      expect(LlmRetryPolicy.disabled.canRetry(transportFailure(), 0), isFalse);
    });
  });

  group('transport classification', () {
    test('keeps an existing LlmFailure as is', () {
      const failure = LlmFailure('provider said no');
      expect(llmFailureOfTransport(failure), same(failure));
    });

    test('marks network, TLS, timeout and malformed responses retryable', () {
      final errors = <Object>[
        const SocketException('reset by peer'),
        const HttpException('connection closed'),
        const HandshakeException('certificate rejected'),
        const TlsException('bad record'),
        TimeoutException('idle for 60s'),
        const OSError('network is down'),
        const FormatException('unexpected end of input'),
        const FileSystemException('transient read failure'),
        http.ClientException('connection closed before full header'),
      ];
      for (final error in errors) {
        final failure = llmFailureOfTransport(error);
        expect(failure.retryable, isTrue, reason: '$error must be retryable');
      }
    });

    test('does not retry an unknown programming error', () {
      final failure = llmFailureOfTransport(StateError('bad state'));
      expect(failure.retryable, isFalse);
      expect(failure.message, contains('bad state'));
    });
  });

  group('Retry-After', () {
    test('parses seconds and HTTP dates', () {
      expect(parseRetryAfter('5'), const Duration(seconds: 5));
      expect(parseRetryAfter('-2'), Duration.zero);
      final date = HttpDate.format(
        DateTime.now().toUtc().add(const Duration(seconds: 10)),
      );
      final parsed = parseRetryAfter(date);
      expect(parsed, isNotNull);
      expect(parsed!.inSeconds, inInclusiveRange(8, 10));
      expect(parseRetryAfter('not a date'), isNull);
      expect(parseRetryAfter(''), isNull);
    });

    test('finds the header regardless of case', () {
      expect(
        retryAfterFromHeaders(const {'Retry-After': '12'}),
        const Duration(seconds: 12),
      );
      expect(
        retryAfterFromHeaders(const {'retry-after': '3'}),
        const Duration(seconds: 3),
      );
      expect(retryAfterFromHeaders(const {'other': '3'}), isNull);
    });
  });

  group('LlmRetryRunner.run', () {
    test('retries a transport error and returns the later result', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      final result = await runner.run(() async {
        attempts++;
        if (attempts == 1) throw const SocketException('connection reset');
        return 'ok';
      });
      expect(result, 'ok');
      expect(attempts, 2);
    });

    test('does not retry a non-retryable failure', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      await expectLater(
        runner.run(() async {
          attempts++;
          throw const LlmFailure('bad request');
        }),
        throwsA(
          isA<LlmFailure>().having((f) => f.message, 'message', 'bad request'),
        ),
      );
      expect(attempts, 1);
    });

    test('stops after the configured number of attempts', () async {
      const runner = LlmRetryRunner(
        LlmRetryPolicy(maxAttempts: 3, baseDelay: Duration.zero),
      );
      var attempts = 0;
      await expectLater(
        runner.run(() async {
          attempts++;
          throw const SocketException('still down');
        }),
        throwsA(
          isA<LlmFailure>().having((f) => f.retryable, 'retryable', true),
        ),
      );
      expect(attempts, 3);
    });

    test('rethrows an unknown error as is and does not retry it', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      await expectLater(
        runner.run(() async {
          attempts++;
          throw StateError('programming error');
        }),
        throwsA(isA<StateError>()),
      );
      expect(attempts, 1);
    });

    test('cancellation interrupts the pause without another attempt', () async {
      const runner = LlmRetryRunner(
        LlmRetryPolicy(baseDelay: Duration(seconds: 30)),
      );
      final cancel = CancelToken();
      var attempts = 0;
      await expectLater(
        runner.run(
          () async {
            attempts++;
            throw const SocketException('down');
          },
          cancel: cancel,
          onRetry: (_, _) => cancel.cancel(),
        ),
        throwsA(isA<LlmFailure>()),
      );
      expect(attempts, 1);
    });
  });

  group('LlmRetryRunner.stream', () {
    test('restarts after partial output and lets the caller drop it', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      final buffer = StringBuffer();
      final events = <LlmEvent>[];
      Stream<LlmEvent> cut() async* {
        yield const LlmTextDelta('partial');
        throw const SocketException('cut');
      }

      await for (final event in runner.stream(() {
        attempts++;
        if (attempts == 1) return cut();
        return Stream<LlmEvent>.fromIterable(const [
          LlmTextDelta('answer'),
          LlmCompleted(finishReason: 'stop'),
        ]);
      }, onRestart: buffer.clear)) {
        events.add(event);
        if (event is LlmTextDelta) buffer.write(event.text);
      }
      expect(attempts, 2);
      expect(buffer.toString(), 'answer');
      expect(events.whereType<LlmCompleted>(), hasLength(1));
    });

    test('treats a stream without completion as broken', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      final events = await runner.stream(() {
        attempts++;
        if (attempts == 1) {
          return Stream.value(const LlmTextDelta('cut'));
        }
        return Stream.fromIterable(const [LlmTextDelta('ok'), LlmCompleted()]);
      }).toList();
      expect(attempts, 2);
      expect(events.whereType<LlmTextDelta>().map((e) => e.text), [
        'cut',
        'ok',
      ]);
      expect(events.whereType<LlmCompleted>(), hasLength(1));
    });

    test('ignores a transport error after LlmCompleted', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      final events = await runner.stream(() async* {
        attempts++;
        yield const LlmCompleted();
        throw const SocketException('closed after completion');
      }).toList();
      expect(attempts, 1);
      expect(events.whereType<LlmCompleted>(), hasLength(1));
    });

    test('does not retry a non-retryable stream error', () async {
      const runner = LlmRetryRunner(LlmRetryPolicy(baseDelay: Duration.zero));
      var attempts = 0;
      await expectLater(
        runner.stream(() {
          attempts++;
          return Stream<LlmEvent>.error(const LlmFailure('bad request'));
        }).toList(),
        throwsA(isA<LlmFailure>()),
      );
      expect(attempts, 1);
    });
  });
}
