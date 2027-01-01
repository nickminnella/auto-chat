import AVFoundation
import Core
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var macResult: String?
    @AppStorage(Speaking.key) private var voice = ""
    @State private var voices: [Voice] = []
    @State private var sampler = AVSpeechSynthesizer()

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

                // A simulator is on the Mac already, so there is nothing to fill in.
                if !AppModel.simulated {
                    Section {
                        Picker("Run tasks on", selection: $model.onMac) {
                            Text("This iPhone").tag(false)
                            Text("In the background").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    } header: {
                        Text("Run tasks on")
                    } footer: {
                        if model.onMac {
                            Text("Your Mac does the task on a simulated iPhone, so this screen is left alone. It has Apple's apps only, none of your apps, accounts or data.")
                        } else if model.macHasIPhone == false {
                            Text("Your Mac can't operate this iPhone yet. Unlock it, plug it in or pair it once (see the README), and run sh scripts/simulator.sh remote again.")
                        } else {
                            Text("Your Mac operates this iPhone, in your own apps, over Tailscale. No cable is needed once it is paired: keep the iPhone unlocked and on Wi-Fi. Needs iOS 27 or later.")
                        }
                    }
                    .disabled(model.isWorking || model.sending)

                    Section {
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
                            Task { macResult = await model.findEngine() ? "Connected." : model.notice }
                        }
                        if let macResult { Text(macResult).font(.footnote).foregroundStyle(.secondary) }
                    } header: {
                        Text("Your Mac")
                    } footer: {
                        Text("On the Mac, run sh scripts/simulator.sh remote. Banners stop about half a minute after you leave auto-chat.")
                    }
                    .disabled(model.isWorking || model.sending)
                }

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
                    Picker("Voice", selection: $voice) {
                        Text("Best installed").tag("")
                        ForEach(voices, id: \.id) { found in
                            Text(found.name + (found.quality == 3 ? " (Premium)" : found.quality == 2 ? " (Enhanced)" : " (basic)"))
                                .tag(found.id)
                        }
                    }
                    Button("Play a sample") {
                        sampler.stopSpeaking(at: .immediate)
                        sampler.speak(Speaking.utterance("This is how I sound when I read you a reply."))
                    }
                    Toggle("Ask before sending", isOn: $model.askBeforeSending)
                } footer: {
                    Text("Paying and deleting always ask. With this off, messages, posts, searches and web links go without asking, so a web page could trick auto-chat into sending out what is on screen. For a natural voice, download an Enhanced or Premium one in Settings ▸ Accessibility ▸ Read & Speak ▸ Voices.")
                }

            }
            .onAppear { voices = Speaking.voices }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func row(_ title: String, _ value: String, ok: Bool) -> some View {
        LabeledContent(title) {
            Label(value, systemImage: ok ? "checkmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok ? .green : .secondary)
        }
    }
}
