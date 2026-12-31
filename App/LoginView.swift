import Core
import SwiftUI

/// What auto-chat shows until someone has signed in.
struct LoginView: View {
    @Environment(AppModel.self) private var model
    @State private var username = ""
    @State private var password = ""
    @State private var creating = false
    @State private var working = false
    @State private var problem: String?
    @FocusState private var field: Field?

    private enum Field { case username, password }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Image("Logo")
                    .resizable()
                    .frame(width: 104, height: 104)
                    .clipShape(RoundedRectangle(cornerRadius: 23, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 12, y: 6)
                    .accessibilityLabel("auto-chat icon")
                Text("auto-chat").font(.largeTitle.bold())
                Text(creating ? "Create your account" : "Sign in to continue")
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)

                TextField("Username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .focused($field, equals: .username)
                    .onSubmit { field = .password }
                    .modifier(Boxed())
                SecureField("Password", text: $password)
                    // Not .newPassword: iOS would cover the box with a suggestion that can swallow typing.
                    .textContentType(.password)
                    .submitLabel(.go)
                    .focused($field, equals: .password)
                    .onSubmit(enter)
                    .modifier(Boxed())

                if let shown = model.signInIsSetUp ? problem : Account.Problem.notSetUp.message {
                    Text(shown)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                }

                Button(action: enter) {
                    Group {
                        if working { ProgressView() } else { Text(creating ? "Create account" : "Sign in").bold() }
                    }
                    .frame(maxWidth: .infinity, minHeight: 28)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(username.isEmpty || password.isEmpty || working || !model.signInIsSetUp)

                Button(creating ? "I already have an account" : "Create an account") {
                    creating.toggle()
                    problem = nil
                }
                .font(.subheadline)
                .disabled(working)
            }
            .padding(.horizontal, 28)
            .padding(.top, 48)
            .frame(maxWidth: 420)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(.systemGroupedBackground))
    }

    private func enter() {
        guard !username.isEmpty, !password.isEmpty, !working else { return }
        working = true
        problem = nil
        Task {
            problem = await model.signIn(username, password, creating: creating)
            working = false
        }
    }

    private struct Boxed: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(14)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
