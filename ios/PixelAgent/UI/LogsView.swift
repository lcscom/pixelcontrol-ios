import SwiftUI

struct LogsView: View {
    @EnvironmentObject var app: AppState

    var body: some View {
        List {
            if app.logs.isEmpty {
                Text("아직 기록된 RPC 요청이 없습니다.")
                    .foregroundColor(.secondary)
            } else {
                ForEach(app.logs) { entry in
                    LogRow(entry: entry)
                }
            }
        }
        .listStyle(PlainListStyle())
        .navigationTitle("최근 RPC 로그")
        .navigationBarItems(trailing: Button("지우기") { app.clearLogs() })
    }
}

struct LogRow: View {
    let entry: PALogEntry

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: entry.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(entry.ok ? .green : .red)
                    .font(.caption)
                Text(entry.op.isEmpty ? "(empty)" : entry.op)
                    .font(.system(.footnote, design: .monospaced))
                    .bold()
                Spacer()
                Text("\(entry.ms) ms")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            HStack(spacing: 6) {
                Text(Self.timeFormatter.string(from: Date(timeIntervalSince1970: Double(entry.tsMs) / 1000.0)))
                    .font(.caption2)
                    .foregroundColor(.secondary)
                Text(entry.source + (entry.client.isEmpty ? "" : " · " + entry.client))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            if !entry.error.isEmpty {
                Text(entry.error)
                    .font(.caption2)
                    .foregroundColor(.red)
            }
        }
        .padding(.vertical, 2)
    }
}
