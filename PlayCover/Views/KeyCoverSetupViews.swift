//
//  KeyCoverViews.swift
//  PlayCover
//
//  Created by Venti on 31/01/2023.
//

import Foundation
import SwiftUI

private struct KeyCoverDialogShell<Fields: View>: View {
    let titleKey: String
    @Binding var isPresented: Bool
    let isWorking: Bool
    let errorKeys: [(Bool, String)]
    @ViewBuilder let fields: Fields
    let onSubmit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(LocalizedStringKey(titleKey))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            fields
            ForEach(Array(errorKeys.enumerated()), id: \.offset) { _, entry in
                if entry.0 {
                    Text(LocalizedStringKey(entry.1))
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Divider()
            HStack(spacing: 10) {
                if isWorking {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button("button.Cancel") { isPresented = false }
                    .keyboardShortcut(.cancelAction)
                Button("button.OK", action: onSubmit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .disabled(isWorking)
        .interactiveDismissDisabled(isWorking)
        .padding(20)
        .frame(width: 440)
    }
}

private struct KeyCoverKeyModeFields: View {
    @Binding var keyOption: KeyCoverStatus
    @Binding var password: String
    @Binding var confirmation: String
    let passwordStore: KeyCoverPassword
    let onClearErrors: () -> Void

    var body: some View {
        Picker("keycover.setup.encryptionKey", selection: $keyOption) {
            Text("keycover.setup.useGeneratedKey").tag(KeyCoverStatus.selfGeneratedPassword)
            Text("keycover.setup.useUserKey").tag(KeyCoverStatus.userProvidedPassword)
        }
        .pickerStyle(.radioGroup)
        .onChange(of: keyOption) { _, newValue in
            onClearErrors()
            switch newValue {
            case .selfGeneratedPassword:
                password = passwordStore.generateVerySecurePassword()
                confirmation = password
            case .userProvidedPassword:
                password = ""
                confirmation = ""
            case .disabled:
                break
            }
        }

        VStack(alignment: .leading, spacing: 8) {
            SecureField("keycover.masterPassword", text: $password)
                .textFieldStyle(.roundedBorder)
            SecureField("keycover.confirmMasterPassword", text: $confirmation)
                .textFieldStyle(.roundedBorder)
        }
        .disabled(keyOption != .userProvidedPassword)
    }
}

struct KeyCoverInitialSetupView: View {
    @Environment(PlayCoverDependencies.self) var dependencies
    @Binding var isPresented: Bool

    @State private var keyCoverPassword = ""
    @State private var keyCoverPasswordConfirmed = ""
    @State private var isEncrypting = false
    @State private var keyCoverPasswordError = false
    @State private var keyCoverConfirmError = false
    @State private var saveFailedError = false
    @State private var keyOption = KeyCoverStatus.selfGeneratedPassword

    var body: some View {
        KeyCoverDialogShell(
            titleKey: "keycover.setupPrompt.title",
            isPresented: $isPresented,
            isWorking: isEncrypting,
            errorKeys: [
                (keyCoverPasswordError, "keycover.error.blankPassword"),
                (keyCoverConfirmError, "keycover.error.notMatch"),
                (saveFailedError, "keycover.error.saveFailed")
            ]
        ) {
            KeyCoverKeyModeFields(
                keyOption: $keyOption,
                password: $keyCoverPassword,
                confirmation: $keyCoverPasswordConfirmed,
                passwordStore: dependencies.keyCoverPassword
            ) {
                keyCoverPasswordError = false
                keyCoverConfirmError = false
                saveFailedError = false
            }
        } onSubmit: {
            submit()
        }
        .onAppear {
            if keyOption == .selfGeneratedPassword && keyCoverPassword.isEmpty {
                keyCoverPassword = dependencies.keyCoverPassword.generateVerySecurePassword()
                keyCoverPasswordConfirmed = keyCoverPassword
            }
        }
    }

    private func submit() {
        guard !isEncrypting else { return }
        keyCoverPasswordError = false
        keyCoverConfirmError = false
        saveFailedError = false
        if keyCoverPassword.isEmpty { keyCoverPasswordError = true; return }
        if keyCoverPassword != keyCoverPasswordConfirmed { keyCoverConfirmError = true; return }

        isEncrypting = true
        let selectedOption = keyOption
        let newPassword = keyCoverPassword
        let passwordStore = dependencies.keyCoverPassword
        let preferences = dependencies.keyCoverPreferences
        let log = dependencies.log
        Task { @MainActor in
            defer { isEncrypting = false }

            let succeeded = await Task.detached(priority: .userInitiated) {
                passwordStore.setKeyCoverPassword(newPassword, mode: selectedOption)
            }.value
            if succeeded {
                if selectedOption == .userProvidedPassword || selectedOption == .selfGeneratedPassword {
                    preferences.keyCoverEnabled = selectedOption
                }
                dependencies.keyCoverObservable.update()
                isPresented = false
            } else {
                saveFailedError = true
                log.error("Failed to store KeyCover password configuration.")
            }
        }
    }
}

struct KeyCoverUpdatePasswordView: View {
    @Environment(PlayCoverDependencies.self) var dependencies
    @Binding var isPresented: Bool

    @State private var oldKeyCoverPassword = ""
    @State private var keyCoverPassword = ""
    @State private var keyCoverPasswordConfirm = ""
    @State private var isWorking = false
    @State private var oldKeyCoverPasswordError = false
    @State private var keyCoverPasswordError = false
    @State private var keyCoverPasswordConfirmError = false
    @State private var saveFailedError = false
    @State private var keyOption = KeyCoverStatus.userProvidedPassword

    var body: some View {
        KeyCoverDialogShell(
            titleKey: "keycover.changePasswordPrompt.title",
            isPresented: $isPresented,
            isWorking: isWorking,
            errorKeys: [
                (oldKeyCoverPasswordError, "keycover.error.incorrectPassword"),
                (keyCoverPasswordError, "keycover.error.blankPassword"),
                (keyCoverPasswordConfirmError, "keycover.error.notMatch"),
                (saveFailedError, "keycover.error.saveFailed")
            ]
        ) {
            SecureField("keycover.oldMasterPassword", text: $oldKeyCoverPassword)
                .textFieldStyle(.roundedBorder)
                .disabled(dependencies.keyCoverPreferences.keyCoverEnabled == .selfGeneratedPassword)
            KeyCoverKeyModeFields(
                keyOption: $keyOption,
                password: $keyCoverPassword,
                confirmation: $keyCoverPasswordConfirm,
                passwordStore: dependencies.keyCoverPassword
            ) {
                keyCoverPasswordError = false
                keyCoverPasswordConfirmError = false
                saveFailedError = false
            }
        } onSubmit: {
            submit()
        }
        .onAppear {
            if dependencies.keyCoverPreferences.keyCoverEnabled == .selfGeneratedPassword {
                oldKeyCoverPassword = dependencies.keyCover.keyCoverPlainTextKey ?? ""
            }
        }
    }

    private func submit() {
        guard !isWorking else { return }
        oldKeyCoverPasswordError = false
        keyCoverPasswordError = false
        keyCoverPasswordConfirmError = false
        saveFailedError = false

        isWorking = true
        let oldPassword = oldKeyCoverPassword
        let newPassword = keyCoverPassword
        let confirmPassword = keyCoverPasswordConfirm
        let selectedOption = keyOption
        let passwordStore = dependencies.keyCoverPassword
        let preferences = dependencies.keyCoverPreferences
        let log = dependencies.log

        Task { @MainActor in
            defer { isWorking = false }

            let currentMode = preferences.keyCoverEnabled
            let resolvedOld: String?
            if currentMode == .selfGeneratedPassword {
                resolvedOld = await Task.detached(priority: .userInitiated) {
                    oldPassword.isEmpty
                        ? passwordStore.resolveSelfGeneratedPassword(allowLegacyKeychainMigration: true)
                        : oldPassword
                }.value
                let requiresOld = await Task.detached(priority: .userInitiated) {
                    passwordStore.hasLocalRecord() || passwordStore.hasEncryptedChains()
                }.value
                if requiresOld {
                    guard let resolvedOld, !resolvedOld.isEmpty else {
                        oldKeyCoverPasswordError = true
                        return
                    }
                    let validManaged = await Task.detached(priority: .userInitiated) {
                        passwordStore.hasLocalRecord() ? passwordStore.validatePassword(resolvedOld) : true
                    }.value
                    if !validManaged {
                        oldKeyCoverPasswordError = true
                        return
                    }
                }
            } else {
                let validOld = await Task.detached(priority: .userInitiated) {
                    passwordStore.validatePassword(oldPassword)
                }.value
                if !validOld {
                    oldKeyCoverPasswordError = true
                    return
                }
                resolvedOld = oldPassword
            }

            if newPassword.isEmpty { keyCoverPasswordError = true; return }
            if newPassword != confirmPassword { keyCoverPasswordConfirmError = true; return }

            let succeeded = await Task.detached(priority: .userInitiated) {
                passwordStore.setKeyCoverPassword(
                    newPassword,
                    mode: selectedOption,
                    currentPassword: resolvedOld
                )
            }.value
            if succeeded {
                if selectedOption == .userProvidedPassword || selectedOption == .selfGeneratedPassword {
                    preferences.keyCoverEnabled = selectedOption
                }
                dependencies.keyCoverObservable.update()
                isPresented = false
            } else {
                saveFailedError = true
                log.error("Failed to update KeyCover password configuration.")
            }
        }
    }
}

struct KeyCoverRemovalView: View {
    @Environment(PlayCoverDependencies.self) var dependencies
    @Binding var isPresented: Bool

    @State private var keyCoverPassword = ""
    @State private var isWorking = false
    @State private var keyCoverPasswordError = false
    @State private var keyOption = KeyCoverStatus.disabled

    var body: some View {
        KeyCoverDialogShell(
            titleKey: "keycover.removePrompt.title",
            isPresented: $isPresented,
            isWorking: isWorking,
            errorKeys: [(keyCoverPasswordError, "keycover.error.incorrectPassword")]
        ) {
            SecureField("keycover.masterPassword", text: $keyCoverPassword)
                .textFieldStyle(.roundedBorder)
                .disabled(keyOption == .selfGeneratedPassword)
        } onSubmit: {
            submit()
        }
        .onAppear {
            keyOption = dependencies.keyCoverPreferences.keyCoverEnabled
            if keyOption == .selfGeneratedPassword {
                keyCoverPassword = dependencies.keyCover.keyCoverPlainTextKey ?? ""
            }
        }
    }

    private func submit() {
        guard !isWorking else { return }
        keyCoverPasswordError = false
        isWorking = true
        let password = keyCoverPassword
        let currentOption = keyOption
        let passwordStore = dependencies.keyCoverPassword
        Task { @MainActor in
            defer { isWorking = false }

            if currentOption == .selfGeneratedPassword {
                let removed = await Task.detached(priority: .userInitiated) {
                    passwordStore.removeKeyCoverPassword(currentPassword: password.isEmpty ? nil : password)
                }.value
                if removed { isPresented = false } else { keyCoverPasswordError = true }
                return
            }

            let valid = await Task.detached(priority: .userInitiated) {
                passwordStore.validatePassword(password)
            }.value
            guard valid else {
                keyCoverPasswordError = true
                return
            }

            let removed = await Task.detached(priority: .userInitiated) {
                passwordStore.removeKeyCoverPassword(currentPassword: password)
            }.value
            if removed { isPresented = false } else { keyCoverPasswordError = true }
        }
    }
}
