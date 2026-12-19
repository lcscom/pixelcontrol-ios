import Foundation

/// The built-in `/console` page: a single self-contained HTML/JS app (no external assets)
/// served without authentication. It asks for the Bearer token once and keeps it in
/// localStorage (like the Android ConsolePage).
enum ConsoleHTML {

    static let html: String = #"""
<!DOCTYPE html>
<html lang="ko">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>PixelAgent iOS Console</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, "Helvetica Neue", "Apple SD Gothic Neo", sans-serif;
         background: #0b1220; color: #e2e8f0; font-size: 14px; }
  header { padding: 14px 18px; background: #111c33; border-bottom: 1px solid #1e2a44; display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
  header h1 { font-size: 17px; margin: 0 10px 0 0; letter-spacing: .3px; }
  .pill { padding: 3px 9px; border-radius: 999px; font-size: 12px; background: #1e293b; border: 1px solid #334155; }
  .pill.ok { background: #052e1c; border-color: #14532d; color: #86efac; }
  .pill.bad { background: #3b0a0a; border-color: #7f1d1d; color: #fca5a5; }
  main { padding: 14px 18px 40px; display: grid; grid-template-columns: repeat(auto-fit, minmax(340px, 1fr)); gap: 14px; }
  section.card { background: #0f1a2e; border: 1px solid #1e2a44; border-radius: 12px; padding: 12px 14px; min-width: 0; }
  section.card.wide { grid-column: 1 / -1; }
  h2 { font-size: 14px; margin: 0 0 10px; color: #93c5fd; letter-spacing: .2px; }
  h3 { font-size: 12px; margin: 12px 0 6px; color: #94a3b8; text-transform: uppercase; letter-spacing: .6px; }
  input, select, textarea, button { font: inherit; color: inherit; }
  input, select, textarea { background: #0b1526; border: 1px solid #26344f; border-radius: 8px; padding: 6px 8px; }
  input:focus, textarea:focus, select:focus { outline: none; border-color: #3b82f6; }
  textarea { width: 100%; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; }
  button { background: #1d4ed8; border: none; border-radius: 8px; padding: 6px 11px; cursor: pointer; }
  button:hover { background: #2563eb; }
  button.sec { background: #1e293b; border: 1px solid #334155; }
  button.sec:hover { background: #273449; }
  button.danger { background: #991b1b; }
  button:disabled { opacity: .5; cursor: default; }
  .row { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; margin-bottom: 8px; }
  .row input[type=text], .row input[type=url] { flex: 1 1 140px; min-width: 90px; }
  .grow { flex: 1 1 auto; }
  pre { background: #060d19; border: 1px solid #1e2a44; border-radius: 8px; padding: 8px; margin: 6px 0 0; overflow: auto; max-height: 320px;
         font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11.5px; white-space: pre-wrap; word-break: break-all; }
  #screenWrap { background: #000; border-radius: 10px; min-height: 160px; display: flex; align-items: center; justify-content: center; overflow: hidden; }
  #screen { max-width: 100%; max-height: 480px; display: block; }
  #screenMsg { color: #94a3b8; font-size: 12px; padding: 12px; text-align: center; }
  table { width: 100%; border-collapse: collapse; font-size: 12px; }
  th, td { text-align: left; padding: 5px 6px; border-bottom: 1px solid #1e2a44; }
  th { color: #94a3b8; font-weight: 500; }
  td.name { cursor: pointer; color: #93c5fd; word-break: break-all; }
  td.name:hover { text-decoration: underline; }
  .muted { color: #64748b; font-size: 12px; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; }
  #logList { list-style: none; margin: 0; padding: 0; max-height: 180px; overflow: auto; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11.5px; }
  #logList li { padding: 2px 0; border-bottom: 1px dashed #1e2a44; }
  .ok { color: #86efac; } .err { color: #fca5a5; }
  img.snap { max-width: 100%; border-radius: 8px; margin-top: 8px; display: none; }
  label.chk { display: inline-flex; gap: 4px; align-items: center; font-size: 12px; color: #94a3b8; }
</style>
</head>
<body>
<header>
  <h1>PixelAgent <span class="muted">iOS console</span></h1>
  <span id="healthPill" class="pill">확인 중…</span>
  <span id="addrPill" class="pill">-</span>
  <input id="tokenInput" type="password" placeholder="Bearer 토큰" style="min-width: 240px; flex: 1 1 240px;" autocomplete="off">
  <button id="saveTokenBtn">저장</button>
  <button id="clearTokenBtn" class="sec">지우기</button>
</header>

<main>
  <section class="card wide">
    <h2>화면 미리보기 (ReplayKit 방송 → MJPEG)</h2>
    <div class="row">
      <button id="previewStartBtn">미리보기 시작</button>
      <button id="previewStopBtn" class="sec">중지</button>
      <button id="snapBtn" class="sec">/frame 스냅샷</button>
      <input id="previewFps" type="number" min="1" max="10" value="3" style="width:64px" title="fps">
      <input id="previewQuality" type="number" min="1" max="100" value="60" style="width:64px" title="quality">
      <input id="previewWidth" type="number" min="0" max="4096" value="720" style="width:76px" title="max_width">
      <span id="previewState" class="muted">방송이 꺼져 있으면 PixelAgent 앱의 Broadcast 탭에서 화면 방송을 시작하세요.</span>
    </div>
    <div id="screenWrap">
      <img id="screen" alt="screen preview" style="display:none">
      <div id="screenMsg">미리보기가 꺼져 있습니다.</div>
    </div>
  </section>

  <section class="card">
    <h2>OP 실행</h2>
    <div class="row">
      <input id="opName" type="text" placeholder="op (예: ping)" value="ping" class="mono">
      <button id="opRunBtn">실행</button>
    </div>
    <textarea id="opParams" rows="3" placeholder='{"param": "value"}'>{}</textarea>
    <div class="row" style="margin-top:8px">
      <button class="sec quick" data-op="ping" data-params="{}">ping</button>
      <button class="sec quick" data-op="device_info" data-params="{}">device_info</button>
      <button class="sec quick" data-op="battery_status" data-params="{}">battery_status</button>
      <button class="sec quick" data-op="stream_status" data-params="{}">stream_status</button>
      <button class="sec quick" data-op="screenshot" data-params='{"quality":70,"max_width":720}'>screenshot</button>
      <button class="sec quick" data-op="sensor_snapshot" data-params="{}">sensor_snapshot</button>
      <button class="sec quick" data-op="location_snapshot" data-params="{}">location_snapshot</button>
    </div>
    <pre id="opOut">결과가 여기에 표시됩니다.</pre>
  </section>

  <section class="card">
    <h2>네트워크 진단</h2>
    <h3>http_probe</h3>
    <div class="row">
      <input id="probeUrl" type="url" placeholder="https://example.com" value="https://example.com">
      <select id="probeMethod"><option>GET</option><option>HEAD</option><option>POST</option></select>
      <button id="probeBtn">전송</button>
    </div>
    <h3>net_check (TCP)</h3>
    <div class="row">
      <input id="netHost" type="text" placeholder="host" value="example.com">
      <input id="netPort" type="number" placeholder="port" value="443" style="width:80px">
      <button id="netBtn">확인</button>
    </div>
    <h3>dns_lookup</h3>
    <div class="row">
      <input id="dnsHost" type="text" placeholder="host" value="example.com">
      <select id="dnsType"><option>ALL</option><option>A</option><option>AAAA</option></select>
      <button id="dnsBtn">조회</button>
    </div>
    <h3>proxy_forward (POST /proxy)</h3>
    <div class="row">
      <input id="proxyUrl" type="url" placeholder="https://example.com/api" value="https://example.com">
      <label class="chk"><input id="proxyPrivate" type="checkbox"> allow_private</label>
      <button id="proxyBtn">전송</button>
    </div>
    <pre id="netOut">결과가 여기에 표시됩니다.</pre>
  </section>

  <section class="card">
    <h2>카메라 · 오디오 · TTS · 클립보드</h2>
    <h3>카메라</h3>
    <div class="row">
      <select id="camFacing"><option value="back">후면</option><option value="front">전면</option></select>
      <input id="camQuality" type="number" min="1" max="100" value="80" style="width:64px">
      <button id="camBtn">camera_snap</button>
    </div>
    <img id="camImg" class="snap" alt="camera snap">
    <h3>오디오 녹음 / 재생</h3>
    <div class="row">
      <button id="recStartBtn">audio_record_start</button>
      <button id="recStopBtn" class="sec">audio_record_stop</button>
      <input id="playPath" type="text" placeholder="recordings/rec_...m4a" class="grow">
      <button id="playBtn" class="sec">audio_play</button>
    </div>
    <h3>TTS</h3>
    <div class="row">
      <input id="ttsText" type="text" placeholder="읽을 문장" value="안녕하세요. 픽셀 에이전트입니다." class="grow">
      <input id="ttsLang" type="text" value="ko-KR" style="width:84px">
      <button id="ttsBtn">tts_speak</button>
      <button id="ttsStopBtn" class="sec">tts_stop</button>
    </div>
    <h3>클립보드</h3>
    <div class="row">
      <input id="clipText" type="text" placeholder="클립보드 텍스트" class="grow">
      <button id="clipSetBtn" class="sec">clipboard_set</button>
      <button id="clipGetBtn" class="sec">clipboard_get</button>
    </div>
    <pre id="mediaOut">결과가 여기에 표시됩니다.</pre>
  </section>

  <section class="card wide">
    <h2>파일 탐색기 · 설정 백업</h2>
    <div class="row">
      <select id="fileLoc">
        <option value="documents">documents</option>
        <option value="app_group">app_group</option>
        <option value="caches">caches</option>
        <option value="tmp">tmp</option>
      </select>
      <input id="filePath" type="text" placeholder="하위 경로 (비우면 루트)" class="grow">
      <button id="fileListBtn">목록 (file_list)</button>
      <button id="cfgExportBtn" class="sec">config_export</button>
      <button id="cfgImportBtn" class="sec">config_import</button>
    </div>
    <div id="fileTableWrap" style="max-height: 240px; overflow:auto">
      <table id="fileTable">
        <thead><tr><th>이름</th><th>종류</th><th>크기</th><th>수정</th><th></th></tr></thead>
        <tbody id="fileBody"></tbody>
      </table>
    </div>
    <div class="row" style="margin-top:8px">
      <input id="writePath" type="text" placeholder="저장 경로 (예: notes/hello.txt)" class="grow">
      <button id="writeBtn" class="sec">file_write</button>
      <button id="deleteBtn" class="danger">선택 삭제</button>
      <label class="chk"><input id="writeAppend" type="checkbox"> append</label>
    </div>
    <textarea id="writeText" rows="2" placeholder="새로 쓸 텍스트"></textarea>
    <pre id="fileOut">파일 결과가 여기에 표시됩니다.</pre>
    <pre id="cfgArea" style="display:none"></pre>
  </section>

  <section class="card wide">
    <h2>최근 요청 로그</h2>
    <div class="row"><button id="clearLogBtn" class="sec">로그 지우기</button></div>
    <ul id="logList"></ul>
  </section>
</main>

<script>
(function () {
  'use strict';

  var TOKEN_KEY = 'pixelagent_token';
  var token = '';
  try { token = localStorage.getItem(TOKEN_KEY) || ''; } catch (e) { token = ''; }
  var sessionToken = null;
  var sessionTimer = null;
  var previewRunning = false;
  var selectedPath = '';

  function $(id) { return document.getElementById(id); }

  function logLine(text, ok) {
    var li = document.createElement('li');
    var now = new Date();
    var ts = ('0' + now.getHours()).slice(-2) + ':' + ('0' + now.getMinutes()).slice(-2) + ':' + ('0' + now.getSeconds()).slice(-2);
    li.className = ok === false ? 'err' : (ok === true ? 'ok' : '');
    li.textContent = '[' + ts + '] ' + text;
    var list = $('logList');
    if (list.firstChild) { list.insertBefore(li, list.firstChild); } else { list.appendChild(li); }
    while (list.children.length > 120) { list.removeChild(list.lastChild); }
  }

  function api(path, opts) {
    opts = opts || {};
    var headers = opts.headers || {};
    if (token) { headers['Authorization'] = 'Bearer ' + token; }
    if (opts.body && !headers['Content-Type']) { headers['Content-Type'] = 'application/json'; }
    return fetch(path, { method: opts.method || 'GET', headers: headers, body: opts.body || undefined })
      .then(function (res) {
        return res.text().then(function (text) {
          var json = null;
          try { json = JSON.parse(text); } catch (e) { json = null; }
          return { status: res.status, json: json, text: text };
        });
      });
  }

  function rpc(op, params) {
    return api('/rpc', { method: 'POST', body: JSON.stringify({ op: op, params: params || {} }) })
      .then(function (r) {
        if (r.json) { return r.json; }
        return { ok: false, error: 'HTTP ' + r.status + ' ' + r.text };
      });
  }

  function showResult(el, obj) {
    var text;
    if (typeof obj === 'string') { text = obj; }
    else {
      var copy = obj;
      try { copy = JSON.parse(JSON.stringify(obj)); } catch (e) { copy = obj; }
      if (copy && copy.result && typeof copy.result.image_base64 === 'string') {
        copy.result.image_base64 = '<' + copy.result.image_base64.length + ' base64 chars>';
      }
      text = JSON.stringify(copy, null, 2);
    }
    el.textContent = text;
  }

  function refreshHealth() {
    return fetch('/health').then(function (res) { return res.json(); }).then(function (h) {
      var pill = $('healthPill');
      if (h && h.ok) {
        pill.textContent = 'ONLINE · ' + (h.model || '?') + ' · iOS ' + (h.system_version || '?');
        pill.className = 'pill ok';
        $('addrPill').textContent = (h.bind || '?') + ':' + (h.port || '?') + ' · ops ' + (h.ops_count || 0) +
          ' · 방송 ' + (h.broadcast_active ? 'ON' : 'OFF') + ' · 배터리 ' + (h.battery_percent >= 0 ? h.battery_percent + '%' : '?');
      } else {
        pill.textContent = 'OFFLINE'; pill.className = 'pill bad';
      }
      return h;
    }).catch(function (e) {
      $('healthPill').textContent = '연결 실패'; $('healthPill').className = 'pill bad';
      return null;
    });
  }

  function saveToken() {
    token = $('tokenInput').value.trim();
    try { localStorage.setItem(TOKEN_KEY, token); } catch (e) {}
    sessionToken = null;
    logLine('토큰 저장 (' + (token ? token.length : 0) + '자)', true);
    refreshHealth();
  }

  function refreshConsoleSession() {
    return api('/console/session', { method: 'POST', body: '{}' }).then(function (r) {
      if (r.json && r.json.ok && r.json.session) { sessionToken = r.json.session; return sessionToken; }
      throw new Error(r.json && r.json.error ? r.json.error : ('HTTP ' + r.status));
    });
  }

  function startPreview() {
    if (!token) { $('previewState').textContent = '먼저 Bearer 토큰을 입력하세요.'; return; }
    refreshConsoleSession().then(function (sess) { return sess; }).catch(function (e) {
      new Promise(function (resolve) { resolve(null); });
    }).then(function () {
      if (!sessionToken) { $('previewState').textContent = '세션 발급 실패: 토큰을 확인하세요.'; return; }
      var fps = $('previewFps').value || '3';
      var q = $('previewQuality').value || '60';
      var w = $('previewWidth').value || '720';
      var img = $('screen');
      img.onload = function () { $('screenMsg').style.display = 'none'; img.style.display = 'block'; };
      img.onerror = function () { $('previewState').textContent = '스트림 오류 — 방송 상태를 확인하세요.'; };
      img.src = '/stream?session=' + encodeURIComponent(sessionToken) + '&fps=' + encodeURIComponent(fps) +
        '&quality=' + encodeURIComponent(q) + '&max_width=' + encodeURIComponent(w) + '&t=' + Date.now();
      previewRunning = true;
      $('previewState').textContent = '스트리밍 중 (세션 10분 유효)';
      logLine('/stream 미리보기 시작', true);
      if (sessionTimer) { clearInterval(sessionTimer); }
      sessionTimer = setInterval(function () {
        if (!previewRunning) { return; }
        refreshConsoleSession().then(function (sess) {
          if (!previewRunning) { return; }
          $('screen').src = '/stream?session=' + encodeURIComponent(sess) + '&fps=' + encodeURIComponent(fps) +
            '&quality=' + encodeURIComponent(q) + '&max_width=' + encodeURIComponent(w) + '&t=' + Date.now();
        }).catch(function () {});
      }, 8 * 60 * 1000);
    });
  }

  function stopPreview() {
    previewRunning = false;
    if (sessionTimer) { clearInterval(sessionTimer); sessionTimer = null; }
    var img = $('screen');
    img.src = '';
    img.style.display = 'none';
    $('screenMsg').style.display = 'block';
    $('screenMsg').textContent = '미리보기가 중지되었습니다.';
    $('previewState').textContent = '중지됨';
  }

  function frameSnapshot() {
    var q = $('previewQuality').value || '80';
    var w = $('previewWidth').value || '720';
    var url = '/frame?quality=' + encodeURIComponent(q) + '&max_width=' + encodeURIComponent(w) +
      (sessionToken ? ('&session=' + encodeURIComponent(sessionToken)) : ('&token=' + encodeURIComponent(token)));
    var img = $('screen');
    img.onload = function () { $('screenMsg').style.display = 'none'; img.style.display = 'block'; logLine('/frame 스냅샷 수신', true); };
    img.onerror = function () { logLine('/frame 실패 (방송 꺼짐?)', false); };
    img.src = url + '&t=' + Date.now();
  }

  function runOp() {
    var op = $('opName').value.trim();
    var paramsText = $('opParams').value.trim() || '{}';
    var params;
    try { params = JSON.parse(paramsText); } catch (e) {
      $('opOut').textContent = 'params JSON 오류: ' + e.message; return;
    }
    if (!op) { return; }
    rpc(op, params).then(function (res) {
      showResult($('opOut'), res);
      logLine(op + ' → ' + (res.ok ? 'ok' : ('fail: ' + (res.error || ''))), res.ok === true);
    });
  }

  function probeHttp() {
    var url = $('probeUrl').value.trim();
    var method = $('probeMethod').value;
    rpc('http_probe', { url: url, method: method, timeout_ms: 10000, max_body_bytes: 4096 }).then(function (res) {
      showResult($('netOut'), res);
      logLine('http_probe ' + url + ' → ' + (res.ok ? ('HTTP ' + (res.result ? res.result.status : '')) : ('fail: ' + (res.error || ''))), res.ok === true);
    });
  }

  function probeNet() {
    rpc('net_check', { host: $('netHost').value.trim(), port: parseInt($('netPort').value, 10), timeout_ms: 3000 }).then(function (res) {
      showResult($('netOut'), res);
      logLine('net_check ' + $('netHost').value + ':' + $('netPort').value + ' → ' + (res.ok ? 'ok' : 'fail'), res.ok === true);
    });
  }

  function probeDns() {
    rpc('dns_lookup', { host: $('dnsHost').value.trim(), type: $('dnsType').value }).then(function (res) {
      showResult($('netOut'), res);
      logLine('dns_lookup ' + $('dnsHost').value + ' → ' + (res.ok ? 'ok' : 'fail'), res.ok === true);
    });
  }

  function proxyForward() {
    var body = JSON.stringify({
      url: $('proxyUrl').value.trim(),
      method: 'GET',
      timeout_ms: 10000,
      max_body_bytes: 4096,
      allow_private: $('proxyPrivate').checked
    });
    api('/proxy', { method: 'POST', body: body }).then(function (r) {
      showResult($('netOut'), r.json || ('HTTP ' + r.status + ' ' + r.text));
      logLine('POST /proxy → HTTP ' + r.status, r.status === 200 && r.json && r.json.ok === true);
    });
  }

  function cameraSnap() {
    var camera = $('camFacing').value;
    var quality = parseInt($('camQuality').value, 10) || 80;
    rpc('camera_snap', { camera: camera, quality: quality }).then(function (res) {
      var img = $('camImg');
      if (res.ok && res.result && res.result.image_base64) {
        img.src = 'data:image/jpeg;base64,' + res.result.image_base64;
        img.style.display = 'block';
        var copy = JSON.parse(JSON.stringify(res));
        copy.result.image_base64 = '<hidden>';
        showResult($('mediaOut'), copy);
      } else {
        showResult($('mediaOut'), res);
      }
      logLine('camera_snap → ' + (res.ok ? 'ok' : ('fail: ' + (res.error || ''))), res.ok === true);
    });
  }

  function mediaCall(op, params, label) {
    rpc(op, params || {}).then(function (res) {
      showResult($('mediaOut'), res);
      logLine(op + ' → ' + (res.ok ? 'ok' : ('fail: ' + (res.error || ''))), res.ok === true);
      if (op === 'audio_record_start' && res.ok && res.result && res.result.path) {
        $('playPath').value = res.result.path;
      }
      if (op === 'clipboard_get' && res.ok && res.result) {
        $('clipText').value = res.result.text || '';
      }
      if (label) { $('mediaOut').textContent = label + '\n' + $('mediaOut').textContent; }
    });
  }

  function fileList() {
    var loc = $('fileLoc').value;
    var path = $('filePath').value.trim();
    rpc('file_list', { location: loc, path: path, limit: 500 }).then(function (res) {
      var body = $('fileBody');
      body.innerHTML = '';
      selectedPath = '';
      if (!res.ok || !res.result) { showResult($('fileOut'), res); return; }
      var entries = res.result.entries || [];
      for (var i = 0; i < entries.length; i++) {
        (function (entry) {
          var tr = document.createElement('tr');
          var tdName = document.createElement('td');
          tdName.className = 'name';
          tdName.textContent = (entry.is_dir ? '📁 ' : '📄 ') + entry.name;
          tdName.onclick = function () {
            if (entry.is_dir) { $('filePath').value = entry.path; fileList(); }
            else {
              selectedPath = entry.path;
              $('writePath').value = entry.path;
              rpc('file_read', { location: loc, path: entry.path, max_bytes: 262144 }).then(function (r) {
                showResult($('fileOut'), r);
                logLine('file_read ' + entry.path + ' → ' + (r.ok ? 'ok' : 'fail'), r.ok === true);
                if (r.ok && r.result && typeof r.result.text === 'string') { $('writeText').value = r.result.text.slice(0, 4096); }
              });
            }
          };
          tr.appendChild(tdName);
          var tdType = document.createElement('td'); tdType.textContent = entry.type; tr.appendChild(tdType);
          var tdSize = document.createElement('td'); tdSize.textContent = entry.is_dir ? '-' : String(entry.size); tr.appendChild(tdSize);
          var tdTime = document.createElement('td');
          tdTime.textContent = entry.mtime_ms ? new Date(entry.mtime_ms).toLocaleString() : '-';
          tr.appendChild(tdTime);
          var tdAct = document.createElement('td');
          var del = document.createElement('button');
          del.className = 'danger'; del.textContent = '삭제';
          del.onclick = function () {
            rpc('file_delete', { location: loc, path: entry.path, recursive: !!entry.is_dir }).then(function (r) {
              logLine('file_delete ' + entry.path + ' → ' + (r.ok ? 'ok' : ('fail: ' + (r.error || ''))), r.ok === true);
              showResult($('fileOut'), r);
              if (r.ok) { fileList(); }
            });
          };
          tdAct.appendChild(del);
          tr.appendChild(tdAct);
          body.appendChild(tr);
        })(entries[i]);
      }
      var footer = '총 ' + res.result.total + '개 중 ' + res.result.count + '개 · ' + res.result.absolute_path;
      showResult($('fileOut'), { ok: true, location: loc, path: path, summary: footer });
      logLine('file_list ' + loc + '/' + path + ' → ' + res.result.count + '/' + res.result.total, true);
    });
  }

  function fileWrite() {
    var loc = $('fileLoc').value;
    var path = $('writePath').value.trim();
    if (!path) { $('fileOut').textContent = '저장 경로를 입력하세요.'; return; }
    rpc('file_write', { location: loc, path: path, text: $('writeText').value, append: $('writeAppend').checked }).then(function (res) {
      showResult($('fileOut'), res);
      logLine('file_write ' + path + ' → ' + (res.ok ? 'ok' : ('fail: ' + (res.error || ''))), res.ok === true);
    });
  }

  function fileDeleteSelected() {
    var loc = $('fileLoc').value;
    var path = $('writePath').value.trim();
    if (!path) { $('fileOut').textContent = '삭제할 경로를 입력하세요.'; return; }
    rpc('file_delete', { location: loc, path: path, recursive: false }).then(function (res) {
      showResult($('fileOut'), res);
      logLine('file_delete ' + path + ' → ' + (res.ok ? 'ok' : ('fail: ' + (res.error || ''))), res.ok === true);
    });
  }

  function configExport() {
    rpc('config_export', { redact_secrets: true }).then(function (res) {
      var area = $('cfgArea');
      area.style.display = 'block';
      area.textContent = JSON.stringify(res, null, 2);
      logLine('config_export → ' + (res.ok ? 'ok' : 'fail'), res.ok === true);
    });
  }

  function configImport() {
    var area = $('cfgArea');
    var text = area.textContent.trim();
    if (!text) { area.style.display = 'block'; area.textContent = '먼저 config_export 로 번들을 만드세요.'; return; }
    var bundle;
    try { bundle = JSON.parse(text); } catch (e) { area.textContent = 'JSON 오류: ' + e.message; return; }
    if (bundle && bundle.ok && bundle.op === 'config_export') { delete bundle.ok; delete bundle.op; }
    rpc('config_import', { bundle: bundle }).then(function (res) {
      area.textContent = JSON.stringify(res, null, 2);
      logLine('config_import → ' + (res.ok ? 'ok' : ('fail: ' + (res.error || ''))), res.ok === true);
    });
  }

  function bind(id, fn) {
    var el = $(id);
    if (el) { el.addEventListener('click', fn); }
  }

  function init() {
    $('tokenInput').value = token;
    bind('saveTokenBtn', saveToken);
    bind('clearTokenBtn', function () {
      token = ''; sessionToken = null;
      try { localStorage.removeItem(TOKEN_KEY); } catch (e) {}
      $('tokenInput').value = '';
      logLine('토큰 지움', true);
    });
    bind('previewStartBtn', startPreview);
    bind('previewStopBtn', stopPreview);
    bind('snapBtn', frameSnapshot);
    bind('opRunBtn', runOp);
    bind('probeBtn', probeHttp);
    bind('netBtn', probeNet);
    bind('dnsBtn', probeDns);
    bind('proxyBtn', proxyForward);
    bind('camBtn', cameraSnap);
    bind('recStartBtn', function () { mediaCall('audio_record_start', { format: 'm4a', max_duration_ms: 60000 }); });
    bind('recStopBtn', function () { mediaCall('audio_record_stop', { include_base64: false }); });
    bind('playBtn', function () { mediaCall('audio_play', { path: $('playPath').value.trim(), loop: false }); });
    bind('ttsBtn', function () { mediaCall('tts_speak', { text: $('ttsText').value, lang: $('ttsLang').value }); });
    bind('ttsStopBtn', function () { mediaCall('tts_stop', {}); });
    bind('clipSetBtn', function () { mediaCall('clipboard_set', { text: $('clipText').value }); });
    bind('clipGetBtn', function () { mediaCall('clipboard_get', {}); });
    bind('fileListBtn', fileList);
    bind('cfgExportBtn', configExport);
    bind('cfgImportBtn', configImport);
    bind('writeBtn', fileWrite);
    bind('deleteBtn', fileDeleteSelected);
    bind('clearLogBtn', function () { $('logList').innerHTML = ''; });

    var quick = document.querySelectorAll('button.quick');
    for (var i = 0; i < quick.length; i++) {
      (function (btn) {
        btn.addEventListener('click', function () {
          $('opName').value = btn.getAttribute('data-op');
          $('opParams').value = btn.getAttribute('data-params') || '{}';
          runOp();
        });
      })(quick[i]);
    }
    refreshHealth();
    setInterval(refreshHealth, 15000);
    logLine('콘솔 준비 완료. Bearer 토큰을 입력하세요.', true);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
</script>
</body>
</html>
"""#
}
