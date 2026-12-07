import AppKit
import SwiftUI
import LanLatchCore

struct ActivityView: View {
    let model: AppModel
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            PageHeader {
                Text("Activity")
            } actions: {
                Button("Copy Log") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(ActivityLog(entries: model.activity).exportText(), forType: .string)
                }
                .disabled(model.activity.isEmpty)
                Button("Clear") { confirmClear = true }
                    .disabled(model.activity.isEmpty)
            }
            .confirmationDialog("Clear the activity log?", isPresented: $confirmClear) {
                Button("Clear", role: .destructive) { model.clearActivity() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("All \(model.activity.count) entries are removed. This can't be undone.")
            }
            Form {
                Section {
                    if model.activity.isEmpty {
                        HelpText("Nothing has happened yet.")
                    }
                    ForEach(model.activity.reversed()) { entry in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: icon(entry.kind)).foregroundStyle(color(entry.kind)).frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.message).font(.system(size: 13))
                                    .fixedSize(horizontal: false, vertical: true)
                                if let name = entry.serverName {
                                    Text(name).font(.system(size: 11)).foregroundStyle(.secondary)
                                }
                            }
                            Spacer(minLength: 12)
                            Text(ActivityDate.label(entry.date))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
    }

    private func icon(_ kind: ActivityEntry.Kind) -> String {
        switch kind {
        case .evaluation: "arrow.triangle.2.circlepath"
        case .routeChange: "arrow.left.arrow.right"
        case .mount: "externaldrive.badge.plus"
        case .unmount: "eject"
        case .error: "exclamationmark.triangle.fill"
        case .info: "info.circle"
        }
    }

    private func color(_ kind: ActivityEntry.Kind) -> Color {
        switch kind {
        case .error: Palette.red
        case .routeChange: Palette.indigo
        case .mount: Palette.green
        default: .secondary
        }
    }
}

/// A short timestamp for log rows: the time today, "Yesterday" plus the time, the date without the year this
/// year, the full date before that.
enum ActivityDate {
    static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) { return "Yesterday, \(time)" }
        if calendar.isDate(date, equalTo: now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}
