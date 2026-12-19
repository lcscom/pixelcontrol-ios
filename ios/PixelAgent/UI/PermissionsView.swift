import SwiftUI

struct PermissionsView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        List {
            Section(header: Text("권한 상태"), footer: Text("iOS에서는 한 번 거부하면 같은 앱에서 다시 물어보지 않습니다. '요청' 버튼은 아직 미결정(notDetermined) 상태일 때만 시스템 확인창을 띄우고, 거부된 권한은 '설정'에서 켜야 합니다.")) {
                ForEach(PermissionKind.allCases) { kind in
                    PermissionRow(kind: kind, state: app.permissionStates[kind] ?? .unknown)
                }
            }

            Section {
                Button("권한 상태 새로고침") { app.refreshPermissions() }
                Button("iOS 설정 앱에서 PixelAgent 열기") { app.openSystemSettings() }
            }
        }
        .listStyle(GroupedListStyle())
        .navigationTitle("권한")
        .onAppear { app.refreshPermissions() }
    }
}

struct PermissionRow: View {
    let kind: PermissionKind
    let state: PermissionState
    @EnvironmentObject var app: AppState

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: kind.iconName)
                .frame(width: 26)
                .foregroundColor(.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(.body)
                Text(kind.purpose).font(.caption).foregroundColor(.secondary)
                Text(state.label)
                    .font(.caption)
                    .foregroundColor(stateColor)
            }

            Spacer()

            if state == .notDetermined {
                Button("요청") { app.requestPermission(kind) }
                    .font(.caption)
            } else if !state.isGranted {
                Button("설정") { app.openSystemSettings() }
                    .font(.caption)
                    .foregroundColor(.orange)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(.green)
            }
        }
        .padding(.vertical, 2)
    }

    private var stateColor: Color {
        if state.isGranted { return .green }
        if state == .notDetermined { return .orange }
        return .red
    }
}
