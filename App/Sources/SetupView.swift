import HerdrKit
import SwiftUI

/// Add a machine: authorize this phone's key there, then connect.
struct SetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var user = ""
    @State private var port = "22"
    @State private var confirmingReset = false
    @State private var tryingDemo = false

    var body: some View {
        Form {
            if !model.isDemo {
                Section {
                    Button { tryingDemo = true } label: { Label("Try the demo", systemImage: "play.circle") }
                        .accessibilityIdentifier("try-demo")
                } footer: {
                    Text("No Herdr machine to hand? The demo runs the whole app on made-up agents. Nothing connects, and nothing it shows is real.")
                }
            }

            Section {
                if let line = model.publicKeyLine {
                    Text(line)
                        .font(TerminalFont.font(size: 11))
                        .textSelection(.enabled)
                        .lineLimit(4)
                    ShareLink(item: line) { Label("Share key", systemImage: "square.and.arrow.up") }
                    Button {
                        UIPasteboard.general.string = Discovery.authorizeCommand(line)
                    } label: {
                        Label("Copy command for the Mac", systemImage: "doc.on.doc")
                    }
                } else {
                    Text(model.lastError ?? "Making this phone's key…").foregroundStyle(.secondary)
                }
                Button("Make a new key…", role: .destructive) { confirmingReset = true }
                    .confirmationDialog("Make a new key?", isPresented: $confirmingReset, titleVisibility: .visible) {
                        Button("Make a new key", role: .destructive) { model.resetKey() }
                    } message: {
                        Text("The current key is deleted for good. Every machine needs the new key added before this phone can connect again.")
                    }
            } header: {
                Text("This phone's key")
            } footer: {
                Text("It lives in the Secure Enclave and needs Face ID to use. On the machine, add it to ~/.ssh/authorized_keys; the copied command limits it to running hc connect.")
            }

            Section("Machine") {
                TextField("Host", text: $host, prompt: Text("your-mac.your-tailnet.ts.net"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("User", text: $user, prompt: Text("Your user name on that machine"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Port", text: $port)
                    .keyboardType(.numberPad)
            }

            // One machine by hand is enough: the rest can come through it.
            let live = model.machines.map(\.host).filter { model.links[$0] == .live }
            if !live.isEmpty {
                Section {
                    ForEach(live, id: \.self) { via in
                        NavigationLink {
                            DiscoverView(via: via, showsDone: false)
                        } label: {
                            Label("Add the machines \(Discovery.shortName(via)) knows", systemImage: "point.3.connected.trianglepath.dotted")
                        }
                    }
                } header: {
                    Text("Through a connected machine")
                } footer: {
                    Text("No key to copy: the connected machine puts this phone's key on the others for you.")
                }
            }

            Section {
                Button("Add and connect") {
                    model.add(MachineAddress(host: host.trimmingCharacters(in: .whitespaces),
                                             port: Int(port) ?? 22,
                                             user: user.trimmingCharacters(in: .whitespaces)))
                    dismiss()
                    Task { await model.connectAll() }
                }
                .disabled(host.isEmpty || user.isEmpty)
            }
        }
        .navigationTitle("Add a machine")
        .tryDemoDialog(isPresented: $tryingDemo)
    }
}
