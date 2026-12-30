import AtemClient
import SwiftUI

/// How busy a host is, as its Atem last said it: percentages, nil for one that it couldn't read.
struct HostLoad: Equatable {
    var cpu: Int?
    /// The CPU has been above 90 for five minutes.
    var cpuLong = false
    var memory: Int?
    /// By session, the disk with the session's folder.
    var disks: [String: Int] = [:]

    struct Part: Equatable {
        let name: String
        let percent: Int?
        let isHigh: Bool

        /// "C12", or "C--". 100 is written as 99, so it keeps its two digits.
        var short: String { "\(name.prefix(1))" + (percent.map { String(format: "%02d", min($0, 99)) } ?? "--") }
        var words: String { "\(name) " + (percent.map { "\($0) %" } ?? "--") }
    }

    func parts(session: String) -> [Part] {
        let disk = disks[session]
        return [Part(name: "CPU", percent: cpu, isHigh: cpuLong),
            Part(name: "Memory", percent: memory, isHigh: (memory ?? 0) > 90),
            Part(name: "Disk", percent: disk, isHigh: (disk ?? 0) > 90)]
    }
}

extension HostLoad {
    init(_ load: MachineLoad) {
        self.init(cpu: load.cpu.map { Int($0) }, cpuLong: load.cpuLong, memory: load.memory.map { Int($0) },
            disks: load.disks.mapValues { Int($0) })
    }
}

/// "C12M43D84", with what is high in red.
struct HostLoadView: View {
    let parts: [HostLoad.Part]

    private var words: String { parts.map(\.words).joined(separator: ", ") }

    var body: some View {
        parts.reduce(Text("")) { $0 + Text($1.short).foregroundColor($1.isHigh ? .red : .secondary) }
            .monospacedDigit()
            .fixedSize()
            .help(words)
            .accessibilityLabel(words)
    }
}
