import Core
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var tunnel: Bool?
    @State private var armResult: String?
    @State private var macResult: String?

    var body: some View {
        @Bindable var model = model
        // Each field stays tied to the provider it was drawn for.
        let provider = model.provider
        let key = Binding(get: { model.key(for: provider) }, set: { model.setKey($0, for: provider) })
        let chosen = Binding(get: { model.model(for: provider) }, set: { model.setModel($0, for: provider) })
        NavigationStack {
            Form {
                Section("Account") {
                    LabeledContent("Signed in as", value: model.user)
                    Button("Sign out", role: .destructive) { dismiss(); model.signOut() }
                        .disabled(model.isWorking || model.sending)
                }

                Section {
                    Picker("Run tasks on", selection: $model.onMac) {
                        Text("This iPhone").tag(false)
                        Text("My Mac").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    if model.onMac {
                        TextField("Mac's Tailscale IP address", text: $model.macAddress)
                            .keyboardType(.URL)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        SecureField("Code from the Mac", text: $model.macCode)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        row("Mac", model.engine == .offline ? "Not connected" : "Connected", ok: model.engine != .offline)
                        Button("Test connection") {
                            macResult = nil
                            Task { macResult = await model.startEngine() ? "Connected." : model.notice }
                        }
                        if let macResult { Text(macResult).font(.footnote).foregroundStyle(.secondary) }
                    }
                } header: {
                    Text("Run tasks on")
                } footer: {
                    if model.onMac {
                        Text("On the Mac, run sh scripts/simulator.sh remote. Tasks run on a simulated iPhone there, so this screen is left alone. It has Apple's apps only, none of your apps, accounts or data. Replies aren't spoken, and banners stop about half a minute after you leave auto-chat.")
                    }
                }
                .disabled(model.isWorking || model.sending)

                Section("Provider") {
                    Picker("Provider", selection: $model.provider) {
                        ForEach(Provider.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Section {
                    // No password content type: iOS would offer to sync the key through iCloud.
                    SecureField(provider.keyPlaceholder, text: key)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        // A new field per provider, so text can't carry from one key to another.
                        .id(model.provider)
                } header: {
                    Text("\(model.provider.title) API key")
                } footer: {
                    Text("From \(model.provider.keySite). Kept in this iPhone's Keychain. What is on screen while a task runs is sent to \(model.provider.recipient).")
                }

                Section {
                    Picker("Model", selection: chosen) {
                        ForEach(model.provider.models) { Text("\($0.title) · \($0.blurb)").tag($0.id) }
                        if !model.provider.models.contains(where: { $0.id == model.model }) {
                            Text("Other").tag(model.model)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                    if model.provider == .openrouter {
                        TextField("Model ID, such as vendor/model", text: chosen)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .id(provider)
                    }
                    Toggle("Think harder (slower)", isOn: $model.thinkHarder)
                } header: {
                    Text("Model")
                } footer: {
                    if model.provider == .openrouter {
                        Text("The model must accept images and use tools. Hosts that train on your data are not used.")
                    }
                }

                Section {
                    Toggle("Live mode", isOn: $model.liveMode)
                } footer: {
                    Text("Talk back and forth, hands free. Say what you want. Talking while a task runs stops it and does what you said instead, and “stop” just ends it. Replies are read out. The microphone stays open while a task is in another app and for a minute after, so what is said nearby can stop or redirect it. Paying and deleting still need a tap.")
                }

                Section {
                    Toggle("Speak replies", isOn: $model.speak)
                    Toggle("Ask before sending", isOn: $model.askBeforeSending)
                } footer: {
                    Text("Paying and deleting always ask. With this off, messages, posts, searches and web links go without asking, so a web page could trick auto-chat into sending out what is on screen. Replies use the voice from Settings ▸ Accessibility.")
                }

                // The rest is about the engine on this iPhone.
                if !model.onMac {
                    Section {
                        row("Engine", model.engine == .offline ? "Off" : "Running", ok: model.engine != .offline)
                        if model.engine == .offline {
                            Button("Start engine") { dismiss(); Task { await model.startEngine() } }
                        } else {
                            Button("Stop engine", role: .destructive) { Task { await model.quitEngine() } }
                        }
                    } header: {
                        Text("Engine")
                    }

                    Section {
                        row("Pairing file", Rearm.hasPairing ? "Added" : "Missing", ok: Rearm.hasPairing)
                        row("Developer image", Rearm.hasImage ? "Added" : "Missing", ok: Rearm.hasImage)
                        row("LocalDevVPN", tunnel == nil ? "Checking" : tunnel! ? "Connected" : "Not connected", ok: tunnel == true)
                        if tunnel == false {
                            Button("Connect LocalDevVPN") { connectVPN() }
                        }
                        Button(model.rearming ? "Re-arming…" : "Re-arm now") {
                            Task { armResult = await model.rearm() ?? "Armed. The engine can start." }
                        }
                        .disabled(model.rearming || !Rearm.isSetUp)
                        if let armResult { Text(armResult).font(.footnote).foregroundStyle(.secondary) }
                    } header: {
                        Text("After a restart")
                    } footer: {
                        Text("A restart removes Apple's developer image. Connect LocalDevVPN, then tap Start. No Mac needed.")
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                while !Task.isCancelled {
                    tunnel = await Rearm.tunnelIsUp()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    private func row(_ title: String, _ value: String, ok: Bool) -> some View {
        LabeledContent(title) {
            Label(value, systemImage: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
        }
    }

    /// Opens LocalDevVPN, which connects and comes back; the App Store if it isn't installed.
    private func connectVPN() {
        UIApplication.shared.open(URL(string: "localdevvpn://enable?scheme=autochat")!) { opened in
            if !opened {
                UIApplication.shared.open(URL(string: "https://apps.apple.com/app/localdevvpn/id6755608044")!)
            }
        }
    }
}
