import SwiftUI

struct RelayView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        List {
            Section(header: Text("Reverse WebSocket Relay"), footer: Text("iOS 샌드박스에서는 cloudflared 바이너리를 직접 실행할 수 없습니다. 외부 릴레이 서버(wss://...)로 아웃바운드 WebSocket을 열어 두면, 릴레이가 보내는 {id, op, params} 또는 {batch:[...]} 요청을 PixelAgent가 실행하고 {type:'rpc_result', id, op, ok, result} 로 돌려줍니다. (재연결은 1→2→4→8→16→30초 백오프)")) {
                Toggle("릴레이 사용", isOn: $app.relayEnabled)

                VStack(alignment: .leading, spacing: 4) {
                    Text("릴레이 URL").font(.caption).foregroundColor(.secondary)
                    TextField("wss://relay.example.com/agent", text: $app.relayURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                        .font(.system(.footnote, design: .monospaced))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("릴레이 토큰 (선택 — Authorization: Bearer 헤더)").font(.caption).foregroundColor(.secondary)
                    SecureField("relay token", text: $app.relayToken)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .font(.system(.footnote, design: .monospaced))
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("기기 이름 (X-Device-Name)").font(.caption).foregroundColor(.secondary)
                    TextField("iphone", text: $app.relayDeviceName)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }

                Button("저장 및 재연결") { app.saveRelay() }
                Button("지금 재연결") { app.relayReconnect() }
            }

            Section(header: Text("연결 상태")) {
                statusRow("상태", relayStateLabel)
                statusRow("주소", PAJSON.stringValue(app.relayStatus["url"], "-"))
                statusRow("기기 이름", PAJSON.stringValue(app.relayStatus["device_name"], "-"))
                statusRow("토큰 설정", PAJSON.boolValue(app.relayStatus["token_set"], false) ? "있음" : "없음")
                statusRow("받은 메시지", "\(PAJSON.int64Value(app.relayStatus["messages_received"]))")
                statusRow("처리한 RPC", "\(PAJSON.int64Value(app.relayStatus["rpc_requests"]))")
                statusRow("재연결 시도", "\(PAJSON.int64Value(app.relayStatus["reconnect_attempts"])) / 누적 \(PAJSON.int64Value(app.relayStatus["total_reconnects"]))")
                statusRow("마지막 오류", PAJSON.stringValue(app.relayStatus["last_error"], "-"))
            }

            Section(header: Text("릴레이 프로토콜 예시")) {
                Text("→ {\"id\":1,\"op\":\"ping\",\"params\":{\"echo\":\"hi\"}}\n← {\"type\":\"rpc_result\",\"id\":1,\"op\":\"ping\",\"ok\":true,\"result\":{...}}\n→ {\"id\":2,\"batch\":[{\"op\":\"device_info\"}]}\n← {\"type\":\"rpc_result\",\"id\":2,\"ok\":true,\"count\":1,\"results\":[...]}\n→ {\"type\":\"ping\"}  ← {\"type\":\"pong\",\"ts\":...}")
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundColor(.secondary)
            }
        }
        .listStyle(GroupedListStyle())
        .navigationTitle("릴레이")
        .onAppear {
            app.relayStatus = RelayClient.shared.status()
        }
    }

    private var relayStateLabel: String {
        let state = PAJSON.stringValue(app.relayStatus["state"], "disabled")
        switch state {
        case "connected": return "연결됨"
        case "connecting": return "연결 중…"
        case "waiting": return "재연결 대기 중"
        case "failed": return "실패"
        case "disabled": return "꺼짐"
        default: return state
        }
    }

    private func statusRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
                .font(.footnote)
        }
    }
}
