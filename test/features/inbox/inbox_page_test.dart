import 'dart:async';

import 'package:app_ui/app_ui.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:probably_works/app/di/injection.dart';
import 'package:probably_works/app/locale/app_localization_delegates.dart';
import 'package:probably_works/app/ui/chat_snooze_menu.dart';
import 'package:probably_works/app/ui/local_host_presentation.dart';
import 'package:probably_works/core/platform/client_info.dart';
import 'package:probably_works/features/chats/presentation/bloc/chat_list_cubit.dart';
import 'package:probably_works/features/inbox/presentation/pages/inbox_page.dart';
import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/agent_api.dart';
import 'package:pw_agent/agent/api/attention_api.dart';
import 'package:pw_agent/agent/api/attention_snooze_api.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';
import 'package:pw_agent/agent/domain/action_origin.dart';
import 'package:pw_agent/agent/domain/chat_attention.dart';
import 'package:pw_agent/agent/domain/chat_models.dart';
import 'package:pw_agent/agent/domain/chat_snooze.dart';
import 'package:pw_agent/agent/domain/device_capabilities.dart';
import 'package:pw_agent/agent/interaction/edit_file_changes_request.dart';
import 'package:pw_agent/agent/interaction/interaction_broker.dart';
import 'package:pw_agent/agent/loop/agent_event.dart';
import 'package:pw_agent/core/data/chat_draft_store.dart';
import 'package:pw_agent/core/domain/host.dart';

void main() {
  testWidgets('shows the empty state when nothing needs attention', (
    tester,
  ) async {
    final api = _FakeInboxApi(AttentionSnapshot.empty);
    await _pump(tester, api);

    expect(find.text('Your inbox is empty'), findsOneWidget);
    expect(find.text('Approval needed'), findsNothing);
  });

  testWidgets('approves a card from the inbox', (tester) async {
    final host = Host(
      id: 'local',
      name: 'Local',
      kind: HostKind.local,
      createdAt: DateTime.utc(2026, 11, 27),
      updatedAt: DateTime.utc(2026, 11, 27),
    );
    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    final hostLabel = hostDisplayName(host, l10n);
    final api = _FakeInboxApi(
      AttentionSnapshot(
        revision: 1,
        items: [
          ChatAttention(
            chatId: 'c1',
            hostId: 'local',
            title: 'Fix the build',
            reasons: const {ChatAttentionReason.approval},
            approvals: const [
              ApprovalRequest(
                id: 'a1',
                chatId: 'c1',
                toolName: 'run_command',
                summary: 'flutter test',
                reason: 'Run the test command?',
              ),
            ],
            questions: const [],
            editFileChanges: const [],
            unreadCount: 0,
            lastReadSeq: 0,
            lastMessageSeq: 1,
            running: false,
            updatedAt: DateTime.utc(2026, 11, 27),
          ),
        ],
      ),
      hostList: [host],
    );
    await _pump(tester, api);

    expect(find.text('Approval needed'), findsOneWidget);
    expect(find.text('Fix the build · $hostLabel'), findsOneWidget);
    expect(find.textContaining('Local'), findsNothing);
    expect(find.text('Run the test command?'), findsOneWidget);

    await tester.tap(find.text('Approve'));
    await tester.pump();
    expect(api.actions, [ApprovalAction.allowOnce]);
  });

  testWidgets('a handed off chat explains where its decisions are made', (
    tester,
  ) async {
    final api =
        _FakeInboxApi(
            _attentionWithApprovals(const [
              ApprovalRequest(
                id: 'a1',
                chatId: 'c1',
                toolName: 'run_command',
                summary: 'flutter test',
                reason: 'Run the test command?',
              ),
            ]),
          )
          ..handoffs = ClientHandoffSnapshot(
            revision: 2,
            active: [
              ClientHandoffOwnerView(
                handoffId: 'h1',
                chatId: 'c1',
                ownerSessionId: 'phone',
                ownerDeviceName: 'iPhone',
                mode: ClientHandoffMode.move,
                generation: 1,
                acceptedAt: DateTime.utc(2026, 11, 27),
                ownedByCurrent: false,
              ),
            ],
          );
    await _pump(tester, api);

    // Подтверждение примет владелец: вместо кнопки — подсказка, где решать.
    expect(
      find.text(
        'The chat is controlled by iPhone. Decisions are accepted there.',
      ),
      findsOneWidget,
    );
    expect(find.text('Approve'), findsNothing);
    expect(find.text('Approve all (1)'), findsNothing);
    // Отказ остаётся: остановить действие можно с любого экрана.
    expect(find.text('Deny'), findsOneWidget);
  });

  testWidgets('a phone manifest hides diff but keeps approval actions', (
    tester,
  ) async {
    final api = _FakeInboxApi(
      _attentionWithApprovals(const [
        ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'Needs confirmation.',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
        ApprovalRequest(
          id: 'a2',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'other.txt',
          reason: 'Needs confirmation.',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
      ]),
    );
    await _pump(tester, api, capabilities: DeviceCapabilities.mobile);

    expect(find.text('Approve'), findsNWidgets(2));
    expect(find.text('Approve all (2)'), findsOneWidget);
    expect(find.byType(DiffView), findsNothing);
    expect(find.textContaining('This device cannot approve'), findsNothing);
  });

  testWidgets('a manifest without approval actions hides decisions and bulk', (
    tester,
  ) async {
    final api = _FakeInboxApi(
      _attentionWithApprovals(const [
        ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'Needs confirmation.',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
        ApprovalRequest(
          id: 'a2',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'other.txt',
          reason: 'Needs confirmation.',
          diff: '@@ -1 +1 @@\n-old\n+new',
        ),
      ]),
    );
    await _pump(tester, api, capabilities: const DeviceCapabilities());

    expect(find.text('Approve'), findsNothing);
    expect(find.text('Deny'), findsNothing);
    expect(find.text('Approve all (2)'), findsNothing);
    expect(find.byType(DiffView), findsNothing);
    expect(find.textContaining('This device cannot approve'), findsNWidgets(2));
  });

  testWidgets('untrusted decisions explain that a trusted device is needed', (
    tester,
  ) async {
    final api = _FakeInboxApi(
      _attentionWithApprovals(const [
        ApprovalRequest(
          id: 'a1',
          chatId: 'c1',
          toolName: 'run_command',
          summary: 'rm -rf build',
          reason: 'Needs confirmation.',
          risk: ApprovalRisk.destructive,
          requiresTrustedDevice: true,
        ),
        ApprovalRequest(
          id: 'a2',
          chatId: 'c1',
          toolName: 'write_file',
          summary: 'file.txt',
          reason: 'Needs confirmation.',
        ),
      ]),
    );
    await _pump(tester, api);

    expect(find.text('Destructive action'), findsOneWidget);
    expect(find.textContaining('trusted device'), findsOneWidget);
    // Безопасную карточку по-прежнему можно подтвердить, а опасную — только
    // отклонить; массовое действие не смешивает их.
    expect(find.text('Approve'), findsOneWidget);
    expect(find.text('Deny'), findsNWidgets(2));
    expect(find.text('Approve all (2)'), findsNothing);
  });

  testWidgets('keeps a typed answer with its question when the list reorders', (
    tester,
  ) async {
    ChatAttention question(
      String chatId,
      String questionId,
      DateTime updatedAt,
    ) => ChatAttention(
      chatId: chatId,
      hostId: 'local',
      title: 'Chat $chatId',
      reasons: const {ChatAttentionReason.question},
      approvals: const [],
      questions: [
        UserQuestion(
          id: questionId,
          chatId: chatId,
          text: 'Question $questionId',
        ),
      ],
      editFileChanges: const [],
      unreadCount: 0,
      lastReadSeq: 0,
      lastMessageSeq: 0,
      running: false,
      updatedAt: updatedAt,
    );

    final api = _FakeInboxApi(
      AttentionSnapshot(
        revision: 1,
        items: [
          question('c1', 'q1', DateTime.utc(2026, 11, 27, 12)),
          question('c2', 'q2', DateTime.utc(2026, 11, 27, 11)),
        ],
      ),
    );
    await _pump(tester, api);

    expect(find.byType(TextField), findsNWidgets(2));
    await tester.enterText(find.byType(TextField).at(0), 'answer for q1');
    await tester.pump();

    // Вопрос из второго чата стал свежее и поднялся выше. Поле ответа должно
    // переехать вместе со своим вопросом, а не остаться на прежней позиции.
    api.emit(
      AttentionSnapshot(
        revision: 2,
        items: [
          question('c2', 'q2', DateTime.utc(2026, 11, 27, 13)),
          question('c1', 'q1', DateTime.utc(2026, 11, 27, 12)),
        ],
      ),
    );
    await tester.pumpAndSettle();

    expect(
      tester.widget<TextField>(find.byType(TextField).at(0)).controller?.text,
      isEmpty,
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).at(1)).controller?.text,
      'answer for q1',
    );
  });

  testWidgets('snoozes a card and shows the deferred reminder', (tester) async {
    final until = DateTime.now().add(const Duration(hours: 3));
    final api = _FakeInboxApi(
      AttentionSnapshot(
        revision: 1,
        items: [
          ChatAttention(
            chatId: 'c1',
            hostId: 'local',
            title: 'Fix the build',
            reasons: const {ChatAttentionReason.unread},
            approvals: const [],
            questions: const [],
            editFileChanges: const [],
            unreadCount: 2,
            lastReadSeq: 0,
            lastMessageSeq: 2,
            running: false,
            updatedAt: DateTime.utc(2026, 11, 27),
          ),
        ],
        snoozed: [ChatSnooze(chatId: 'c2', until: until, revision: 1)],
      ),
      hostList: const [],
    );
    await _pump(tester, api);

    final l10n = await AppLocalizations.delegate.load(const Locale('en'));
    // Отложенный чат живёт в отдельном разделе: срок виден по подписи.
    expect(find.text('Snoozed'), findsOneWidget);
    expect(
      find.text('Snoozed until ${formatChatSnoozeUntil(l10n, until)}'),
      findsOneWidget,
    );

    await tester.tap(find.text('Return now'));
    await tester.pump();
    expect(api.unsnoozed, ['c2']);
  });

  testWidgets('the card action picks a snooze deadline', (tester) async {
    final api = _FakeInboxApi(
      AttentionSnapshot(
        revision: 1,
        items: [
          ChatAttention(
            chatId: 'c1',
            hostId: 'local',
            title: 'Fix the build',
            reasons: const {ChatAttentionReason.unread},
            approvals: const [],
            questions: const [],
            editFileChanges: const [],
            unreadCount: 1,
            lastReadSeq: 0,
            lastMessageSeq: 1,
            running: false,
            updatedAt: DateTime.utc(2026, 11, 27),
          ),
        ],
      ),
    );
    await _pump(tester, api);

    final before = DateTime.now();
    await tester.tap(find.text('Remind later'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('In an hour'));
    await tester.pumpAndSettle();

    expect(api.snoozed, hasLength(1));
    expect(api.snoozed.single.$1, 'c1');
    expect(
      api.snoozed.single.$2.difference(before),
      greaterThanOrEqualTo(const Duration(minutes: 59)),
    );
  });

  testWidgets('a server without snooze support hides the reminder', (
    tester,
  ) async {
    final api = _FakeInboxApi(
      AttentionSnapshot(
        revision: 1,
        items: [
          ChatAttention(
            chatId: 'c1',
            hostId: 'local',
            title: 'Fix the build',
            reasons: const {ChatAttentionReason.unread},
            approvals: const [],
            questions: const [],
            editFileChanges: const [],
            unreadCount: 1,
            lastReadSeq: 0,
            lastMessageSeq: 1,
            running: false,
            updatedAt: DateTime.utc(2026, 11, 27),
          ),
        ],
      ),
    )..snoozeAvailable = false;
    await _pump(tester, api);

    expect(find.text('Remind later'), findsNothing);
  });
}

AttentionSnapshot _attentionWithApprovals(List<ApprovalRequest> approvals) =>
    AttentionSnapshot(
      revision: 1,
      items: [
        ChatAttention(
          chatId: 'c1',
          hostId: 'local',
          title: 'Fix the build',
          reasons: const {ChatAttentionReason.approval},
          approvals: approvals,
          questions: const [],
          editFileChanges: const [],
          unreadCount: 0,
          lastReadSeq: 0,
          lastMessageSeq: 1,
          running: false,
          updatedAt: DateTime.utc(2026, 11, 27),
        ),
      ],
    );

Future<void> _pump(
  WidgetTester tester,
  _FakeInboxApi api, {
  DeviceCapabilities? capabilities,
}) async {
  if (capabilities != null) {
    final info = ClientInfo.fallback(capabilities: capabilities);
    getIt.registerSingleton<ClientInfo>(info);
    addTearDown(() => getIt.unregister<ClientInfo>());
  }
  final cubit = ChatListCubit(api, ChatDraftStore.unbound());
  addTearDown(() async {
    await cubit.close();
    await api.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light,
      locale: const Locale('en'),
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: BlocProvider.value(value: cubit, child: const InboxPage()),
    ),
  );
  await tester.pumpAndSettle();
}

final class _FakeInboxApi
    implements AgentApi, AttentionApi, AttentionSnoozeApi, ClientHandoffApi {
  _FakeInboxApi(this._snapshot, {this.hostList = const []});

  /// Снимок передач: по нему «Входящие» понимают, что решение примет другой
  /// экран.
  ClientHandoffSnapshot handoffs = const ClientHandoffSnapshot(revision: 1);

  AttentionSnapshot _snapshot;
  final List<Host> hostList;
  final _statuses = StreamController<AgentStatus>.broadcast();
  final _attention = StreamController<AttentionSnapshot>.broadcast();
  final _attentionDue = StreamController<String>.broadcast();
  final actions = <ApprovalAction>[];
  final snoozed = <(String, DateTime)>[];
  final unsnoozed = <String>[];
  var snoozeAvailable = true;

  /// Публикует новый снимок так же, как живой сервис.
  void emit(AttentionSnapshot snapshot) {
    _snapshot = snapshot;
    _attention.add(snapshot);
  }

  Future<void> dispose() async {
    await _statuses.close();
    await _attention.close();
    await _attentionDue.close();
  }

  @override
  Future<AttentionSnapshot> attention() async => _snapshot;

  @override
  Stream<AttentionSnapshot> get attentionChanges => _attention.stream;

  @override
  Future<void> dismissAttention(String chatId, {ActionOrigin? origin}) =>
      Future<void>.value();

  @override
  Future<void> snoozeAttention(String chatId, DateTime until) async {
    snoozed.add((chatId, until));
  }

  @override
  Future<void> unsnoozeAttention(String chatId) async {
    unsnoozed.add(chatId);
  }

  @override
  bool get supportsSnooze => snoozeAvailable;

  @override
  Stream<String> get attentionDue => _attentionDue.stream;

  @override
  Future<void> resolveApproval(
    String id,
    ApprovalAction action, {
    String? reason,
    ActionOrigin? origin,
  }) async {
    actions.add(action);
  }

  @override
  Future<void> answerQuestion(
    String id,
    String? text, {
    String? answerId,
    ActionOrigin? origin,
  }) => Future<void>.value();

  @override
  Future<void> resolveEditFileChanges(
    String id,
    EditFileChangesChoice choice, {
    ActionOrigin? origin,
  }) => Future<void>.value();

  @override
  AgentStatus get status => AgentStatus.online;

  @override
  Stream<AgentStatus> get statusChanges => _statuses.stream;

  @override
  Stream<List<Chat>> watchChats() => const Stream.empty();

  @override
  Stream<List<Host>> watchHosts() => Stream.value(hostList);

  @override
  Stream<AgentEvent> get events => const Stream.empty();

  @override
  Stream<ApprovalRequest> get approvals => const Stream.empty();

  @override
  Stream<UserQuestion> get questions => const Stream.empty();

  @override
  Stream<EditFileChangesRequest> get editChanges => const Stream.empty();

  @override
  Set<String> get runningChatIds => const {};

  @override
  Set<String> get waitingChatIds => const {};

  @override
  bool get supportsHandoff => true;

  @override
  bool get supportsWorkspace => false;

  @override
  Stream<ClientHandoffEvent> get handoffEvents =>
      const Stream<ClientHandoffEvent>.empty();

  @override
  Future<ClientHandoffSnapshot> refreshHandoffs() async => handoffs;

  @override
  Future<ClientHandoffRequestView> requestHandoff(
    String chatId, {
    required String targetSessionId,
    ClientHandoffMode mode = ClientHandoffMode.move,
    int? anchorSeq,
    bool workspace = false,
  }) => throw UnsupportedError('not used in this test');

  @override
  Future<void> acceptHandoff(String handoffId) =>
      throw UnsupportedError('not used in this test');

  @override
  Future<void> declineHandoff(String handoffId) =>
      throw UnsupportedError('not used in this test');

  @override
  Future<void> cancelHandoff(String handoffId) =>
      throw UnsupportedError('not used in this test');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('AgentApi is not used in this test');
}
