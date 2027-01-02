import Combine
import SwiftUI

/// How a group's Activity tab reads its hosts, which of them it can reach, and how it connects to the others.
struct ActivitySource {
    let reading: ActivityReading
    let connect: ActivityConnect
    let reached: Set<String>
    let changes: AnyPublisher<(entry: ActivityEntry, host: String), Never>
}

/// A group's Activity tab. It reads on when one of the group's hosts connects, and takes what they push.
struct GroupActivityView: View {
    @StateObject private var model: ActivityModel
    private let source: ActivitySource
    private let names: [String: String]
    private let messaging: Bool

    init(group: AccountGroup, hosts: [GroupHost], source: ActivitySource) {
        _model = StateObject(wrappedValue: ActivityModel(group: group.id, hosts: group.hosts, reading: source.reading,
            connect: source.connect))
        self.source = source
        names = Dictionary(hosts.map { ("host:" + $0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        messaging = group.messaging
    }

    var body: some View {
        ActivityListView(model: model, name: { Self.name($0, names: names) }, messaging: messaging)
            .onReceive(source.changes) { model.take($0.entry, from: $0.host) }
            .onChange(of: source.reached.intersection(model.hosts)) { _ in Task { await model.load() } }
    }

    /// A host's name. An item from one of the account's own devices is from the owner, in Astation.
    static func name(_ principal: String, names: [String: String]) -> String {
        if let name = names[principal] { return name }
        if principal.hasPrefix("member:") { return "Astation" }
        return principal.hasPrefix("host:") ? String(principal.dropFirst("host:".count)) : principal
    }
}

/// A group's Activity: its messages and tasks, newest first, each with its status bar and the decisions that
/// apply.
struct ActivityListView: View {
    static let none = "No messages or tasks yet."
    static let messagingOff = "Turn on messaging to let these hosts talk to each other."

    @ObservedObject var model: ActivityModel
    /// A principal's name: a host's for `host:<host_id>`, a device's for `member:<device_id>`.
    let name: (String) -> String
    /// The group's messaging is on.
    let messaging: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Messages and tasks").font(.headline)
            GroupBox {
                let entries = model.list.entries
                if !entries.isEmpty {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.row) { index, entry in
                            if index > 0 { Divider() }
                            ActivityRow(model: model, entry: entry, route: entry.route(name: name), reason: entry.shownReason(name: name))
                                .padding(.vertical, 8).padding(.horizontal, 4)
                        }
                    }
                } else if model.unread {
                    VStack(spacing: 8) {
                        Text(ActivityModel.unread).foregroundStyle(.secondary)
                        Button("Try Again") { Task { await model.open() } }.controlSize(.small)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                } else if model.read {
                    Text(messaging ? Self.none : Self.messagingOff)
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 12)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, 12)
                }
            }
            (Text("Status comes from signed receipts that only the sender can read. On a host, ")
                + Text("atem message status <id>").font(.caption.monospaced()) + Text(" shows the same line."))
                .font(.caption).foregroundStyle(.secondary)
        }
        .task { await model.open() }
        .modifier(ActivityFailureAlert(model: model))
    }

    /// " PST", as the Mac had it at that time.
    static func zone(_ date: Date) -> String { TimeZone.current.abbreviation(for: date).map { " " + $0 } ?? "" }

    /// The time for an item of today, with its date for an earlier one.
    static func when(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        date.formatted(date: calendar.isDate(date, inSameDayAs: now) ? .omitted : .abbreviated, time: .shortened) + zone(date)
    }
}

/// Why a decision didn't go through.
struct ActivityFailureAlert: ViewModifier {
    @ObservedObject var model: ActivityModel

    func body(content: Content) -> some View {
        content.alert(model.failure?.title ?? "", isPresented: Binding(get: { model.failure != nil }, set: { if !$0 { model.failure = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(model.failure?.text ?? "") }
    }
}

/// The decisions an item offers.
struct ActivityActions: View {
    @ObservedObject var model: ActivityModel
    let entry: ActivityEntry

    var body: some View {
        HStack(spacing: 8) {
            ForEach(entry.actions, id: \.self) { action in
                Button(action.title) { Task { await model.perform(action, on: entry) } }.controlSize(.small).fixedSize()
            }
        }
        .disabled(model.acting.contains(entry.row))
    }
}

private struct ActivityRow: View {
    let model: ActivityModel
    let entry: ActivityEntry
    /// "Truck → Genie"
    let route: String
    let reason: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The buttons go under the route, and the ID under the status, where the two don't fit on one line.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    heading
                    Spacer(minLength: 8)
                    ActivityActions(model: model, entry: entry)
                }
                VStack(alignment: .trailing, spacing: 6) {
                    HStack(spacing: 8) {
                        heading
                        Spacer(minLength: 0)
                    }
                    ActivityActions(model: model, entry: entry)
                }
            }
            if let current = entry.current {
                MessageStatusBar(steps: entry.steps, current: current, tone: entry.tone)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    status.fixedSize()
                    id
                }
                VStack(alignment: .leading, spacing: 4) {
                    status.fixedSize(horizontal: false, vertical: true)
                    id
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var heading: some View {
        let task = entry.kind == .task
        Text(task ? "TASK" : "MESSAGE")
            .font(.system(size: 10.5, weight: .bold)).tracking(0.5)
            .foregroundStyle(task ? Color.accentColor : Color.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background((task ? Color.accentColor : Color.secondary).opacity(0.14), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
        Text(route).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
        Text(ActivityListView.when(entry.createdAt)).font(.caption).foregroundStyle(.tertiary).fixedSize()
    }

    private var status: some View {
        (Text(entry.status.label).fontWeight(.semibold) + Text(reason.map { " · " + $0 } ?? ""))
            .font(.caption).foregroundStyle(.secondary)
    }

    private var id: some View {
        Text(entry.shortID).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
            .textSelection(.enabled)
    }
}

/// An item's steps in a row, filled up to the one it is at. Where the row is too narrow for every step's name,
/// only the current one keeps its name. The line under the bar says the same in words.
struct MessageStatusBar: View {
    let steps: [MessageStatus]
    let current: Int
    let tone: ActivityEntry.Tone

    var body: some View {
        ViewThatFits(in: .horizontal) {
            bar(named: true)
            bar(named: false)
        }
        .accessibilityHidden(true)
    }

    private func bar(named: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                if index > 0 {
                    Rectangle().fill(index <= current ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: named ? 20 : 14, height: 1.5).padding(.horizontal, named ? 5 : 4)
                }
                HStack(spacing: 5) {
                    dot(index)
                    if named || index == current {
                        Text(step.label).font(.system(size: 11, weight: index == current ? .semibold : .regular))
                            .foregroundStyle(index == current ? AnyShapeStyle(.primary) : index < current ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    }
                }
            }
        }
        .fixedSize()
        .padding(3)
    }

    @ViewBuilder
    private func dot(_ index: Int) -> some View {
        if index < current {
            Circle().fill(Color.accentColor).frame(width: 9, height: 9)
        } else if index == current {
            Circle().fill(color).frame(width: 9, height: 9)
                .background(Circle().fill(color.opacity(0.22)).frame(width: 15, height: 15))
        } else {
            Circle().strokeBorder(Color.secondary.opacity(0.6), lineWidth: 1.5).frame(width: 9, height: 9)
        }
    }

    private var color: Color { tone.color }
}

extension ActivityEntry.Tone {
    var color: Color {
        switch self {
        case .plain: return .accentColor
        case .waiting: return .orange
        case .bad: return .red
        case .good: return .green
        }
    }
}
