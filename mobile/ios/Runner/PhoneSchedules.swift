import AstationRemote
import AtemClient
import Foundation

/// One host's schedules, as this phone last read them. They outlive the host's channel: while it is away they stay visible.
@MainActor
final class PhoneSchedules {
  private var list = RemoteSchedules()
  /// The host listed them in this run.
  private(set) var isRead = false

  /// As the phone's pages read them.
  var rows: [[String: Any]] { list.rows.map(\.presentation) }

  /// A run of this session's works now.
  func works(in session: String) -> Bool {
    list.rows.contains { $0.agent.session?.sessionId == session && $0.last?.status == .working }
  }

  func take(_ schedule: ScheduleInfo) { list.take(schedule) }

  /// The host's list on a new channel, which brings each change after it.
  func read(over items: RemoteHostItems) async {
    guard let all = try? await items.schedules() else { return }
    list.read(all)
    isRead = true
  }

  /// Flutter's `schedule`, `saveSchedule` and `actOnSchedule`. `session` is the one a new schedule is for.
  func answer(_ method: String, _ args: [String: Any], over items: RemoteHostItems, session: ([String: Any]) throws -> ScheduleSession) async throws -> [String: Any] {
    let id = args["id"] as? String
    do {
      if method == "schedule", let id {
        let (schedule, detail) = try await items.schedule(id)
        take(schedule)
        return detail.presentation.merging(["schedule": schedule.presentation]) { $1 }
      }
      guard let request = try request(method, id, args, session: session) else { throw RemoteHostReadError.unavailable }
      let schedule = try await items.send(request)
      take(schedule)
      return schedule.presentation
    } catch RemoteHostReadError.refused("forbidden") {
      if let id { list.drop(id) }
      throw RemoteHostReadError.refused("forbidden")
    }
  }

  private func request(_ method: String, _ id: String?, _ args: [String: Any], session: ([String: Any]) throws -> ScheduleSession) throws -> ScheduleRequest? {
    let number = PhoneAgentWorkspace.counter
    if method == "actOnSchedule" {
      guard let id, let rev = number(args["rev"]), let act = Self.acts[args["act"] as? String ?? ""] else { return nil }
      return .act(id, rev: rev, act)
    }
    guard method == "saveSchedule", let text = args["text"] as? String, let run = number(args["run"]) else { return nil }
    var timing: ScheduleTiming?
    if let times = args["timing"] as? [String: Any] {
      guard let every = number(times["every"]), let length = number(times["length"]) else { return nil }
      timing = ScheduleTiming(everyMs: every, lengthMs: length, firstAt: number(times["firstAt"]))
    }
    if let id { return number(args["rev"]).map { .change(id, rev: $0, text: text, run: run, timing: timing) } }
    guard let timing, let target = args["target"] as? [String: Any] else { return nil }
    return .add(try session(target), text: text, run: run, timing: timing)
  }

  private static let acts: [String: ScheduleAct] = ["pause": .pause, "resume": .resume, "renew": .renew, "let_end": .letEnd, "end": .end]
}
