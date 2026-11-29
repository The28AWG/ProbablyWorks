import 'dart:convert';

/// Лёгкая страница гостевого экрана: один чат, только чтение или подтверждения.
///
/// Страница не требует Bearer-токена и не создаёт клиентскую сессию. Секрет
/// лежит во фрагменте ссылки (`#`), поэтому не попадает ни в журнал сервера,
/// ни в Referer. После подтверждения на исходном устройстве страница получает
/// узкую capability и опрашивает только этот чат.
final class GuestHandoffPage {
  const GuestHandoffPage._();

  /// Собирает страницу на языке пользователя.
  static String render({required bool russian}) {
    final strings = russian ? _russian : _english;
    const escape = HtmlEscape();
    return _template
        .replaceAll('__GUEST_STRINGS__', jsonEncode(strings))
        .replaceAll('__LANG__', russian ? 'ru' : 'en')
        .replaceAll('__TITLE__', escape.convert(strings['title']!));
  }

  static const _english = {
    'title': 'Open chat on this screen',
    'checking': 'Checking the link…',
    'invalid': 'This link is invalid or has expired. Open a new one on the main device.',
    'expired':
        'The access window has ended. Create a new link on the main device.',
    'chat': 'Chat',
    'scopeRead': 'Read only',
    'scopeApprove': 'Read and approve',
    'code': 'Code',
    'codeHint': 'Enter this code on the main device to confirm this screen.',
    'expires': 'Access is valid for',
    'waiting': 'Waiting for confirmation on the main device…',
    'approved': 'Connected',
    'noMessages': 'There are no messages in this chat yet.',
    'truncated': 'Showing the latest messages only.',
    'approvals': 'Waiting for a decision',
    'allowOnce': 'Allow once',
    'deny': 'Deny',
    'destructiveOnly': 'This action can only be approved on a trusted device.',
    'approvalFailed':
        'The decision was not accepted. The card may have changed.',
    'decisionDone': 'Decision sent',
    'running': 'The agent is working',
    'waitingAgent': 'The agent is waiting for a decision',
    'idle': 'Idle',
    'chatGone': 'This chat no longer exists. You can close this page.',
    'serverError': 'The server did not accept the request.',
    'retry': 'Retry',
    'user': 'You',
    'assistant': 'Agent',
    'system': 'System',
    'tools': 'Tools',
  };

  static const _russian = {
    'title': 'Открыть чат на этом экране',
    'checking': 'Проверяем ссылку…',
    'invalid': 'Ссылка недействительна или истекла. Откройте новую на основном устройстве.',
    'expired': 'Срок доступа закончился. Создайте новую ссылку на основном устройстве.',
    'chat': 'Чат',
    'scopeRead': 'Только чтение',
    'scopeApprove': 'Чтение и подтверждения',
    'code': 'Код',
    'codeHint':
        'Введите этот код на основном устройстве, чтобы подтвердить экран.',
    'expires': 'Доступ действует ещё',
    'waiting': 'Ждём подтверждения на основном устройстве…',
    'approved': 'Подключено',
    'noMessages': 'В этом чате пока нет сообщений.',
    'truncated': 'Показаны только последние сообщения.',
    'approvals': 'Ждёт решения',
    'allowOnce': 'Разрешить один раз',
    'deny': 'Отклонить',
    'destructiveOnly':
        'Это действие можно подтвердить только на доверенном устройстве.',
    'approvalFailed': 'Решение не принято. Возможно, карточка уже изменилась.',
    'decisionDone': 'Решение отправлено',
    'running': 'Агент работает',
    'waitingAgent': 'Агент ждёт решения',
    'idle': 'Свободен',
    'chatGone': 'Этого чата больше нет. Страницу можно закрыть.',
    'serverError': 'Сервер не принял запрос.',
    'retry': 'Повторить',
    'user': 'Вы',
    'assistant': 'Агент',
    'system': 'Система',
    'tools': 'Инструменты',
  };

  static const _template = r'''<!DOCTYPE html>
<html lang="__LANG__">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<meta name="referrer" content="no-referrer">
<title>ProbablyWorks</title>
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100vh;
    font-family: system-ui, -apple-system, "Segoe UI", sans-serif;
    background: #f4f5f7; color: #17191d;
    display: flex; justify-content: center;
    padding: 20px 16px 40px;
  }
  @media (prefers-color-scheme: dark) {
    body { background: #101317; color: #e8eaed; }
    .card { background: #181c22 !important; }
    .code { background: #252c35 !important; }
    .muted { color: #99a2ae !important; }
    .msg { background: #11151a !important; }
    .approval { background: #11151a !important; border-color: #2a313b !important; }
    button.secondary { background: #252c35 !important; color: #e8eaed !important; }
  }
  main { width: 100%; max-width: 760px; }
  h1 { font-size: 1.45rem; margin: 0 0 4px; }
  .card {
    background: #fff; border-radius: 18px; padding: 18px;
    box-shadow: 0 8px 30px rgba(0,0,0,.08); margin-top: 14px;
  }
  .muted { color: #5f6875; font-size: .9rem; }
  .row { display: flex; gap: 10px; align-items: baseline; justify-content: space-between; flex-wrap: wrap; }
  .chat { font-weight: 650; font-size: 1.15rem; margin: 6px 0 10px; }
  .code {
    font-family: ui-monospace, "SFMono-Regular", Menlo, monospace;
    font-size: 2rem; letter-spacing: .12em; font-weight: 700;
    padding: 10px 14px; border-radius: 12px; background: #eef1f5;
    display: inline-block; margin-top: 4px;
  }
  .status { min-height: 1.3em; font-size: .92rem; margin-top: 10px; }
  .status.error { color: #c03830; }
  .status.ok { color: #1f7a45; }
  .hidden { display: none !important; }
  .spinner {
    width: 18px; height: 18px; border-radius: 50%;
    border: 2px solid rgba(37,99,235,.25); border-top-color: #2563eb;
    animation: spin .8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
  .messages { display: grid; gap: 10px; margin-top: 12px; }
  .msg { background: #fafbfc; border-radius: 12px; padding: 11px 13px; }
  .who { font-size: .78rem; text-transform: uppercase; letter-spacing: .04em; color: #5f6875; margin-bottom: 4px; }
  .text { white-space: pre-wrap; overflow-wrap: anywhere; line-height: 1.45; }
  .tools { font-size: .82rem; color: #5f6875; margin-top: 5px; }
  .approval {
    border: 1px solid #d5dae2; border-radius: 13px; padding: 13px;
    background: #fafbfc; margin-top: 10px;
  }
  .approval-title { font-weight: 650; overflow-wrap: anywhere; }
  .approval-reason { font-size: .88rem; color: #5f6875; margin-top: 4px; overflow-wrap: anywhere; }
  .actions { display: flex; gap: 10px; flex-wrap: wrap; margin-top: 10px; }
  button {
    border: 0; border-radius: 12px; padding: 11px 14px;
    font: inherit; font-weight: 600; cursor: pointer;
    background: #2563eb; color: #fff; min-height: 44px;
  }
  button.secondary { background: #e8ecf2; color: #17191d; }
  button:disabled { opacity: .5; cursor: default; }
  .section-title { font-weight: 650; margin-top: 16px; }
</style>
</head>
<body>
<main>
  <h1>ProbablyWorks</h1>
  <div class="muted" id="subtitle">__TITLE__</div>

  <section class="card" id="loading">
    <div class="row"><span class="muted" id="checking"></span><span class="spinner"></span></div>
  </section>

  <!-- Ошибка живёт вне карточки загрузки: fatal скрывает её, поэтому сообщение
       внутри #loading было бы невидимым вместе со спиннером. -->
  <section class="card hidden" id="fatalCard">
    <p class="status error" id="fatal"></p>
  </section>

  <section class="card hidden" id="pending">
    <div class="row">
      <span class="muted" id="chatLabel"></span>
      <span class="muted" id="expiryPending"></span>
    </div>
    <div class="chat" id="chatTitle"></div>
    <div class="row">
      <div>
        <div class="muted" id="codeLabel"></div>
        <div class="code" id="code"></div>
      </div>
      <div class="muted" id="scopePending" style="max-width:260px"></div>
    </div>
    <p class="muted" id="codeHint"></p>
    <div class="row">
      <span class="muted" id="waiting"></span><span class="spinner"></span>
    </div>
  </section>

  <section class="card hidden" id="content">
    <div class="row">
      <span class="muted" id="chatLabel2"></span>
      <span class="muted" id="expiryChat"></span>
    </div>
    <div class="chat" id="chatTitle2"></div>
    <div class="row">
      <span class="muted" id="scopeChat"></span>
      <span class="muted" id="agentState"></span>
    </div>
    <div class="status" id="status"></div>
    <div class="section-title hidden" id="approvalsTitle"></div>
    <div id="approvals"></div>
    <div class="section-title hidden" id="truncated"></div>
    <div class="messages" id="messages"></div>
  </section>
</main>
<script>
const T = __GUEST_STRINGS__;
const $ = (id) => document.getElementById(id);
// Страница живёт по <prefix>/handoff, а API — под тем же префиксом:
// обратный прокси может смонтировать демон под путём (`https://host/pw`).
const API = location.pathname.replace(/\/handoff\/?$/, '') + '/api/v1/handoff';
const params = new URLSearchParams(location.hash.slice(1));
const secret = params.get('s') || '';
let grant = null;
let capability = '';
let localExpiresAt = 0;
let pollTimer = null;
let chatTimer = null;
let expired = false;
let lastMessageSignature = 'initial';

function setText(id, value) { $(id).textContent = value; }
function show(node) { node.classList.remove('hidden'); }
function hide(node) { node.classList.add('hidden'); }
function status(text, kind) {
  const node = $('status');
  node.textContent = text || '';
  node.className = 'status' + (kind ? ' ' + kind : '');
}
function fatal(text, ok) {
  hide($('loading'));
  hide($('pending'));
  hide($('content'));
  show($('fatalCard'));
  $('fatal').textContent = text;
  $('fatal').className = 'status ' + (ok ? 'ok' : 'error');
}

// Подпись устройства нужна только для сообщения на основном экране.
// Она не является идентификатором и не влияет на доступ.
function deviceName() {
  const ua = navigator.userAgent || '';
  if (/TV|SmartTV|AppleTV|Roku|CrKey/i.test(ua)) return 'TV';
  if (/iPad|Tablet/i.test(ua)) return 'Tablet';
  if (/iPhone/i.test(ua)) return 'iPhone';
  if (/Android/i.test(ua)) return 'Android';
  if (/Macintosh|Mac OS/i.test(ua)) return 'Mac';
  if (/Windows/i.test(ua)) return 'Windows';
  if (/Linux/i.test(ua)) return 'Linux';
  return 'Browser';
}

async function request(method, path, body, headers) {
  const response = await fetch(path, {
    method,
    headers: {'Content-Type': 'application/json', ...(headers || {})},
    body: body == null ? undefined : JSON.stringify(body),
    credentials: 'omit',
  });
  let json = null;
  try { json = await response.json(); } catch (_) {}
  if (!response.ok) {
    const message = json && json.error && (json.error.message || json.error.code);
    const error = new Error(message || T.serverError);
    error.code = json && json.error && json.error.code;
    throw error;
  }
  return json || {};
}

async function claim() {
  if (!secret) { fatal(T.invalid); return; }
  try {
    grant = await request('POST', API + '/claim', {secret, name: deviceName()});
    // Отсчёт ведём от часов гостя: абсолютный expiresAt на устройстве с
    // убежавшими часами показал бы ссылку истёкшей сразу.
    localExpiresAt = Date.now() + Math.max(0, Number(grant.expiresInMs) || 0);
    showPending();
    pollStatus();
  } catch (_) {
    fatal(T.invalid);
  }
}

function showPending() {
  setText('chatLabel', T.chat);
  setText('chatTitle', grant.chatTitle || grant.chatId);
  setText('codeLabel', T.code);
  setText('code', grant.code || '—');
  setText('codeHint', T.codeHint);
  setText('waiting', T.waiting);
  setText('scopePending',
    (grant.scope === 'approve' ? T.scopeApprove : T.scopeRead));
  hide($('loading'));
  show($('pending'));
}

function showContent() {
  hide($('pending'));
  show($('content'));
  setText('chatLabel2', T.chat);
  setText('chatTitle2', grant.chatTitle || grant.chatId);
  setText('scopeChat',
    (grant.scope === 'approve' ? T.scopeApprove : T.scopeRead));
  if (grant.scope === 'approve') {
    setText('approvalsTitle', T.approvals);
    show($('approvalsTitle'));
  }
}

async function pollStatus() {
  if (expired) return;
  if (Date.now() >= localExpiresAt) { expire(); return; }
  try {
    const data = await request('POST', API + '/status', {secret});
    if (data.status === 'approved' && data.capability) {
      grant = data;
      capability = data.capability;
      showContent();
      await refreshChat();
      chatTimer = setInterval(refreshChat, 2000);
      return;
    }
  } catch (error) {
    if (error.code === 'guest_handoff_invalid') { expire(); return; }
  }
  pollTimer = setTimeout(pollStatus, 1500);
}

async function refreshChat() {
  if (expired || !capability) return;
  if (Date.now() >= localExpiresAt) { expire(); return; }
  try {
    const data = await request('GET', API + '/chat', null,
      {'X-Handoff-Grant': capability});
    renderChat(data);
  } catch (error) {
    if (error.code === 'guest_handoff_invalid') { expire(); return; }
    if (error.code === 'chat_not_found') {
      if (chatTimer) clearInterval(chatTimer);
      chatTimer = null;
      status(T.chatGone, 'error');
      return;
    }
    status(T.serverError, 'error');
  }
}

function messageRole(role) {
  if (role === 'user') return T.user;
  if (role === 'assistant') return T.assistant;
  return T.system;
}

function renderChat(data) {
  const box = $('messages');
  const node = document.scrollingElement || document.documentElement;
  const wasNearBottom =
    node.scrollHeight - node.scrollTop - node.clientHeight < 80;
  setText('chatTitle2', data.chatTitle || data.chatId || grant.chatTitle);
  setText('agentState', data.running ? T.running : (data.waiting ? T.waitingAgent : T.idle));
  const messages = Array.isArray(data.messages) ? data.messages : [];
  // Подпись включает текст: правка сообщения или стриминг ответа меняют
  // содержимое без изменения числа сообщений.
  const signature = messages
    .map((message) => [
      message.seq,
      message.role,
      message.text || '',
      (Array.isArray(message.toolNames) ? message.toolNames : []).join(','),
    ].join('\u001f'))
    .join('\u001e');
  if (signature !== lastMessageSignature) {
    lastMessageSignature = signature;
    box.replaceChildren();
    if (messages.length === 0) {
      const empty = document.createElement('div');
      empty.className = 'muted';
      empty.textContent = T.noMessages;
      box.appendChild(empty);
    }
    for (const message of messages) {
      const item = document.createElement('div');
      item.className = 'msg';
      const who = document.createElement('div');
      who.className = 'who';
      who.textContent = messageRole(message.role);
      const text = document.createElement('div');
      text.className = 'text';
      text.textContent = message.text || '';
      item.appendChild(who);
      item.appendChild(text);
      const tools = Array.isArray(message.toolNames) ? message.toolNames : [];
      if (tools.length > 0) {
        const line = document.createElement('div');
        line.className = 'tools';
        line.textContent = T.tools + ': ' + tools.join(', ');
        item.appendChild(line);
      }
      box.appendChild(item);
    }
    if (wasNearBottom) node.scrollTop = node.scrollHeight;
  }
  if (data.truncated) show($('truncated')); else hide($('truncated'));
  setText('truncated', T.truncated);

  const approvals = Array.isArray(data.approvals) ? data.approvals : [];
  const list = $('approvals');
  list.replaceChildren();
  for (const approval of approvals) {
    const card = document.createElement('div');
    card.className = 'approval';
    const title = document.createElement('div');
    title.className = 'approval-title';
    title.textContent = approval.summary || approval.toolName || approval.id;
    const reason = document.createElement('div');
    reason.className = 'approval-reason';
    reason.textContent = approval.reason || '';
    card.appendChild(title);
    if (reason.textContent) card.appendChild(reason);

    const actions = document.createElement('div');
    actions.className = 'actions';
    if (approval.requiresTrustedDevice) {
      const note = document.createElement('div');
      note.className = 'approval-reason';
      note.textContent = T.destructiveOnly;
      actions.appendChild(note);
    } else {
      const allow = document.createElement('button');
      allow.textContent = T.allowOnce;
      allow.addEventListener('click', () => decide(approval.id, 'allowOnce', actions));
      actions.appendChild(allow);
    }
    const deny = document.createElement('button');
    deny.className = 'secondary';
    deny.textContent = T.deny;
    deny.addEventListener('click', () => decide(approval.id, 'deny', actions));
    actions.appendChild(deny);
    card.appendChild(actions);
    list.appendChild(card);
  }
}

async function decide(id, action, actions) {
  for (const button of actions.querySelectorAll('button')) button.disabled = true;
  try {
    await request('PUT', API + '/approvals/' + encodeURIComponent(id),
      {action}, {'X-Handoff-Grant': capability});
    status(T.decisionDone, 'ok');
    await refreshChat();
  } catch (error) {
    if (error.code === 'guest_handoff_invalid') { expire(); return; }
    status(T.approvalFailed, 'error');
    await refreshChat();
  }
}

function tick() {
  if (!grant || expired) return;
  const left = Math.max(0, localExpiresAt - Date.now());
  if (left <= 0) { expire(); return; }
  const mins = Math.floor(left / 60000);
  const secs = Math.floor((left % 60000) / 1000);
  const text = T.expires + ' ' + mins + ':' + String(secs).padStart(2, '0');
  setText('expiryPending', text);
  setText('expiryChat', text);
}

function expire() {
  if (expired) return;
  expired = true;
  if (pollTimer) clearTimeout(pollTimer);
  if (chatTimer) clearInterval(chatTimer);
  pollTimer = null;
  chatTimer = null;
  capability = '';
  fatal(T.expired);
}

setText('subtitle', T.title);
setText('checking', T.checking);
setInterval(tick, 1000);
claim();
</script>
</body>
</html>
''';
}
