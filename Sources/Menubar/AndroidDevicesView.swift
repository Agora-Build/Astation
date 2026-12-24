import SwiftUI
import AppKit

struct AndroidDevicesView: View {
    @ObservedObject var manager: AndroidDeviceManager
    @State private var showWireless = false
    @State private var showAdvanced = false

    private var locked: Bool { manager.isSharing || manager.isBusy }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Android phones on this Mac").font(.title2).bold()
                    Text("Use phones plugged into this Mac from your development machine.")
                        .foregroundStyle(.secondary)
                }
                sharing
                if let setup = manager.shellSetup { commands(setup) }
                phones
                advanced
            }.padding(20).frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .onAppear {
            manager.startMonitoring()
            // Choosing adb lives in Advanced, so open it when adb is missing.
            if manager.adbPath == nil { showAdvanced = true }
        }
        .sheet(isPresented: $showWireless) { AndroidWirelessView(manager: manager) }
    }

    private var sharing: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(manager.boundAddress.map { "Sharing on \($0)" } ?? "Sharing is off").font(.headline)
                        Text(manager.isSharing ? "Your development machine can use the phones below."
                             : "Choose the network your development machine can reach.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if manager.isBusy { ProgressView().controlSize(.small) }
                    Picker("Network address", selection: $manager.selectedAddressID) {
                        Text("Choose a network").tag("")
                        if !manager.selectedAddressID.isEmpty && manager.selectedAddress == nil {
                            Text("Saved address unavailable").tag(manager.selectedAddressID)
                        }
                        ForEach(manager.addresses) { address in Text(address.label).tag(address.id) }
                    }.labelsHidden().fixedSize().disabled(locked)
                    if manager.isSharing {
                        Button("Stop Sharing") { manager.stopSharing() }.disabled(manager.isBusy)
                    } else {
                        Button("Start Sharing") { manager.startSharing() }
                            .buttonStyle(.borderedProminent)
                            .disabled(manager.isBusy || !manager.isReady)
                    }
                }
                if let error = manager.sharingError { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                Divider()
                Text("Anyone who can reach this address can control every phone and emulator here. Share only on a VPN or network you trust.")
                    .font(.caption).foregroundStyle(.secondary)
            }.padding(8)
        }
    }

    private func commands(_ setup: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("On your development machine").font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    command("1. Point adb at this Mac:", setup)
                    command("2. Check that the phones show up:", "adb devices -l")
                }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func command(_ step: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(step)
            HStack(alignment: .firstTextBaseline) {
                Text(text).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                Spacer()
                Button("Copy") { copy(text) }.controlSize(.small)
            }
        }
    }

    private var phones: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Phones on this Mac").font(.headline)
                Spacer()
                Button("Connect Wireless Phone…") { showWireless = true }
                    .controlSize(.small).disabled(manager.isBusy || !manager.isReady)
            }
            if let error = manager.deviceError {
                HStack(alignment: .firstTextBaseline) {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    Button("Retry") { manager.retry() }.controlSize(.small).disabled(manager.isBusy)
                }
            }
            if manager.devices.isEmpty {
                Text("Connect a phone by USB, turn on USB debugging, and allow it on the phone. Phones already connected wirelessly also show here.")
                    .foregroundStyle(.secondary)
            } else {
                GroupBox {
                    VStack(spacing: 0) {
                        ForEach(manager.devices) { device in
                            if device.id != manager.devices.first?.id { Divider() }
                            row(device)
                        }
                    }.padding(.horizontal, 8)
                }
            }
            Text(manager.isSharing ? "Commands name one phone, but they don’t limit access to the others."
                 : "Start sharing to copy commands.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func row(_ device: AndroidDevice) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(device.model)
                Text(device.line).font(.caption).textSelection(.enabled)
                    .foregroundStyle(device.isAuthorized ? Color.secondary : Color.orange)
            }
            Spacer()
            if device.isAuthorized {
                Button("Copy adb Command") {
                    if let command = manager.deviceCommand(for: device) { copy(command) }
                }.controlSize(.small).disabled(!manager.isSharing)
                Button("Copy scrcpy Command") {
                    if let command = manager.scrcpyCommand(for: device) { copy(command) }
                }.controlSize(.small).disabled(!manager.isSharing || manager.isBusy)
            }
        }.padding(.vertical, 8)
    }

    private var advanced: some View {
        DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
            GroupBox {
                VStack(spacing: 0) {
                    setting("Sharing port", "Used by adb") {
                        TextField("5038", text: $manager.portText).frame(width: 80)
                            .accessibilityLabel("Sharing port").disabled(locked)
                    }
                    Divider()
                    setting("Screen mirroring port", "Used by scrcpy: shared port, then the port on this Mac") {
                        TextField("27183", text: $manager.mirroring.sharedPort).frame(width: 80)
                            .accessibilityLabel("Shared port")
                        Image(systemName: "arrow.right").foregroundStyle(.secondary)
                        TextField("27183", text: $manager.mirroring.localPort).frame(width: 80)
                            .accessibilityLabel("Port on this Mac")
                    }.disabled(locked)
                    Divider()
                    setting("adb", manager.adbPath == nil
                            ? "Not found on this Mac. Install Android SDK Platform-Tools, or choose your adb."
                            : "Found on this Mac. Use matching Platform-Tools on both machines.") {
                        Button("Choose…") { chooseADB() }.controlSize(.small).disabled(locked)
                    }.help([manager.adbPath ?? "", manager.adbVersion].filter { !$0.isEmpty }.joined(separator: "\n"))
                }.padding(.horizontal, 8)
            }.padding(.top, 6)
            if manager.isSharing {
                Text("Stop sharing to change these.").font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.font(.headline)
    }

    private func setting<Control: View>(_ title: String, _ note: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body)
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            control().font(.body)
        }.padding(.vertical, 8)
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func chooseADB() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "Choose adb from your Android SDK platform-tools folder."
        if panel.runModal() == .OK, let url = panel.url { manager.chooseADB(url.path) }
    }
}

private struct AndroidWirelessView: View {
    @ObservedObject var manager: AndroidDeviceManager
    @Environment(\.dismiss) private var dismiss
    @State private var pairFirst = true
    @State private var pairingEndpoint = ""
    @State private var code = ""
    @State private var connectionEndpoint = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect a wireless phone").font(.title2).bold()
            Text("On the phone, open Developer options › Wireless debugging. Android 11 or later.")
            VStack(alignment: .leading, spacing: 4) {
                Text("Address and port on that screen")
                TextField("192.168.1.24:37215", text: $connectionEndpoint)
            }
            Toggle("This Mac hasn’t paired with the phone yet", isOn: $pairFirst)
            if pairFirst {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pairing address and port")
                    TextField("192.168.1.24:41877", text: $pairingEndpoint)
                    Text("Tap “Pair device with pairing code” on the phone.").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Pairing code")
                    SecureField("6 digits", text: $code)
                }
            }
            if let message = manager.wirelessMessage { Text(message).font(.callout).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("Cancel") { code = ""; dismiss() }.disabled(manager.isBusy)
                Button("Connect") {
                    manager.connectWireless(pairingEndpoint: pairingEndpoint, code: code, connectionEndpoint: connectionEndpoint, pairFirst: pairFirst)
                    code = ""
                }.buttonStyle(.borderedProminent).disabled(manager.isBusy)
            }
        }.padding(24).frame(width: 460)
            .disabled(manager.isBusy)
    }
}
