import AstationRemote
import AtemClient
import SwiftUI

/// "● Every 4 hours"
struct SchedulePill: View {
    let text: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text).fontWeight(.semibold)
        }
        .font(.system(size: 12))
        .foregroundStyle(color)
        .lineLimit(1)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
        .fixedSize()
    }
}

extension ScheduleStage {
    var color: Color {
        switch self {
        case .active, .waits: return .green
        case .paused, .orphaned, .asks: return .orange
        case .ended: return .secondary
        }
    }
}

/// What a schedule's card and its page can do.
struct ScheduleActions {
    /// Its host is there.
    var isOn = false
    /// An agent's page is open, which a new one can go to.
    var canStart = false
    var open: () -> Void = {}
    var change: () -> Void = {}
    var startAgain: () -> Void = {}
    var hide: () -> Void = {}
}

/// One schedule among an agent's tasks. Its runs are on its page.
struct ScheduleCard: View {
    let schedule: ScheduleInfo
    @ObservedObject var store: HostSchedules
    let host: String
    let actions: ScheduleActions
    var words = ScheduleText()

    var body: some View {
        let stage = schedule.stage
        VStack(alignment: .leading, spacing: 8) {
            Button(action: actions.open) {
                VStack(alignment: .leading, spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { pill; Spacer(minLength: 8); when }
                        VStack(alignment: .leading, spacing: 5) { pill; when }
                    }
                    Text(schedule.shownText).lineLimit(3).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Opens the schedule with its runs")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { line; Spacer(minLength: 8); ScheduleButtons(schedule: schedule, store: store, host: host, actions: actions) }
                VStack(alignment: .leading, spacing: 8) {
                    line
                    ScheduleButtons(schedule: schedule, store: store, host: host, actions: actions)
                        .frame(maxWidth: .infinity, alignment: stage.isQuestion || stage == .ended ? .leading : .trailing)
                }
            }
            if let failure = store.failures[schedule.scheduleId] { ScheduleProblem(failure) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(stage.isQuestion ? WindowLook.asks : WindowLook.card), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color(WindowLook.line)))
        .contentShape(Rectangle())
        .onTapGesture(perform: actions.open)
    }

    private var pill: some View { SchedulePill(text: words.pill(schedule), color: schedule.stage.color) }
    private var when: some View { Text(words.when(schedule)).font(.callout).foregroundStyle(.secondary).lineLimit(1) }

    @ViewBuilder private var line: some View {
        if let line = words.line(schedule) { Text(line).font(.callout).foregroundStyle(.secondary).lineLimit(2).help(line) }
    }
}

struct ScheduleCards: View {
    let schedules: [ScheduleInfo]
    let host: String
    let terminal: AgentTerminalController
    let store: HostSchedules

    var body: some View {
        // Their words count the days and the time that is left.
        TimelineView(.everyMinute) { _ in
            VStack(spacing: 8) {
                ForEach(schedules, id: \.scheduleId) { ScheduleCard(schedule: $0, store: store, host: host, actions: terminal.actions($0, host)) }
            }
        }
    }
}

/// Why something about a schedule didn't go through.
private struct ScheduleProblem: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
}

/// The decisions on a schedule's card, or all of them on its page.
private struct ScheduleButtons: View {
    let schedule: ScheduleInfo
    @ObservedObject var store: HostSchedules
    let host: String
    let actions: ScheduleActions
    var isPage = false
    @State private var isEnding = false

    private var isOn: Bool { actions.isOn && !store.acting.contains(schedule.scheduleId) }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { first; others }
            VStack(alignment: .leading, spacing: 8) { first; HStack(spacing: 8) { others } }
        }
        .fixedSize(horizontal: false, vertical: true)
        .alert("End this schedule?", isPresented: $isEnding) {
            Button("End Schedule", role: .destructive) { act(.end) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("No further runs start. A run that has already started goes on.") }
    }

    @ViewBuilder private var first: some View {
        if !schedule.isEnded, isPage ? schedule.mayRenew : schedule.stage == .asks {
            Button(ScheduleText.renew(schedule)) { act(.renew) }.buttonStyle(.borderedProminent).disabled(!isOn)
        }
    }

    @ViewBuilder private var others: some View {
        switch schedule.stage {
        case .ended:
            Button("Start Again", action: actions.startAgain).disabled(!actions.isOn || !actions.canStart)
            Button("Delete", action: actions.hide).buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("The host forgets it 30 days after its end")
        case .asks where !isPage:
            change
            Button("Let It End") { act(.letEnd) }.disabled(!isOn)
        case .orphaned where !isPage:
            Button("Keep It") { act(.resume) }.disabled(!isOn)
            end
        default:
            if isPage {
                change
                pause
                end
            } else {
                pause
                change
            }
        }
    }

    private var change: some View { Button("Change…", action: actions.change).disabled(!isOn) }

    @ViewBuilder private var pause: some View {
        if case .paused(let reason) = schedule.state {
            Button(reason == .senderRemoved ? "Keep It" : "Resume") { act(.resume) }.disabled(!isOn)
        } else { Button("Pause") { act(.pause) }.disabled(!isOn) }
    }

    private var end: some View {
        Button("End Schedule") { isEnding = true }.buttonStyle(.borderless).foregroundStyle(isOn ? .red : .secondary).disabled(!isOn)
    }

    private func act(_ act: ScheduleAct) { Task { await store.act(act, on: schedule, host) } }
}

/// A schedule's page, in the panel: its whole text, how it stands, and its last runs.
private struct SchedulePage: View {
    let schedule: ScheduleInfo
    @ObservedObject var store: HostSchedules
    @ObservedObject var activity: ActivityModel
    let host: String
    let actions: ScheduleActions
    let words: ScheduleText
    /// A device of the account in a sentence.
    let device: (String) -> String
    @State private var failure: String?

    /// What it was read for.
    private struct Reading: Equatable {
        let schedule: ScheduleInfo
        let isOn: Bool
    }

    var body: some View {
        let detail = store.details[schedule.scheduleId]
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(detail?.text ?? schedule.shownText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 0) {
                    let rows = words.rows(schedule, device: device)
                    ForEach(rows, id: \.name) { row in
                        if row.name != rows.first?.name { Divider() }
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text(row.name).foregroundStyle(.secondary).fixedSize()
                            Text(row.value).fontWeight(.medium).multilineTextAlignment(.trailing).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(.horizontal, 12).card()
                VStack(alignment: .leading, spacing: 8) {
                    if schedule.stage == .orphaned { Text(ScheduleText.orphaned).fixedSize(horizontal: false, vertical: true) }
                    ScheduleButtons(schedule: schedule, store: store, host: host, actions: actions, isPage: true)
                    if let failure = store.failures[schedule.scheduleId] ?? failure { ScheduleProblem(failure) }
                }
                if let runs = detail?.runs, !runs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Runs").font(.headline).accessibilityAddTraits(.isHeader)
                        VStack(spacing: 0) {
                            ForEach(runs, id: \.taskId) { run in
                                if run.taskId != runs.first?.taskId { Divider() }
                                row(run).padding(.vertical, 9)
                            }
                        }
                        .padding(.horizontal, 12).card()
                    }
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 14)
        }
        // Each change of it may be one of its runs.
        .task(id: Reading(schedule: schedule, isOn: actions.isOn)) {
            guard actions.isOn else { return }
            do {
                try await store.read(schedule.scheduleId, host)
                failure = nil
            } catch is CancellationError {} catch { failure = error.localizedDescription }
        }
    }

    private func row(_ run: ScheduleRun) -> some View {
        let entry = ActivityEntry(run, of: schedule, host: host)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                SchedulePill(text: run.status.label, color: entry.tone.color)
                Spacer(minLength: 8)
                Text(words.named(run.dueAt)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            if let answer = run.answer { Text(ScheduleText.shown(answer)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            if let reason = run.reason { Text(reason.text.prefix(1).uppercased() + reason.text.dropFirst()).font(.callout).foregroundStyle(.secondary) }
            if entry.needsDecision { ActivityActions(model: activity, entry: entry).disabled(!actions.isOn) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension ActivityEntry {
    /// A schedule's run as the task it is.
    init(_ run: ScheduleRun, of schedule: ScheduleInfo, host: String) {
        self.init(seq: 0, id: run.taskId, kind: .task, from: schedule.sender, host: host, status: run.status, reason: run.reason, n: 0,
            createdAt: ScheduleText.date(run.at), sessions: schedule.agent.session.map { [$0.sessionId] } ?? [], schedule: schedule.scheduleId)
    }
}

/// The form, in the panel.
private struct ScheduleFormView: View {
    @ObservedObject var form: ScheduleForm
    @ObservedObject var box: TaskBox
    let agent: String
    let isOn: Bool
    let sendInChat: (() -> Void)?
    let cancel: () -> Void
    let finished: () -> Void

    var body: some View {
        let problem = form.problem, isOff = box.step != .writing
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(form.title).font(.system(size: 15, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    MessageBox(placeholder: form.hasText || form.failure != nil ? "What should each run do?" : "Reading the text…",
                        text: $box.text, send: nil, focus: box.formFocus, leastLines: 3)
                        .disabled(isOff || !form.hasText)
                        .accessibilityLabel("Task to repeat")
                    times.disabled(isOff)
                    if let note = problem ?? form.plan.summary {
                        Text(note).font(.callout).foregroundStyle(problem == nil ? Color.secondary : .red).fixedSize(horizontal: false, vertical: true)
                    }
                    if let found = box.found, box.isInForm {
                        TaskCheckCard(found: found, agent: agent, anyway: form.kind == .change ? "Save Anyway" : "Start Anyway",
                            sendOnce: form.kind == .change ? nil : { go { await form.sendOnce() } },
                            use: box.use, sendInChat: sendInChat, edit: box.edit) { go { await form.start(anyway: true) } }
                    }
                    VStack(alignment: .trailing, spacing: 8) {
                        HStack(spacing: 8) {
                            Button("Cancel", action: cancel)
                            Button(box.step == .checking ? "Checking…" : form.button) { go { await form.start() } }
                                .buttonStyle(.borderedProminent)
                                .disabled(!isOn || !form.canStart)
                        }
                        if let failure = form.failure ?? (box.isInForm ? box.failure : nil) {
                            ScheduleProblem(failure)
                            if form.failure != nil { Button("Try Again") { Task { await form.read() } }.controlSize(.small).disabled(!isOn) }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .id("buttons")
                }
                .padding(.horizontal, 18).padding(.vertical, 16)
            }
            // What came of the button stands over it or under it.
            .onChange(of: box.found) { _, found in if found != nil { withAnimation { scroll.scrollTo("buttons", anchor: .bottom) } } }
            .onChange(of: box.failure) { _, failure in if failure != nil { withAnimation { scroll.scrollTo("buttons", anchor: .bottom) } } }
        }
        .task(id: isOn) { if isOn { await form.read() } }
    }

    private func go(_ start: @escaping () async -> Bool) { Task { if await start() { finished() } } }

    private var times: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
            row("How often") {
                Picker("How often", selection: $form.plan.interval) {
                    ForEach(SchedulePlan.intervals, id: \.self) { ms in
                        Text("Every " + (ms == ScheduleText.week ? "1 week" : ScheduleText.span(ms))).tag(UInt64?.some(ms))
                    }
                    Text("Other").tag(UInt64?.none)
                }
                if form.plan.interval == nil {
                    HStack(spacing: 6) {
                        number("Hours or days between two runs", $form.plan.otherInterval)
                        Picker("Unit", selection: $form.plan.otherUnit) {
                            Text("hours").tag(ScheduleText.hour)
                            Text("days").tag(ScheduleText.day)
                        }
                    }
                }
            }
            row("For how long") {
                Picker("For how long", selection: $form.plan.length) {
                    ForEach(SchedulePlan.lengths, id: \.self) { Text(ScheduleText.span($0)).tag(UInt64?.some($0)) }
                    Text("Other").tag(UInt64?.none)
                }
                if form.plan.length == nil {
                    HStack(spacing: 6) {
                        number("Days", $form.plan.otherLength)
                        Text("days")
                    }
                }
            }
            row("First run") {
                Picker("First run", selection: $form.plan.first) {
                    if form.kind == .change { Text("As Planned").tag(SchedulePlan.First.asPlanned) }
                    Text("Now").tag(SchedulePlan.First.now)
                    Text("Pick a Time").tag(SchedulePlan.First.picked)
                }
                if form.plan.first == .picked {
                    DatePicker("Time of the first run", selection: $form.plan.picked, in: Date()...SchedulePlan.latest(Date()))
                        // The one with a stepper cuts the last letter.
                        .datePickerStyle(.field)
                }
            }
            row("Each run may take") {
                Picker("Each run may take", selection: $form.plan.run) {
                    ForEach(form.runs, id: \.self) { Text(ScheduleText.span($0)).tag($0) }
                }
            }
        }
        .labelsHidden()
    }

    private func row(_ name: String, @ViewBuilder _ content: () -> some View) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary).fixedSize().gridColumnAlignment(.trailing).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6, content: content).fixedSize()
        }
    }

    private func number(_ name: String, _ text: Binding<String>) -> some View {
        TextField(name, text: text).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 52)
    }
}

/// What stands at the right about schedules. It keeps what the host gave last while the host is away.
struct SchedulePanelView: View {
    @ObservedObject var hub: AstationHubManager
    @ObservedObject var terminal: AgentTerminalController
    @ObservedObject var panel: SchedulePanel

    init(hub: AstationHubManager, terminal: AgentTerminalController) {
        (self.hub, self.terminal, panel) = (hub, terminal, terminal.schedules)
    }

    private var hostName: String { hub.activityName("host:" + panel.host) }

    private func device(_ id: String) -> String {
        if id == AstationIdentity.shared.id { return "this Mac" }
        let name = hub.accountDeviceName(id)
        return name == id ? "another device" : name
    }

    var body: some View {
        let store = panel.store
        VStack(alignment: .leading, spacing: 0) {
            switch panel.pages.last {
            case .form(let form)?:
                ScheduleFormView(form: form, box: form.box, agent: AgentAuthText.provider(terminal.opened?.kind ?? form.schedule?.agent.provider ?? ""),
                    isOn: store.items(panel.host) != nil, sendInChat: terminal.session == nil ? nil : { terminal.sendInChat(form.box) },
                    cancel: panel.cancel, finished: { terminal.finished(form) })
                    .id(ObjectIdentifier(form))
            case .schedule(let id)?:
                let schedule = store.schedule(id, panel.host)
                PanelHeader(title: "Schedule", hint: schedule.map { ScheduleText.place($0, host: hostName) } ?? "On " + hostName, close: panel.close)
                line
                if let schedule {
                    TimelineView(.everyMinute) { _ in
                        SchedulePage(schedule: schedule, store: store, activity: hub.activity, host: panel.host,
                            actions: terminal.actions(schedule, panel.host), words: ScheduleText(), device: device)
                    }
                    .id(id)
                } else { note("This schedule is gone.") }
            case .waiting?:
                let waiting = store.waiting(panel.host)
                PanelHeader(title: "Schedules", hint: "On " + hostName, close: panel.close)
                line
                if waiting.isEmpty { note("No schedule waits for its agent.") } else {
                    ScrollView {
                        ScheduleCards(schedules: waiting, host: panel.host, terminal: terminal, store: store).padding(.horizontal, 18).padding(.vertical, 14)
                    }
                }
            case nil: EmptyView()
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .sidePanel()
    }

    private var line: some View { Rectangle().fill(Color(WindowLook.line)).frame(height: 1) }

    private func note(_ text: String) -> some View { Text(text).foregroundStyle(.secondary).padding(.horizontal, 18).padding(.vertical, 14) }
}

/// The panel at the right of a host's page. An agent's page makes room for it by itself.
struct BesideSchedules: ViewModifier {
    let hub: AstationHubManager
    let terminal: AgentTerminalController
    @ObservedObject var panel: SchedulePanel
    /// In a narrower window it covers a part of the page.
    @State private var isWide = true

    func body(content: Content) -> some View {
        content.padding(.trailing, panel.isShown && isWide ? ExplainPanel.width : 0)
            .overlay(alignment: .trailing) { if panel.isShown { SchedulePanelView(hub: hub, terminal: terminal) } }
            .onGeometryChange(for: Bool.self) { $0.size.width >= ExplainPanel.width + 380 } action: { isWide = $0 }
    }
}
