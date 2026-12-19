import SwiftUI
import UIKit

struct DashboardView: View {
    @EnvironmentObject var app: AppState
    @State private var showRegenerateAlert = false

    private let endpoints: [String] = [
        "GET  /health        인증 없음 · 상태/ops",
        "POST /rpc           Bearer · 단건/배치",
        "GET  /ws            Bearer/토큰 · WebSocket RPC",
        "GET  /console       인증 없음 · 브라우저 콘솔",
        "POST /console/session  Bearer · 10분 세션",
        "GET  /stream        세션/토큰 · MJPEG",
        "GET  /frame         세션/토큰 · JPEG 1장",
        "POST /proxy         Bearer · HTTP/TCP 프록시"
    ]

    var body: some View {
        List {
            Section(header: Text("서버")) {
                Toggle("HTTP-RPC 서버 켜기", isOn: Binding(
                    get: { app.serverRunning },
                    set: { app.setServerRunning($0) }
                ))

                VStack(alignment: .leading, spacing: 6) {
                    Text("바인딩 주소")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Picker("바인딩", selection: Binding(
                        get: { app.bindLAN },
                        set: { app.setBindLAN($0) }
                    )) {
                        Text("127.0.0.1 (이 기기만)").tag(false)
                        Text("0.0.0.0 (LAN 허용)").tag(true)
                    }
                    .pickerStyle(SegmentedPickerStyle())
                    .disabled(app.serverRunning)
                    if app.serverRunning {
                        Text("바인딩·포트를 바꾸려면 서버를 끄세요.").font(.caption2).foregroundColor(.secondary)
                    }
                }

                HStack {
                    Text("포트")
                    TextField("8765", text: $app.portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 90)
                    Button("적용") { app.applyPort() }
                        .disabled(app.serverRunning)
                }

                HStack {
                    Text("상태")
                    Spacer()
                    Text(app.serverStatus)
                        .foregroundColor(app.serverRunning ? .green : .secondary)
                        .multilineTextAlignment(.trailing)
                }

                if let err = app.lastError {
                    Text(err).font(.caption).foregroundColor(.red)
                }
            }

            Section(header: Text("접속 주소")) {
                if app.serverRunning {
                    ForEach(app.addresses(), id: \.self) { addr in
                        HStack {
                            Text(addr)
                                .font(.system(.footnote, design: .monospaced))
                            Spacer()
                            Button("복사") { UIPasteboard.general.string = addr }
                                .font(.caption)
                        }
                    }
                    Text("같은 Wi-Fi에서는 LAN 주소로 바로 접속하고, 외부에서는 LAN 주소(127.0.0.1:8765)를 Mac·서버의 cloudflared로 터널링하세요. 브라우저 콘솔: http://<주소>/console")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("서버가 꺼져 있습니다. 위 토글을 켜세요.")
                        .foregroundColor(.secondary)
                }
            }

            Section(header: Text("Bearer 토큰"), footer: Text("/rpc · /ws · /proxy · /console/session 은 Authorization: Bearer <토큰> 이 필요합니다. /health 와 /console 은 토큰 없이 열립니다.")) {
                Text(app.token)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                HStack {
                    Button("토큰 복사") { app.copyToken() }
                    Spacer()
                    Button("재발급") { showRegenerateAlert = true }
                        .foregroundColor(.red)
                }
            }

            Section(header: Text("기기 상태")) {
                infoRow("모델", app.deviceModel)
                infoRow("iOS 버전", app.iosVersion)
                infoRow("배터리", app.batteryText)
                infoRow("화면 방송", app.broadcastActive ? "켜짐 (ReplayKit)" : "꺼짐")
                infoRow("최신 프레임", app.broadcastFrameText)
                infoRow("MP4 녹화", app.screenRecording ? "녹화 중" : "대기")
                infoRow("화면 유지", app.keepScreenOn ? "켜짐 (idle timer off)" : "꺼짐")
                infoRow("LAN IP", app.lanAddresses.isEmpty ? "없음" : app.lanAddresses.joined(separator: ", "))
            }

            Section(header: Text("엔드포인트")) {
                ForEach(endpoints, id: \.self) { line in
                    Text(line)
                        .font(.system(.caption, design: .monospaced))
                }
            }
        }
        .listStyle(GroupedListStyle())
        .navigationTitle("PixelAgent")
        .navigationBarItems(trailing: Button("새로고침") { app.refreshAll() })
        .alert(isPresented: $showRegenerateAlert) {
            Alert(
                title: Text("토큰을 재발급할까요?"),
                message: Text("지금 연결된 클라이언트는 새 토큰을 입력해야 합니다."),
                primaryButton: .destructive(Text("재발급")) { app.regenerateToken() },
                secondaryButton: .cancel(Text("취소"))
            )
        }
    }

    private func infoRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key)
            Spacer()
            Text(value)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }
}
