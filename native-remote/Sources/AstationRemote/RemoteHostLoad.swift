import AtemClient

extension MachineLoad {
    /// As the phone's pages read it. A number the host doesn't know isn't there.
    public var presentation: [String: Any] {
        var row: [String: Any] = ["cpuLong": cpuLong, "disks": disks.mapValues { Int($0) }]
        row["cpu"] = cpu.map { Int($0) }
        row["memory"] = memory.map { Int($0) }
        return row
    }
}
