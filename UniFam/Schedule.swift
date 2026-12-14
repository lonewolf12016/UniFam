import SwiftUI

struct WeeklyScheduleView: View {
    @Environment(\.appTheme) private var theme
    @Binding var days: [[AccessWindow]]
    private let dayNames = Calendar.current.weekdaySymbols
    @State private var copyMenu: Int?

    var body: some View {
        List {
            Section {
                ForEach(0..<7) { index in
                    NavigationLink {
                        DayScheduleView(title: dayName(index), windows: $days[index])
                    } label: {
                        LabeledContent(dayName(index), value: countLabel(days[index].count))
                    }
                    .swipeActions {
                        Button("Copy", systemImage: "doc.on.doc") { copyMenu = index }
                            .tint(theme.accent)
                    }
                    .contextMenu {
                        Button("Copy blocks", systemImage: "doc.on.doc") { copyMenu = index }
                    }
                }
            } footer: {
                Text("Open a day to add one or more allowed periods. Swipe to copy a day’s blocks. Schedules are saved as drafts on this iPhone.")
            }
        }
        .themedSurface()
        .navigationTitle("Internet schedule")
        .confirmationDialog("Replace blocks on other days?", isPresented: Binding(
            get: { copyMenu != nil }, set: { if !$0 { copyMenu = nil } }
        ), titleVisibility: .visible, presenting: copyMenu) { source in
            Button("Copy to weekdays") { copy(source, to: 0..<5) }
            Button("Copy to weekend") { copy(source, to: 5..<7) }
            Button("Copy to every day") { copy(source, to: 0..<7) }
        }
    }

    private func dayName(_ index: Int) -> String { dayNames[(index + 1) % 7] }

    private func countLabel(_ count: Int) -> String {
        switch count {
        case 0: "No access blocks"
        case 1: "1 block"
        default: "\(count) blocks"
        }
    }

    private func copy(_ source: Int, to targets: Range<Int>) {
        var updated = days
        for target in targets { updated[target] = days[source] }
        days = updated
    }
}

private struct DayScheduleView: View {
    let title: String
    @Binding var windows: [AccessWindow]

    var body: some View {
        List {
            ForEach(windows.indices, id: \.self) { index in
                Section("Block \(index + 1)") {
                    DatePicker("Allow from", selection: time($windows[index].start),
                               displayedComponents: .hourAndMinute)
                    DatePicker("Allow until", selection: time($windows[index].end),
                               displayedComponents: .hourAndMinute)
                    if windows[index].end < windows[index].start {
                        Text("Ends the following day").foregroundStyle(.secondary)
                    } else if windows[index].end == windows[index].start {
                        Text("Equal times allow zero minutes").foregroundStyle(.secondary)
                    }
                    Button("Remove block", role: .destructive) { windows.remove(at: index) }
                }
            }
            Section {
                Button("Add access block", systemImage: "plus") {
                    windows.append(AccessWindow(start: 900, end: 1080))
                }
            } footer: {
                Text("Overlapping blocks form one continuous allowed period. Overnight blocks carry into the next day.")
            }
        }
        .themedSurface()
        .navigationTitle(title)
        .environment(\.timeZone, .gmt)
    }

    private func time(_ minutes: Binding<Int>) -> Binding<Date> {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return Binding {
            Date(timeIntervalSinceReferenceDate: Double(minutes.wrappedValue * 60))
        } set: {
            let parts = calendar.dateComponents([.hour, .minute], from: $0)
            minutes.wrappedValue = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }
    }
}
