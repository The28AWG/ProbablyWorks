import 'dart:convert';

/// Лёгкая страница для телефона: фото, файл и диктовка в открытый черновик.
///
/// Страница не требует Bearer-токена: секрет окна лежит во фрагменте ссылки
/// (`#`), поэтому не попадает ни в журнал сервера, ни в Referer. Все запросы
/// идут на тот же origin, что и страница, но с префиксом её пути: обратный
/// прокси может смонтировать демон под путём (`https://host/pw/companion`).
final class CompanionPage {
  const CompanionPage._();

  /// Собирает страницу на языке пользователя.
  static String render({required bool russian}) {
    final strings = russian ? _russian : _english;
    const escape = HtmlEscape();
    return _template
        .replaceAll('__COMPANION_STRINGS__', jsonEncode(strings))
        .replaceAll('__LANG__', russian ? 'ru' : 'en')
        .replaceAll('__TITLE__', escape.convert(strings['title']!))
        .replaceAll(
          '__TEXT_PLACEHOLDER__',
          escape.convert(strings['textPlaceholder']!),
        );
  }

  static const _english = {
    'title': 'Add to chat',
    'depositTitle': 'Context from phone',
    'checking': 'Checking the link…',
    'invalid':
        'This link is invalid or has expired. Open a new one on the computer.',
    'chat': 'Chat',
    'chooseChat': 'Chat for the context',
    'depositHint': 'The context appears in the draft as a quote. Check it and send from the computer.',
    'depositPlaceholder': 'Type, paste a link or a selected fragment',
    'addContext': 'Add context',
    'depositAdded': 'Context added to the draft',
    'paste': 'Paste',
    'pasteEmpty': 'The clipboard is empty.',
    'pasteUnsupported': 'The browser cannot read the clipboard.',
    'chatGone': 'This chat is no longer available. Reload the page.',
    'code': 'Code',
    'codeHint': 'Compare this code with the one on the computer.',
    'expires': 'Link is valid for',
    'photo': 'Take a photo',
    'file': 'Choose a file',
    'uploading': 'Uploading…',
    'uploaded': 'Added',
    'tooLarge': 'The file is too large.',
    'unsupported': 'This file type is not supported.',
    'noRoom': 'No more attachments can be added to this chat.',
    'dictate': 'Dictate',
    'stopDictation': 'Stop dictation',
    'dictationUnsupported':
        'Dictation is not supported by this browser; type the text instead.',
    'textPlaceholder': 'Type or dictate text for the draft',
    'addText': 'Add text',
    'textAdded': 'Text added',
    'emptyText': 'There is nothing to add.',
    'done': 'Done',
    'closed': 'Closed. You can return to the computer.',
    'serverError': 'The server did not accept the request.',
    'attachments': 'Attachments',
    'attachmentsLeft': 'Attachments left',
    'noAttachments': 'Attachments are disabled for this link.',
    'noText': 'Text is disabled for this link.',
    'retry': 'Retry',
    'limitChars': 'Text is too long.',
  };

  static const _russian = {
    'title': 'Добавить в чат',
    'depositTitle': 'Контекст с телефона',
    'checking': 'Проверяем ссылку…',
    'invalid':
        'Ссылка недействительна или истекла. Откройте новую на компьютере.',
    'chat': 'Чат',
    'chooseChat': 'Чат для контекста',
    'depositHint': 'Контекст появится в черновике цитатой. Проверьте его и отправьте с компьютера.',
    'depositPlaceholder': 'Наберите, вставьте ссылку или выделенный фрагмент',
    'addContext': 'Добавить контекст',
    'depositAdded': 'Контекст добавлен в черновик',
    'paste': 'Вставить',
    'pasteEmpty': 'Буфер обмена пуст.',
    'pasteUnsupported': 'Браузер не даёт прочитать буфер обмена.',
    'chatGone': 'Этот чат больше недоступен. Перезагрузите страницу.',
    'code': 'Код',
    'codeHint': 'Сравните код с кодом на компьютере.',
    'expires': 'Ссылка действует ещё',
    'photo': 'Сделать фото',
    'file': 'Выбрать файл',
    'uploading': 'Загружаем…',
    'uploaded': 'Добавлено',
    'tooLarge': 'Файл слишком большой.',
    'unsupported': 'Этот тип файла не поддерживается.',
    'noRoom': 'В этот чат больше нельзя добавить вложения.',
    'dictate': 'Диктовать',
    'stopDictation': 'Остановить диктовку',
    'dictationUnsupported': 'Браузер не умеет диктовку. Введите текст вручную.',
    'textPlaceholder': 'Наберите или продиктуйте текст для черновика',
    'addText': 'Добавить текст',
    'textAdded': 'Текст добавлен',
    'emptyText': 'Добавлять нечего.',
    'done': 'Готово',
    'closed': 'Готово. Можно вернуться к компьютеру.',
    'serverError': 'Сервер не принял запрос.',
    'attachments': 'Вложения',
    'attachmentsLeft': 'Осталось вложений',
    'noAttachments': 'Вложения для этой ссылки отключены.',
    'noText': 'Текст для этой ссылки отключён.',
    'retry': 'Повторить',
    'limitChars': 'Текст слишком длинный.',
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
    .box { background: #11151a !important; border-color: #2a313b !important; }
    .muted { color: #99a2ae !important; }
    button.secondary { background: #252c35 !important; color: #e8eaed !important; }
  }
  main { width: 100%; max-width: 560px; }
  h1 { font-size: 1.45rem; margin: 0 0 4px; }
  .card {
    background: #fff; border-radius: 18px; padding: 18px;
    box-shadow: 0 8px 30px rgba(0,0,0,.08); margin-top: 14px;
  }
  .muted { color: #5f6875; font-size: .9rem; }
  .row { display: flex; gap: 10px; align-items: baseline; justify-content: space-between; flex-wrap: wrap; }
  .chat { font-weight: 650; font-size: 1.1rem; margin: 6px 0 10px; }
  .code {
    font-family: ui-monospace, "SFMono-Regular", Menlo, monospace;
    font-size: 1.5rem; letter-spacing: .08em; font-weight: 700;
    padding: 6px 10px; border-radius: 10px; background: #eef1f5; display: inline-block;
  }
  @media (prefers-color-scheme: dark) { .code { background: #252c35; } }
  .actions { display: grid; gap: 10px; margin-top: 14px; }
  button, label.button {
    display: inline-flex; align-items: center; justify-content: center; gap: 8px;
    border: 0; border-radius: 13px; padding: 13px 15px;
    font: inherit; font-weight: 600; cursor: pointer;
    background: #2563eb; color: #fff; min-height: 48px;
  }
  button:disabled, label.button.disabled { opacity: .5; cursor: default; }
  button.secondary { background: #e8ecf2; color: #17191d; }
  textarea {
    width: 100%; min-height: 110px; resize: vertical;
    border-radius: 13px; border: 1px solid #d5dae2; padding: 12px;
    font: inherit; background: #fff; color: inherit;
  }
  @media (prefers-color-scheme: dark) {
    textarea { background: #11151a; border-color: #2a313b; }
  }
  .box {
    border: 1px solid #d5dae2; border-radius: 14px; padding: 14px;
    background: #fafbfc; margin-top: 14px;
  }
  .status { min-height: 1.3em; font-size: .92rem; margin-top: 10px; }
  .status.error { color: #c03830; }
  .status.ok { color: #1f7a45; }
  .list { margin: 8px 0 0; padding-left: 18px; font-size: .92rem; }
  .list li { margin: 3px 0; }
  input[type=file] { display: none; }
  .hidden { display: none !important; }
  .spinner {
    width: 18px; height: 18px; border-radius: 50%;
    border: 2px solid rgba(255,255,255,.45); border-top-color: #fff;
    animation: spin .8s linear infinite;
  }
  @keyframes spin { to { transform: rotate(360deg); } }
  .row-buttons { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
  .row-buttons.three { grid-template-columns: repeat(3, 1fr); }
  @media (max-width: 420px) {
    .row-buttons, .row-buttons.three { grid-template-columns: 1fr; }
  }
  select {
    width: 100%; min-height: 48px; border-radius: 13px;
    border: 1px solid #d5dae2; padding: 10px 12px;
    font: inherit; background: #fff; color: inherit;
  }
  @media (prefers-color-scheme: dark) {
    select { background: #11151a; border-color: #2a313b; }
  }
</style>
</head>
<body>
<main>
  <h1>ProbablyWorks</h1>
  <div class="muted" id="subtitle">__TITLE__</div>
  <section class="card" id="loading">
    <div class="row"><span class="muted" id="checking"></span><span class="spinner" style="border-color:#2563eb33;border-top-color:#2563eb"></span></div>
  </section>
  <!-- Ошибка живёт вне карточки загрузки: fatal скрывает её, поэтому сообщение
       внутри #loading было бы невидимым вместе со спиннером. -->
  <section class="card hidden" id="fatalCard">
    <p class="status error" id="fatal"></p>
  </section>
  <section class="card hidden" id="content">
    <div class="row">
      <span class="muted" id="chatLabel"></span>
      <span class="muted" id="expiry"></span>
    </div>
    <div class="chat" id="chatTitle"></div>
    <div class="row">
      <div>
        <div class="muted" id="codeLabel"></div>
        <div class="code" id="code"></div>
      </div>
      <div class="muted" id="codeHint" style="max-width:230px"></div>
    </div>

    <div class="box hidden" id="targetBox">
      <label class="muted" id="targetLabel" for="target"></label>
      <select id="target"></select>
    </div>

    <div class="box" id="attachmentsBox">
      <div class="row"><strong id="photoTitle"></strong><span class="muted" id="left"></span></div>
      <div class="actions row-buttons">
        <label class="button" id="cameraButton">
          <span>📷</span><span id="photoLabel"></span>
          <input type="file" id="camera" accept="image/*" capture="environment">
        </label>
        <label class="button secondary" id="fileButton">
          <span>📎</span><span id="fileLabel"></span>
          <input type="file" id="file">
        </label>
      </div>
      <ul class="list hidden" id="uploadedList"></ul>
    </div>

    <p class="muted hidden" id="depositHint"></p>
    <div class="box" id="textBox">
      <textarea id="text" placeholder="__TEXT_PLACEHOLDER__"></textarea>
      <div class="actions row-buttons three">
        <button class="secondary" id="dictate" type="button">🎙 <span id="dictateLabel"></span></button>
        <button class="secondary" id="paste" type="button">📋 <span id="pasteLabel"></span></button>
        <button id="addText" type="button"><span id="addTextLabel"></span></button>
      </div>
    </div>

    <div class="status" id="status"></div>
    <div class="actions">
      <button class="secondary" id="done" type="button"><span id="doneLabel"></span></button>
    </div>
  </section>
</main>
<script>
const T = __COMPANION_STRINGS__;
const $ = (id) => document.getElementById(id);
// Страница живёт по <prefix>/companion, а API — под тем же префиксом:
// обратный прокси может смонтировать демон под путём (`--companion-url
// https://host/pw`). Без префикса остаётся обычный `/api/v1/companion`.
const COMPANION_API =
  location.pathname.replace(/\/companion\/?$/, '') + '/api/v1/companion';
const params = new URLSearchParams(location.hash.slice(1));
const secret = params.get('s') || '';
const codeFromQr = params.get('c') || '';
let grant = null;
let busy = false;
let recognition = null;
let listening = false;
let uploadSeq = 0;
// Текст, который уже был в поле до диктовки, и распознанные финальные слова.
// Промежуточные результаты нельзя дописывать к полю: браузер присылает всю
// фразу заново, и слова дублировались бы.
let dictationBase = '';
let dictationFinal = '';
let dictationFinalIndex = -1;

function setText(id, value) { $(id).textContent = value; }
function show(node) { node.classList.remove('hidden'); }
function hide(node) { node.classList.add('hidden'); }
function status(text, kind) {
  const node = $('status');
  node.textContent = text || '';
  node.className = 'status' + (kind ? ' ' + kind : '');
}
function fatal(text) {
  hide($('loading'));
  hide($('content'));
  show($('fatalCard'));
  $('fatal').textContent = text;
}
function newId() {
  if (globalThis.crypto && crypto.randomUUID) return crypto.randomUUID();
  return 'u' + Date.now().toString(36) + Math.random().toString(36).slice(2, 12);
}

// Целевой чат выбирается из списка, который прислал рабочий экран.
// Пустое значение означает старый сервер: цель — единственный чат окна.
function currentTargetId() {
  const select = $('target');
  return (select && select.value) || grant.chatId || '';
}

function targetTitle(id) {
  const found = (grant.chats || []).find((chat) => chat.id === id);
  // Пустой заголовок означает только что созданный чат: показываем его id,
  // а не заголовок основного чата — иначе подпись указывала бы не туда.
  if (found) return found.title || found.id;
  return grant.chatTitle || id;
}

// Ссылка распознаётся без отдельного селектора: одно поле принимает и
// выделенный текст, и URL, а тип нужен только подписи события.
function depositKind(text) {
  const value = text.trim();
  try {
    const url = new URL(value);
    if (url.protocol === 'http:' || url.protocol === 'https:') return 'url';
  } catch (_) {}
  return 'text';
}

function applyTarget() {
  const chats = grant.chats || [];
  if (chats.length <= 1) {
    hide($('targetBox'));
    setText('chatTitle', targetTitle(chats.length ? chats[0].id : grant.chatId));
    return;
  }
  const select = $('target');
  if (select.options.length === 0) {
    for (const chat of chats) {
      const option = document.createElement('option');
      option.value = chat.id;
      option.textContent = chat.title || chat.id;
      select.appendChild(option);
    }
    select.value = grant.chatId || chats[0].id;
  }
  setText('targetLabel', T.chooseChat);
  setText('chatTitle', targetTitle(currentTargetId()));
  show($('targetBox'));
}
async function post(path, body, withGrant = true) {
  const headers = { 'Content-Type': 'application/json' };
  if (withGrant) headers['X-Companion-Grant'] = secret;
  const response = await fetch(path, {
    method: 'POST', headers, body: JSON.stringify(body), credentials: 'omit',
  });
  let json = null;
  try { json = await response.json(); } catch (_) {}
  if (!response.ok) {
    const message = json && json.error && (json.error.message || json.error.code);
    const error = new Error(message || T.serverError);
    // Код нужен выше: по нему выбирается локализованное объяснение.
    error.code = json && json.error && json.error.code;
    throw error;
  }
  return json || {};
}

// Повторяет POST один раз, когда ответ потерян.
//
// fetch бросает TypeError и при недоступной сети, и при оборванном ответе.
// Повтор с тем же clientUploadId безопасен: сервер уже запомнил результат и
// вернёт duplicate вместо второго вложения.
async function postWithRetry(path, body) {
  try {
    return await post(path, body);
  } catch (error) {
    if (error instanceof TypeError) return post(path, body);
    throw error;
  }
}

function tickExpiry() {
  if (!grant) return;
  const deadline = Number.isFinite(grant.localExpiresAt)
    ? grant.localExpiresAt
    : new Date(grant.expiresAt).getTime();
  const left = Math.max(0, deadline - Date.now());
  if (left <= 0) {
    setText('expiry', '');
    fatal(T.invalid);
    return;
  }
  const mins = Math.floor(left / 60000);
  const secs = Math.floor((left % 60000) / 1000);
  setText('expiry', T.expires + ' ' + mins + ':' + String(secs).padStart(2, '0'));
}

function applyGrant() {
  setText('subtitle', grant.mode === 'deposit' ? T.depositTitle : T.title);
  setText('chatLabel', T.chat);
  setText('codeLabel', T.code);
  setText('code', grant.code || codeFromQr || '—');
  setText('codeHint', T.codeHint);
  hide($('loading'));
  show($('content'));
  applyTarget();
  applyLimits();
  tickExpiry();
  setInterval(tickExpiry, 1000);
}

function applyLimits() {
  const attachments = $('attachmentsBox');
  const text = $('textBox');
  const left = grant.attachmentsLeft ?? 0;
  const deposit = grant.mode === 'deposit';
  setText('photoTitle', T.attachments);
  setText('photoLabel', T.photo);
  setText('fileLabel', T.file);
  setText('left', T.attachmentsLeft + ': ' + left);
  setText('dictateLabel', T.dictate);
  setText('pasteLabel', T.paste);
  setText('addTextLabel', deposit ? T.addContext : T.addText);
  setText('doneLabel', T.done);
  $('text').placeholder = deposit ? T.depositPlaceholder : T.textPlaceholder;
  if (deposit) {
    setText('depositHint', T.depositHint);
    show($('depositHint'));
  } else {
    hide($('depositHint'));
  }
  if (!grant.allowAttachments || left <= 0) {
    hide(attachments);
  } else {
    show(attachments);
  }
  if (!grant.allowText) hide(text); else show(text);
  // Целевой чат без текста и вложений бесполезен: прячем и его.
  if (!grant.allowText && (!grant.allowAttachments || left <= 0)) {
    hide($('targetBox'));
  }
}

async function claim() {
  if (!secret) { fatal(T.invalid); return; }
  try {
    grant = await post(COMPANION_API + '/claim', { secret }, false);
    // Обратный отсчёт считаем от часов телефона: если они убежали вперёд,
    // абсолютный expiresAt показал бы ссылку истёкшей сразу после открытия.
    const serverExpires = new Date(grant.expiresAt).getTime();
    const serverCreated = new Date(grant.createdAt).getTime();
    const ttlMs = Number(grant.expiresInMs);
    grant.localExpiresAt = Number.isFinite(ttlMs)
      ? Date.now() + Math.max(0, ttlMs)
      : Date.now() + Math.max(0, serverExpires - serverCreated);
    applyGrant();
  } catch (error) {
    fatal(T.invalid);
  }
}

function fileToBase64(bytes) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const result = String(reader.result || '');
      resolve(result.slice(result.indexOf(',') + 1));
    };
    reader.onerror = () => reject(reader.error || new Error('read failed'));
    reader.readAsDataURL(new Blob([bytes]));
  });
}

async function compressImage(file) {
  if (!file.type || !file.type.startsWith('image/') || file.size <= grant.maxBytes) {
    return file;
  }
  let bitmap;
  try {
    bitmap = await createImageBitmap(file);
  } catch (_) {
    return file;
  }
  const canvas = document.createElement('canvas');
  const context = canvas.getContext('2d');
  for (const maxSide of [1600, 1280, 1024, 800, 640, 480]) {
    const scale = Math.min(1, maxSide / Math.max(bitmap.width, bitmap.height));
    canvas.width = Math.max(1, Math.round(bitmap.width * scale));
    canvas.height = Math.max(1, Math.round(bitmap.height * scale));
    context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
    for (const quality of [0.86, 0.72, 0.58]) {
      const blob = await new Promise((resolve) => canvas.toBlob(resolve, 'image/jpeg', quality));
      if (blob && blob.size <= grant.maxBytes) {
        if (bitmap.close) bitmap.close();
        const name = file.name.replace(/\.[^.]+$/, '') + '.jpg';
        return new File([blob], name, { type: 'image/jpeg' });
      }
    }
  }
  if (bitmap.close) bitmap.close();
  return file;
}

async function uploadFile(file) {
  if (!file || busy) return;
  if (!grant.allowAttachments || (grant.attachmentsLeft ?? 0) <= 0) {
    status(T.noRoom, 'error'); return;
  }
  busy = true;
  const uploadId = newId();
  setText('left', T.uploading);
  try {
    const prepared = await compressImage(file);
    if (prepared.size > grant.maxBytes) {
      status(T.tooLarge, 'error');
      return;
    }
    const bytes = new Uint8Array(await prepared.arrayBuffer());
    const base64 = await fileToBase64(bytes);
    const result = await postWithRetry(COMPANION_API + '/upload', {
      name: prepared.name || file.name || ('upload-' + (++uploadSeq)),
      mimeType: prepared.type || file.type || null,
      bytes: base64,
      chatId: currentTargetId(),
      clientUploadId: uploadId,
    });
    grant.attachmentsLeft = Math.max(0, (grant.attachmentsLeft ?? 1) - 1);
    const item = document.createElement('li');
    item.textContent = T.uploaded + ': ' + (result.name || file.name);
    show($('uploadedList'));
    $('uploadedList').appendChild(item);
    status(T.uploaded, 'ok');
  } catch (error) {
    const code = error && error.code;
    if (code === 'attachment_too_large') {
      status(T.tooLarge, 'error');
    } else if (code === 'attachment_unsupported') {
      status(T.unsupported, 'error');
    } else if (code === 'companion_limit_reached') {
      status(T.noRoom, 'error');
    } else if (code === 'companion_chat_not_allowed' || code === 'chat_not_found') {
      status(T.chatGone, 'error');
    } else {
      status(T.serverError, 'error');
    }
  } finally {
    busy = false;
    applyLimits();
  }
}

function initDictation() {
  const Speech = window.SpeechRecognition || window.webkitSpeechRecognition;
  const button = $('dictate');
  if (!Speech) {
    button.addEventListener('click', () => status(T.dictationUnsupported, 'error'));
    return;
  }
  recognition = new Speech();
  recognition.lang = navigator.language || 'ru-RU';
  recognition.continuous = false;
  recognition.interimResults = true;
  recognition.onstart = () => {
    listening = true;
    dictationBase = $('text').value.trim();
    dictationFinal = '';
    dictationFinalIndex = -1;
    setText('dictateLabel', T.stopDictation);
    status('');
  };
  recognition.onend = () => {
    listening = false;
    setText('dictateLabel', T.dictate);
  };
  recognition.onerror = (event) => {
    listening = false;
    setText('dictateLabel', T.dictate);
    if (event.error !== 'aborted') status(T.dictationUnsupported, 'error');
  };
  recognition.onresult = (event) => {
    let interim = '';
    for (let i = event.resultIndex; i < event.results.length; i++) {
      const result = event.results[i];
      const words = result[0].transcript.trim();
      if (!words) continue;
      if (result.isFinal && i > dictationFinalIndex) {
        dictationFinal = dictationFinal ? dictationFinal + ' ' + words : words;
        dictationFinalIndex = i;
      } else if (!result.isFinal) {
        interim = interim ? interim + ' ' + words : words;
      }
    }
    $('text').value = [dictationBase, dictationFinal, interim]
      .filter((part) => part.length > 0)
      .join(' ');
  };
  button.addEventListener('click', () => {
    if (listening) recognition.stop(); else recognition.start();
  });
}

async function addText() {
  if (busy) return;
  const text = $('text').value.trim();
  if (!text) { status(T.emptyText, 'error'); return; }
  if (!grant.allowText) { status(T.noText, 'error'); return; }
  busy = true;
  const uploadId = newId();
  const deposit = grant.mode === 'deposit';
  try {
    await postWithRetry(COMPANION_API + (deposit ? '/deposit' : '/text'), {
      text,
      kind: deposit ? depositKind(text) : undefined,
      chatId: currentTargetId(),
      clientUploadId: uploadId,
    });
    $('text').value = '';
    status(deposit ? T.depositAdded : T.textAdded, 'ok');
  } catch (error) {
    const code = error && error.code;
    if (code === 'companion_text_too_large' ||
        code === 'companion_text_limit_reached') {
      status(T.limitChars, 'error');
    } else if (code === 'companion_chat_not_allowed' || code === 'chat_not_found') {
      status(T.chatGone, 'error');
    } else {
      status(T.serverError, 'error');
    }
  } finally {
    busy = false;
  }
}

async function pasteClipboard() {
  if (!navigator.clipboard || !navigator.clipboard.readText) {
    status(T.pasteUnsupported, 'error');
    return;
  }
  try {
    const text = await navigator.clipboard.readText();
    if (!text.trim()) { status(T.pasteEmpty, 'error'); return; }
    const field = $('text');
    const start = field.selectionStart ?? field.value.length;
    const end = field.selectionEnd ?? field.value.length;
    field.value = field.value.slice(0, start) + text + field.value.slice(end);
    field.focus();
    field.selectionStart = field.selectionEnd = start + text.length;
  } catch (_) {
    status(T.pasteUnsupported, 'error');
  }
}

async function complete() {
  try { await post(COMPANION_API + '/complete', { secret }, false); } catch (_) {}
  hide($('content'));
  fatal(T.closed);
  $('fatal').className = 'status ok';
}

$('camera').addEventListener('change', (event) => {
  const file = event.target.files && event.target.files[0];
  event.target.value = '';
  if (file) uploadFile(file);
});
$('file').addEventListener('change', (event) => {
  const file = event.target.files && event.target.files[0];
  event.target.value = '';
  if (file) uploadFile(file);
});
$('addText').addEventListener('click', addText);
$('paste').addEventListener('click', pasteClipboard);
$('target').addEventListener('change', () => {
  if (!grant) return;
  setText('chatTitle', targetTitle(currentTargetId()));
});
$('done').addEventListener('click', complete);
setText('subtitle', T.title);
setText('checking', T.checking);
initDictation();
claim();
</script>
</body>
</html>
''';
}
