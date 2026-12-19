# PixelAgent iOS — iPhone 6s / iOS 15.0 순정 대응

`lcscom/pixelcontrol`의 **순정 iOS 15.0+ (iPhone 6s 타깃)** 앱 포트입니다. Android PixelAgent와 같은
HTTP-RPC 프로토콜(`GET /health`, `POST /rpc`, `GET /ws`, `GET /console`, `GET /stream`, `POST /proxy`)을
구현하고, iOS 샌드박스에서 가능한 범위의 제어 op 38개를 제공합니다.

- **타깃**: `IPHONEOS_DEPLOYMENT_TARGET = 15.0`, `SWIFT_VERSION = 5.0` (iPhone 6s의 최종 OS인 iOS 15.8.x 호환)
- **외부 패키지 0개**: SPM / CocoaPods 없음. `Network.framework`, `ReplayKit`, `AVFoundation`, `CoreMotion`,
  `CoreLocation`, `Contacts`, `Photos`, `EventKit`, `UserNotifications`, `CryptoKit` 등 표준 프레임워크만 사용
- **iOS 16+ 전용 API 미사용**: `NavigationStack`, `Charts`, `PhotosPicker`, `Regex`, Swift 5.9 매크로 등 사용 안 함
- **App Group**: `group.app.withpic.pixelagent` (앱 ↔ Broadcast Upload Extension 프레임 공유)

> ⚠️ 이 문서와 소스는 Linux 작업 환경에서 작성되어 `xcodebuild` 컴파일과 iPhone 6s 실기기 동작은
> **아직 실행하지 않았습니다**. 대신 `tools/ios-verify/verify.py`로 `project.pbxproj` 파싱·UUID 일관성,
> plist/entitlements, Swift 문법(tree-sitter), iOS 16+ API 블랙리스트, 콘솔 JS 문법을 정적 검증했습니다.
> Mac Xcode에서 첫 빌드할 때 컴파일 오류가 나오면 그 내용을 `tools/ios-verify/verify.py`와 함께 보내 주세요.

---

## 1. 프로젝트 구조

```
ios/
├── PixelAgent.xcodeproj/
│   ├── project.pbxproj               # 앱 타깃 PixelAgent + 확장 타깃 PixelAgentBroadcast
│   └── xcshareddata/xcschemes/PixelAgent.xcscheme
├── project.yml                       # XcodeGen 호환 명세 (선택: cd ios && xcodegen generate)
├── PixelAgent/                       # 메인 앱 (SwiftUI, iOS 15)
│   ├── PixelAgentApp.swift           # @main, AppDelegate(알림 delegate, 배터리 모니터링)
│   ├── AppState.swift                # 서버 수명주기·설정·로그·방송/릴레이 상태
│   ├── Info.plist
│   ├── PixelAgent.entitlements       # App Group
│   ├── Core/                         # RPC 디스패처·각 op 구현
│   │   ├── AgentCore.swift           # /rpc·/ws 공용 디스패처, health(), 로그
│   │   ├── Ops.swift                 # 지원 op 목록 + Android 전용 op 목록
│   │   ├── AppSettings.swift         # UserDefaults 설정, config_export/import
│   │   ├── SharedFrameStore.swift    # App Group 의 최신 프레임/방송 상태 읽기
│   │   ├── ScreenOps.swift           # screenshot / stream_status
│   │   ├── ScreenRecorder.swift      # AVAssetWriter MP4 녹화 (screen_record_*)
│   │   ├── NetworkOps.swift          # http_probe / net_check / dns_lookup
│   │   ├── ProxyOps.swift            # proxy_forward (사설망 기본 차단)
│   │   ├── MediaOps.swift            # camera_snap / audio_record_* / audio_play / tts_*
│   │   ├── SensorOps.swift           # sensor_snapshot / location_snapshot
│   │   ├── SystemOps.swift           # deeplink / clipboard_*
│   │   ├── DataOps.swift             # contacts_query / media_* / calendar_* / local_notify
│   │   ├── FileOps.swift             # file_* / config_*
│   │   ├── DeviceOps.swift           # ping / device_info / battery_status / keep_screen_on / screen_brightness
│   │   ├── RelayClient.swift         # Reverse WebSocket Relay 클라이언트
│   │   ├── PermissionCenter.swift    # 권한 상태·요청
│   │   ├── ConsoleSessions.swift     # /console/session 10분 토큰
│   │   ├── HttpUtil.swift, Json.swift, ImageUtil.swift, AgentInfo.swift, ServerStats.swift
│   ├── Server/
│   │   ├── HttpServer.swift          # NWListener HTTP/1.1 라우터 + /stream MJPEG + /frame
│   │   ├── WebSocket.swift           # RFC 6455 핸드셰이크·프레이밍·세션·허브
│   │   └── ConsoleHTML.swift         # 내장 /console HTML/JS (외부 리소스 없음)
│   └── UI/                           # SwiftUI (NavigationView, iOS 15)
│       ├── ContentView.swift         # 5개 탭: 상태·권한·방송·릴레이·로그
│       ├── DashboardView.swift       # 서버 ON/OFF, 127.0.0.1/0.0.0.0, 포트, 토큰, 기기 상태
│       ├── PermissionsView.swift     # 카메라·마이크·위치·연락처·사진·캘린더·알림 상태/요청
│       ├── BroadcastView.swift       # RPSystemBroadcastPickerView + Guided Access 안내
│       ├── RelayView.swift           # Reverse WS Relay 설정/상태
│       └── LogsView.swift            # 최근 RPC 요청 로그
├── PixelAgentBroadcast/              # Broadcast Upload Extension
│   ├── SampleHandler.swift           # RPBroadcastSampleHandler → App Group JPEG 프레임
│   ├── Info.plist                    # com.apple.broadcast-services-upload
│   └── PixelAgentBroadcast.entitlements
└── README.md
```

---

## 2. iPhone 6s / iOS 15 에 설치하는 방법

### 방법 A — Mac Xcode 로 직접 빌드 (권장)

1. Xcode 14 이상(Mac)에서 `ios/PixelAgent.xcodeproj`를 엽니다.
2. **PixelAgent** 타깃 → *Signing & Capabilities*:
   - *Team*에 본인 Apple ID(팀)를 고릅니다.
   - *Bundle Identifier*는 기본 `app.withpic.pixelagent` 입니다. 충돌하면 `com.<이름>.pixelagent` 처럼 본인 소유 ID로 바꾸고,
     확장 타깃 **PixelAgentBroadcast**의 ID(`app.withpic.pixelagent.broadcast`)도 그에 맞춰 함께 바꿉니다.
   - **App Groups**에 `group.app.withpic.pixelagent` 이 두 타깃 모두에 보이는지 확인합니다.
     (유료 Apple Developer 계정이면 Xcode가 자동 등록합니다. **무료 개인 팀은 App Group 기능이 제한**되어
     Broadcast 확장이 프레임을 App Group에 쓸 수 없습니다 — 이 경우 아래 "유료 계정 없이" 참고.)
3. iPhone 6s를 USB로 연결하고 기기에서 "이 컴퓨터를 신뢰"를 누릅니다. (iOS 15는 설정 > 개인정보 보호 및 보안 >
   개발자 모드 항목이 없습니다.)
4. Scheme을 **PixelAgent**, 실행 대상을 연결된 iPhone 6s로 고르고 **⌘R**(Run).
5. 첫 실행 후 기기: 설정 > 일반 > VPN 및 기기 관리 > 개발자 앱 > 신뢰.

### 방법 B — unsigned `.ipa` + Sideloadly / AltStore

Xcode 없이(또는 빌드만 Xcode로) 서명해 넣는 방법:

```bash
# Mac 에서 unsigned 기기 빌드
xcodebuild -project ios/PixelAgent.xcodeproj -scheme PixelAgent -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build/ios \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" build

# .ipa 패키징
mkdir -p build/Payload
cp -R build/ios/Build/Products/Release-iphoneos/PixelAgent.app build/Payload/
(cd build && zip -qry ../PixelAgent-unsigned.ipa Payload)
```

- **Sideloadly** (Windows/Mac): `PixelAgent-unsigned.ipa` 를 끌어다 놓고 Apple ID를 입력해 기기에 설치합니다.
- **AltStore / AltServer** (Windows/Mac): AltServer로 서명·설치합니다. 무료 Apple ID는 7일마다 재서명이 필요합니다.
- GitHub Actions 워크플로 템플릿 `ios/ci/ios.yml` 은 `macos-14` 러너에서 같은 unsigned `.ipa`를 만들어 artifact로
  올립니다. (Pickle의 GitHub 연결 토큰에는 `workflows` 권한이 없어 `.github/workflows/ios.yml` 경로에 직접 커밋하지
  못했습니다. 저장소에서 GitHub UI로 새 파일 `.github/workflows/ios.yml` 을 만들고 `ios/ci/ios.yml` 내용을 붙여 넣거나
  `cp ios/ci/ios.yml .github/workflows/ios.yml` 로 옮겨 주세요. 현재 비공개 저장소의 Actions 과금이 막혀 있어
  `workflow_dispatch` 수동 실행만 가능하며, 실행하지 않았습니다.)

> **유료 계정 없이(무료 Apple ID) 쓸 때**: App Group entitlement가 서명에 들어가지 않으면 Broadcast 확장이
> 프레임을 App Group에 쓰지 못해 `screenshot`은 앱 자체 화면 스냅샷으로 폴백하고 `/stream`·`/frame`은 503이 됩니다.
> 나머지 op(네트워크·카메라·오디오·TTS·센서·위치·연락처·사진·캘린더·알림·파일·클립보드·딥링크)은 그대로 동작합니다.
> ReplayKit 방송 프레임이 꼭 필요하면 유료 개발자 계정으로 App Group을 등록해 서명하세요.

### XcodeGen 으로 프로젝트 재생성 (선택)

```bash
brew install xcodegen
cd ios && xcodegen generate     # project.yml → PixelAgent.xcodeproj 재생성
```

---

## 3. 최초 실행과 24시간 상시 거치

1. **상태 탭**: *HTTP-RPC 서버 켜기* 토글 ON (기본 포트 `8765`).
   - `127.0.0.1` — 기기 자체(또는 USB 포트 포워딩)만
   - `0.0.0.0` — 같은 Wi-Fi의 Mac·브라우저에서 LAN IP로 접속 허용
   - 표시된 **Bearer 토큰**을 복사해 둡니다(`/rpc`·`/ws`·`/proxy` 인증용).
2. **권한 탭**: 필요한 권한(카메라·마이크·위치·연락처·사진·캘린더·알림)을 한 번씩 *요청*해 허용합니다.
3. **방송 탭**: `RPSystemBroadcastPickerView` 버튼 → **PixelAgent Broadcast** 선택 → *방송 시작*.
   방송이 켜지면 확장이 App Group 컨테이너에 최신 JPEG 프레임(최대 720px, 약 4 fps)을 기록합니다.
4. **브라우저 콘솔**: 같은 Wi-Fi에서 `http://<iPhone LAN IP>:8765/console` → 토큰 입력 → *미리보기 시작*.
5. **24시간 거치 (Guided Access)**:
   - 설정 > 손쉬운 사용 > 사용법 유도(Guided Access) 켜고 암호 설정
   - 설정 > 디스플레이 및 밝기 > 자동 잠금 > **안 함** (또는 RPC `keep_screen_on`)
   - PixelAgent를 연 상태에서 **홈 버튼 삼중 클릭** → 사용법 유도 시작 → *시간 제한 없음*
   - 서버 ON + 화면 방송 시작
   - 참고: iOS는 앱이 백그라운드로 내려가면 로컬 서버 수신이 중단됩니다. PixelAgent를 화면에 띄워 둔 상태(또는
     화면 방송 중) 유지하세요.

### 같은 Wi-Fi에서 직접 / 외부에서 `cloudflared` 터널

```bash
# iPhone 에서 바인딩을 0.0.0.0 으로 켠 상태에서, 같은 Wi-Fi의 Mac / 미니PC 에서:
cloudflared tunnel --url http://192.168.0.25:8765
# 출력되는 https://xxxx.trycloudflare.com 주소로:
curl -s https://xxxx.trycloudflare.com/health
# 브라우저: https://xxxx.trycloudflare.com/console
```

iPhone 샌드박스에서는 `cloudflared` 바이너리를 직접 실행할 수 없으므로, 터널은 Mac/서버가 열고 iPhone은
`0.0.0.0` 바인딩으로 받는 구조입니다. 터널 없이 외부에서 붙어야 하면 **Reverse WebSocket Relay**를 사용합니다.

### Reverse WebSocket Relay (아웃바운드 `wss://`)

릴레이 탭에서 `wss://...` URL(과 선택적 Bearer 토큰)을 저장하면 iPhone이 아웃바운드 WebSocket을 열어 둡니다.
재연결은 1→2→4→8→16→30초 백오프, 25초 하트비트입니다.

```
iPhone → relay : {"type":"hello","app":"PixelAgent","platform":"ios","version":"1.0.0","device":"iphone","ops":[...]}
relay  → iPhone: {"id":1,"op":"ping","params":{"echo":"hi"}}
iPhone → relay : {"type":"rpc_result","id":1,"op":"ping","ok":true,"result":{...}}
relay  → iPhone: {"id":2,"batch":[{"op":"device_info"}],"stop_on_error":false}
iPhone → relay : {"type":"rpc_result","id":2,"ok":true,"count":1,"results":[...]}
relay  → iPhone: {"type":"ping"}      → {"type":"pong","ts":1766...}
```

인증이 필요한 릴레이는 업그레이드 헤더 `Authorization: Bearer <relay token>`, `X-Device-Name: <기기 이름>`을 보냅니다.

---

## 4. HTTP-RPC API

Android 버전과 같은 응답 봉투를 씁니다.

| method | path | 인증 | 설명 |
| --- | --- | --- | --- |
| GET/POST | `/health` | **없음** | 앱 버전, iOS 버전/모델, 배터리, `uptime_s`, ReplayKit 방송 활성 여부, 가용 `ops` 목록 |
| POST | `/rpc` | `Authorization: Bearer <토큰>` | `{"op":...,"params":{...}}` 단건 또는 `{"batch":[...],"stop_on_error":false}` 배치 |
| GET | `/ws` | Bearer 헤더 / `?token=` / 첫 프레임 `{"type":"auth","token":"..."}` | RFC 6455 WebSocket 양방향 RPC + 이벤트 푸시 |
| GET | `/console` | **없음** | 내장 HTML 콘솔(토큰은 브라우저 localStorage) |
| POST | `/console/session` | Bearer | 10분(`ttl_s:600`) 콘솔 세션 토큰 발급 |
| GET | `/stream` | Bearer / `?session=` / `?token=` | 최신 프레임 MJPEG (`fps` 1~10, `quality`, `max_width`) |
| GET | `/frame` | Bearer / `?session=` / `?token=` | 현재 JPEG 1장 (`quality`, `max_width`) |
| POST | `/proxy` | Bearer | 기기 네트워크 HTTP/TCP 프록시 (`proxy_forward` params, 사설망 기본 403) |
| GET | `/` | Bearer | 앱 정보·엔드포인트 목록 |

- 응답 봉투: 단건 `{"op":"ping","ok":true,"result":{...}}`, 오류 `{"ok":false,"op":"...","error":"..."}`,
  배치 `{"ok":true,"count":N,"failed":0,"results":[...]}`. 배치 항목 오류는 `"batch item i is not an object"`, 빈 op는 `"missing op"`.
- 인증 실패: `401 {"ok":false,"error":"unauthorized"}` + `WWW-Authenticate: Bearer realm="PixelAgent"`.
- 본문 상한 16MB (`413 body too large`), `GET /stream` 응답 `Content-Type: multipart/x-mixed-replace; boundary=pixelagentframe`.
- `/health`는 브리프에 따라 **인증 없이** 열리며 토큰 등 비밀값은 포함하지 않습니다.

### curl 예시

```bash
TOKEN=<상태 탭에서 복사한 토큰>
BASE=http://127.0.0.1:8765

curl -s $BASE/health
curl -s -X POST $BASE/rpc -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" -d '{"op":"ping","params":{"echo":"hi"}}'
curl -s -X POST $BASE/rpc -H "Authorization: Bearer $TOKEN" \
  -d '{"batch":[{"op":"device_info"},{"op":"battery_status"},{"op":"stream_status"}],"stop_on_error":false}'
curl -s -X POST $BASE/proxy -H "Authorization: Bearer $TOKEN" \
  -d '{"url":"https://example.com","timeout_ms":10000,"max_body_bytes":4096}'
curl -s -o frame.jpg "$BASE/frame?token=$TOKEN&quality=80&max_width=720"
curl -sN "$BASE/stream?token=$TOKEN&fps=3&quality=60&max_width=720" -o stream.mjpeg
```

WebSocket (Node.js):

```js
const ws = new WebSocket("ws://127.0.0.1:8765/ws?token=" + TOKEN);
ws.onopen = () => ws.send(JSON.stringify({ id: 1, op: "device_info" }));
ws.onmessage = (e) => console.log(e.data);
// {"op":"device_info","ok":true,"result":{...},"type":"rpc_result","id":1}
```

---

## 5. 지원 op (38개)

### 상태 / 유틸

| op | params | 결과 |
| --- | --- | --- |
| `ping` | `echo`(선택) | `ok:true, pong:true, ts, seq, uptime_s, version` |
| `device_info` | — | `model`("iPhone 6s"), `machine`("iPhone8,1"), `system_version`, `screen_width/height`, `battery_level/percent`, `lan_addresses`, `storage`, `ops` 등 |
| `battery_status` | — | `level` 0~1, `percent`, `state`(charging/full/unplugged), `charging`, `low_power_mode` |
| `keep_screen_on` | `enabled`(기본 true) | `UIApplication.shared.isIdleTimerDisabled` 설정, `keep_screen_on` 반환 |
| `screen_brightness` | `level` 0.0~1.0 / `percent` / `delta`(선택) | 설정 전 `UIScreen.main.brightness` 조회·변경, `brightness`, `percent`, `changed` |

### 화면 / 스트리밍 / 녹화

| op | params | 결과 |
| --- | --- | --- |
| `screenshot` | `quality`(80), `max_width`(0), `source`(`auto`/`replaykit`/`in_app`) | ReplayKit 최신 프레임 우선, 방송이 없으면 앱 자체 화면 스냅샷으로 폴백. `source`, `width/height`, `bytes`, `image_base64` |
| `stream_status` | — | `broadcast_active`, `frame_available`, `frame_age_ms`, `frame_width/height`, `frame_seq`, `source`, `stream_clients`, `screen_recording` |
| `screen_record_start` | `fps`(5, 1~10), `max_duration_ms`(0), `bitrate_kbps`(1500), `max_width`, `filename` | 방송 프레임을 `Documents/screen_recordings/*.mp4`(H.264, `AVAssetWriter`)로 녹화 시작. `path`, `location:"documents"`, `recording:true` |
| `screen_record_stop` | `auto_stopped`(선택) | 녹화 종료. `stopped:true`, `path`, `bytes`, `duration_ms`, `frames`, `fps`, `sha256` |
| `screen_record_status` | — | `recording`, `elapsed_ms`, `frames`, `bytes`, `remaining_ms`, `last_result` |

### 네트워크 진단

| op | params | 결과 |
| --- | --- | --- |
| `http_probe` | `url`, `method`(GET…OPTIONS), `timeout_ms`(100~60000), `max_body_bytes`(≤512KB), `follow_redirects`, `headers`, `body`, `include_public_ip` | `status`, `reason`, `latency_ms`, `final_url`, `content_type`, `response_headers`, `body`, `body_bytes`, `body_truncated` |
| `net_check` | `host`, `port`(1~65535), `timeout_ms`(≤30000) | TCP connect 성공 여부 `reachable`, `resolved_ip`, `latency_ms`, 실패 시 `dns_failed`/`connect_failed` |
| `dns_lookup` | `host`, `type`(`A`/`AAAA`/`ALL`) | `addresses`, `ipv4`, `ipv6`, `count`, `canonical_host`, `latency_ms` |
| `proxy_forward` | HTTP: `url`, `method`, `headers`, `body`, `timeout_ms`, `max_body_bytes`, `allow_private` / TCP: `mode:"tcp"`, `host`, `port`, `send`/`data_base64`, `timeout_ms`, `read_timeout_ms`, `max_read_bytes`, `allow_private` | HTTP는 `status`, `headers`, `body`, `bytes_read`, `truncated`, `elapsed_ms`; TCP는 `connected`, `data_text`, `data_base64`, `timed_out`. 루프백·사설·링크로컬·CGNAT·ULA는 기본 `403 private_network_blocked` (`allow_private:true` 로만 허용) |

### 카메라 / 오디오 / TTS

| op | params | 결과 |
| --- | --- | --- |
| `camera_snap` | `camera`(`back`/`front`), `quality`(80), `max_width`(0), `include_base64`(true) | `AVCapturePhotoOutput` 촬영 → `image_base64`, `width/height`, `bytes`. 권한 없으면 `camera_permission_denied` |
| `audio_record_start` | `format`(`m4a`/`wav`/`caf`), `sample_rate`, `channels`, `bit_rate`, `max_duration_ms` | `AVAudioRecorder` → `Documents/recordings/rec_*.m4a`, `path`, `recording:true` |
| `audio_record_stop` | `include_base64`(false) | `path`, `bytes`, `duration_ms`, `sha256`, (옵션) `data_base64` |
| `audio_play` (`audio_record_play` 별칭) | `path`(Documents 상대), `loop`, `volume`, `stop:true`(정지) | `playing:true`, `path`, `bytes`, `duration_ms`, `loop` |
| `tts_speak` | `text`, `lang`(기본 기기 언어, 예 `ko-KR`), `rate`(0.5), `pitch`(1.0), `volume`, `queue`(`interrupt`/`add`) | `AVSpeechSynthesizer` 발화, `speaking:true`, `utterance_id`, `lang`, `voice_available` |
| `tts_stop` | `release`(선택) | `stopped:true`, `speaking:false` |

### 센서 / 위치

| op | params | 결과 |
| --- | --- | --- |
| `sensor_snapshot` | `window_ms`/`timeout_ms`(600, 100~5000), `sensors`(선택 배열) | `accelerometer`(g), `gyroscope`(rad/s), `magnetometer`(µT), `device_motion`(roll/pitch/yaw·gravity·user_acceleration), `barometer`(hPa·relative_altitude_m), `sensors`, `available_count` |
| `location_snapshot` | `timeout_ms`(8000) | `CLLocationManager` 1회 측위. `latitude`, `longitude`, `altitude`, `horizontal_accuracy`, `accuracy`, `speed`, `course`, `age_ms`. 권한 없으면 `location_permission_denied` |

### 딥링크 / 클립보드

| op | params | 결과 |
| --- | --- | --- |
| `deeplink` | `url` | `UIApplication.shared.open` → `opened`, `handled`, `scheme` |
| `clipboard_get` | — | `has_text`, `text`, `length` |
| `clipboard_set` | `text`, `label`(선택) | `set:true`, `has_text`, `length`, `verified` |

### 연락처 / 사진 / 캘린더 / 알림

| op | params | 결과 |
| --- | --- | --- |
| `contacts_query` | `query`, `limit`(50, ≤500) | `contacts:[{id,name,given_name,family_name,organization,phones,emails}]`, `count`, `total_scanned` |
| `media_list` | `type`(`photo`/`video`/`all`), `limit`(50, ≤500), `offset` | `assets:[{id,type,width,height,created_ms,duration_s,filename,uti}]`, `count`, `total` |
| `media_thumbnail` | `id`(PHAsset localIdentifier), `max_px`(256), `quality`(70) | `image_base64`, `width/height`, `bytes` |
| `calendar_list` | `days`(7), `from_ms`/`to_ms`(또는 `*_iso`), `limit`(100), `calendar_id` | `events:[{id,title,location,start_ms,end_ms,begin_iso,end_iso,all_day,calendar,has_alarms}]`, `count`, `total` |
| `calendar_add` | `title`, `start_ms`(또는 `start_iso`), `end_ms`, `all_day`, `location`, `notes`/`description`, `calendar_id`, `reminder_minutes`, `url` | `saved:true`, `id`, `calendar`, `start_ms/end_ms` |
| `local_notify` | `title`, `body`/`message`, `subtitle`, `delay_ms`, `id`, `badge` | `UNUserNotificationCenter` 로컬 알림. `scheduled:true`, `delivered`, `id`, `status` |

### 파일 / 설정

| op | params | 결과 |
| --- | --- | --- |
| `file_list` | `location`(`documents` 기본 / `app_group` / `caches` / `tmp`), `path`, `limit`(500) | `entries:[{name,path,type,is_dir,size,mtime_ms,mime}]`, `count`, `total`, `absolute_path` |
| `file_read` | `location`, `path`, `offset`, `max_bytes`(1MB, ≤16MB), `encoding`(`utf8`/`base64`) | `text` 또는 `data_base64`, `bytes`, `returned_bytes`, `sha256`, `truncated` |
| `file_write` | `location`, `path`, `text`/`content`/`data` 또는 `data_base64`, `append` | `written:true`, `bytes`, `total_bytes`, `sha256` |
| `file_delete` | `location`, `path`, `recursive`(false) | `deleted:true`, `type`. 비어 있지 않은 디렉터리는 `recursive:true` 필요 |
| `config_export` | `redact_secrets`(true) | `format:"pixelagent-config"`, `bundle_version:1`, `preferences`, `relay`, `token`(redacted) |
| `config_import` | `bundle`(객체 또는 JSON 문자열), `sections`(선택) | `applied:true`, `sections`, `token_restored`, `requires_server_restart` |

경로는 샌드박스 루트(`documents` = Documents, `app_group` = App Group 컨테이너 등) 밖으로 나가는 `..`·
절대 경로를 거부합니다(`invalid_path`).

### Android 전용 op → `unsupported_on_stock_ios`

`dump`, `tap`, `long_click`, `swipe`, `scroll`, `unlock`, `ime_input`, `input_text`, `press`, `app_start`,
`wait_for_text*`, `click_*`, `pinch`, `gesture`, `screen_diff`, `macro_*`, `webhook_*`, `watchdog_*`, `mdns`,
`hub_*`, `overlay_*`, `agent_goal*`, `sms_list`, `logcat_tail`, `self_update`, `token_manage`, `audit_logs` 등
Android의 AccessibilityService / MediaProjection / 시스템 API가 필요한 op는 다음을 반환합니다.

```json
{"op":"tap","ok":false,"error":"unsupported_on_stock_ios","platform":"ios","stock_ios":true,"detail":"...","supported_ops":[...]}
```

목록에 없는 이름은 `{"ok":false,"op":"...","error":"unknown_op: ..."}` 입니다.

---

## 6. iOS 순정 제약 (설계 근거)

- **접근성 트리/터치 주입 불가**: 순정 iOS에는 Android `AccessibilityService` 같은 공개 API가 없어 `dump`·`tap`·`swipe`·
  `input_text` 류는 구현할 수 없습니다 → `unsupported_on_stock_ios`.
- **화면 캡처**: 앱 자체 화면은 `drawHierarchy` 스냅샷으로 가능하지만, 다른 앱 화면은 ReplayKit Broadcast
  Extension + App Group 공유로만 얻을 수 있습니다. 그래서 `screenshot`은 방송이 없으면 앱 화면으로 폴백하고
  `/stream`·`/frame`도 같은 소스를 씁니다.
- **백그라운드**: 앱이 백그라운드로 내려가면 로컬 서버는 중지됩니다 → Guided Access + 화면 방송으로 상시 거치.
- **cloudflared**: 샌드박스에서 외부 바이너리 실행 불가 → Mac/서버에서 터널을 열거나(폰은 `0.0.0.0` 바인딩)
  Reverse WebSocket Relay로 아웃바운드 연결.
- **App Group**: Broadcast 확장과 프레임을 공유하려면 `group.app.withpic.pixelagent` 이 서명에 포함되어야 합니다.

---

## 7. 정적 검증 (Linux 환경)

```bash
python3 tools/ios-verify/verify.py
```

검증 항목:

1. `project.pbxproj` OpenStep plist 파싱, 모든 UUID 참조 일치·고아 객체 없음, 그룹 경로의 파일 존재,
   Sources 페이즈 ↔ 디스크의 모든 Swift 파일 일치, 확장 embed(`dstSubfolderSpec = 13`), 타깃/프로젝트 빌드 설정
   (`IPHONEOS_DEPLOYMENT_TARGET = 15.0`, `SWIFT_VERSION = 5.0`, 번들 ID, entitlements, Info.plist 경로), 외부 패키지 없음.
2. Info.plist·entitlements XML 유효성, 권한 설명 문자열, `NSExtension` 키, App Group.
3. 모든 `.swift` tree-sitter-swift 파싱(ERROR 0), 괄호/중괄호/대괄호 균형, iOS 16+/17+ API 블랙리스트,
   프레임워크 import 화이트리스트, Package.swift/Podfile 부재.
4. RPC 스펙: `Ops.swift` 지원 op ↔ 브리프 필수 op ↔ README 표, 디스패처 커버리지, Android 전용 op →
   `unsupported_on_stock_ios`, 엔드포인트·인증 규칙·MJPEG 경계·WebSocket 핸드셰이크/인증/응답 타입,
   프록시 사설망 차단, 릴레이 프로토콜, 콘솔 HTML 기능·`<script>` `node --check`·DOM id 일치.
5. `project.yml`·워크플로(`ios/ci/ios.yml` 템플릿 또는 `.github/workflows/ios.yml`) YAML 유효성과 필수 키, 공유 scheme XML ↔ 타깃 UUID 일치.

**미실행 항목**: Mac Xcode `xcodebuild` 컴파일, iPhone 6s 실기기 설치·실행, ReplayKit 방송 실동작, App Group
서명·entitlement 실동작. (Linux 환경 제약)
