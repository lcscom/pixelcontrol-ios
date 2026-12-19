import SwiftUI
import ReplayKit
import UIKit

/// Wraps RPSystemBroadcastPickerView so the user can start/stop the PixelAgent Broadcast
/// Upload Extension (ReplayKit screen broadcast) from inside the app.
struct SystemBroadcastPicker: UIViewRepresentable {
    var preferredExtension: String = AgentInfo.broadcastBundleID

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false
        picker.backgroundColor = .clear
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
    }
}

struct BroadcastView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        List {
            Section(header: Text("화면 방송 (ReplayKit Broadcast Extension)")) {
                HStack(alignment: .top, spacing: 12) {
                    SystemBroadcastPicker()
                        .frame(width: 60, height: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("화면 방송 시작 / 중지").font(.headline)
                        Text("왼쪽 버튼을 누르면 시스템 방송 선택창이 뜹니다. 'PixelAgent Broadcast'를 고르고 '방송 시작'을 누르세요. 방송이 켜지면 PixelAgentBroadcast 확장이 App Group(group.app.withpic.pixelagent) 컨테이너에 JPEG 프레임을 기록하고, screenshot · /stream · /frame 이 실제 화면을 보여줍니다.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                HStack {
                    Text("방송 상태")
                    Spacer()
                    Text(app.broadcastActive ? "켜짐" : "꺼짐")
                        .foregroundColor(app.broadcastActive ? .green : .secondary)
                }
                HStack(alignment: .top) {
                    Text("최신 프레임")
                    Spacer()
                    Text(app.broadcastFrameText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.trailing)
                }

                if let img = app.latestFrameImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 240)
                        .cornerRadius(8)
                }

                Button("상태 새로고침") { app.refreshLive() }
            }

            Section(header: Text("24시간 상시 거치 — 사용법 유도(Guided Access)")) {
                guideRow("1", "설정 > 손쉬운 사용 > 사용법 유도(Guided Access)를 켜고 암호를 설정합니다.")
                guideRow("2", "설정 > 디스플레이 및 밝기 > 자동 잠금 > '안 함'으로 바꿉니다. (또는 keep_screen_on op)")
                guideRow("3", "PixelAgent 앱을 연 상태에서 홈 버튼을 삼중 클릭해 사용법 유도를 시작합니다. (홈 버튼이 없는 기기는 전원 버튼 삼중 클릭)")
                guideRow("4", "사용법 유도 시작 화면에서 '시간 제한 없음'을 고르고 시작합니다.")
                guideRow("5", "이 화면에서 서버를 켜고 화면 방송을 시작하면 앱이 종료되지 않고 계속 동작합니다.")

                Text("참고: iOS는 앱이 백그라운드로 내려가면 로컬 서버 수신이 중지됩니다. Guided Access와 화면 방송을 켠 상태로 PixelAgent를 화면에 띄워 두세요. 외부 접속은 같은 Wi-Fi의 LAN 주소 또는 LAN 주소를 Mac/서버의 cloudflared로 터널링해 사용합니다.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Section(header: Text("MP4 화면 녹화 (screen_record_start / stop / status)")) {
                HStack {
                    Text("녹화 상태")
                    Spacer()
                    Text(app.screenRecording ? "녹화 중" : "대기")
                        .foregroundColor(app.screenRecording ? .red : .secondary)
                }
                Button("녹화 상태 새로고침") { app.refreshLive() }
                Text("screen_record_start 로 방송 프레임을 Documents/screen_recordings/*.mp4 (H.264, AVAssetWriter)로 저장합니다. 방송이 켜져 있어야 녹화할 수 있고, stop 시 bytes · duration_ms · sha256 · path 를 반환합니다.")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Section(header: Text("알려진 제약")) {
                Text("• 방송 프레임은 App Group 컨테이너를 거치므로 ReplayKit 방송이 꺼져 있으면 /stream 은 503, screenshot 은 앱 자체 화면 스냅샷으로 폴백합니다.")
                    .font(.caption)
                Text("• 무료 Apple ID(개인 팀) 서명에서는 App Group 기능이 제한될 수 있습니다. 이 경우 Broadcast 확장이 프레임을 쓸 수 없으니 유료 개발자 계정(또는 App Group을 지원하는 서명)을 사용하세요.")
                    .font(.caption)
            }
        }
        .listStyle(GroupedListStyle())
        .navigationTitle("방송")
        .onAppear { app.refreshLive() }
    }

    private func guideRow(_ number: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(number)
                .font(.caption.bold())
                .frame(width: 20, height: 20)
                .background(Color.accentColor.opacity(0.2))
                .cornerRadius(10)
            Text(text)
                .font(.footnote)
        }
    }
}
