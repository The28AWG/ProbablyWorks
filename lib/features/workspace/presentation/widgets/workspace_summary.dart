import 'package:probably_works/l10n/generated/app_localizations.dart';
import 'package:pw_agent/agent/api/client_session_api.dart';

/// Короткая подпись рабочей области для баннера и уведомления.
///
/// Считается на клиенте, потому что домен не знает язык. Порядок частей
/// совпадает с тем, что увидит пользователь: сначала чаты, затем раздел,
/// который тоже переносится. Активный раздел «чаты» отдельно не называется:
/// его и так обозначает число чатов.
String workspaceSummary(AppLocalizations l10n, ClientWorkspace workspace) {
  final parts = <String>[
    if (workspace.chatCount > 0) l10n.workspaceChatCount(workspace.chatCount),
    if (workspace.activeArea != null &&
        workspace.activeArea != ClientWorkspaceArea.chats)
      _areaLabel(l10n, workspace.activeArea!),
  ];
  return parts.isEmpty ? l10n.workspaceSummaryEmpty : parts.join(' · ');
}

/// Название раздела для подписи рабочей области.
String _areaLabel(AppLocalizations l10n, ClientWorkspaceArea area) =>
    switch (area) {
      ClientWorkspaceArea.chats => l10n.workspaceChatsTitle,
      ClientWorkspaceArea.inbox => l10n.navInbox,
      ClientWorkspaceArea.agent => l10n.navAgent,
      ClientWorkspaceArea.projects => l10n.navProjects,
      ClientWorkspaceArea.hosts => l10n.navHosts,
      ClientWorkspaceArea.settings => l10n.navSettings,
    };
