import SwiftUI
import FoolscapCore
import FoolscapUI

/// The page while the vault is shut: a padlock, Touch ID or Face ID, and the passphrase as a fallback.
struct LockedView: View {
    @Environment(\.notebookTheme) private var theme
    @Bindable var section: SecretsSection
    @State private var passphrase = ""
    @State private var showPassphrase = false
    @FocusState private var passphraseFocused: Bool
    /// "Use Face ID from now on", under the passphrase on a device with no key for the vault.
    @State private var setUpDevice = true

    private var pitch: CGFloat { theme.linePitch }
    private var scale: CGFloat { theme.type.body.size / 15 }
    private var unlocking: Bool { section.vault.state == .unlocking }
    private var offersSetUp: Bool { !section.vault.hasDeviceWrap && section.vault.canEnrolDevice }

    var body: some View {
        let hasDevice = section.vault.hasDeviceWrap
        VStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.system(size: 64 * scale, weight: .regular))
                .foregroundStyle(theme.ink.color.opacity(0.45))
                .padding(.bottom, 6)
            Text("Secrets are locked").font(theme.type.heading.font).fontWeight(.bold)
            Text(DeviceAuth.isPhone
                 ? "Nothing on this page can be read until you unlock it. It locks itself again after \(section.lockMinutes) minute\(section.lockMinutes == 1 ? "" : "s") without a tap, when Foolscap goes to the background or the phone locks."
                 : "Nothing on this page can be read until you unlock it. It locks itself again after \(section.lockMinutes) minute\(section.lockMinutes == 1 ? "" : "s") without a keystroke, when the Mac sleeps or the screen locks.")
                .font(theme.type.body.face(13.5 * scale))
                .foregroundStyle(theme.dimInk.color)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 470)
            if case .failed(let why) = section.vault.state {
                Text(why).font(theme.type.body.face(13 * scale)).foregroundStyle(.red).multilineTextAlignment(.center)
            }
            if hasDevice {
                Button { Task { await section.unlockWithDevice() } } label: {
                    Label("Unlock with \(DeviceAuth.biometryName)", systemImage: DeviceAuth.biometrySymbol)
                        .font(theme.type.body.face(13.5, weight: .semibold))
                        .foregroundStyle(theme.accent.color)
                        .padding(.horizontal, 16).padding(.vertical, 7)
                        .background(Capsule().fill(theme.accent.color.opacity(0.16)))
                        .overlay(Capsule().stroke(theme.accent.color.opacity(0.35), lineWidth: 0.6))
                }
                .buttonStyle(.plain)
                .disabled(unlocking)
                // Return asks for Touch ID, except while the passphrase field is up: there it
                // must submit the field, or a typed passphrase fires Touch ID instead.
                .keyboardShortcut(showPassphrase ? nil : .defaultAction)
                if unlocking { ProgressView().controlSize(.small) }
                Button("Use the recovery passphrase") { showPassphrase.toggle(); passphraseFocused = showPassphrase }
                    .buttonStyle(.plain)
                    .font(theme.type.body.face(12 * scale))
                    .foregroundStyle(theme.dimInk.color)
                    .underline()
            }
            if showPassphrase || !hasDevice {
                HStack(spacing: 8) {
                    SecureField("Recovery passphrase", text: $passphrase)
                        .paperField()
                        .font(theme.type.body.face(13 * scale))
                        .frame(maxWidth: 260)
                        .focused($passphraseFocused)
                        .onSubmit(submit)
                    Button("Unlock") { submit() }
                        .buttonStyle(.plain)
                        .font(theme.type.body.face(12.5, weight: .semibold))
                        .foregroundStyle(theme.accent.color)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                        .background(Capsule().fill(theme.accent.color.opacity(0.14)))
                        .disabled(passphrase.isEmpty || unlocking)
                }
                .colorScheme(theme.isDark ? .dark : .light)
                if offersSetUp {
                    // A device with no key for the vault (a phone after the Mac made it, a
                    // second Mac): say plainly that the passphrase is the way in this once, and
                    // set Face ID or Touch ID up in the same step, ticked by default.
                    Button { setUpDevice.toggle() } label: {
                        HStack(spacing: 7) {
                            Image(systemName: setUpDevice ? "checkmark.square.fill" : "square")
                                .foregroundStyle(setUpDevice ? theme.accent.color : theme.dimInk.color)
                            Text("Use \(DeviceAuth.biometryName) from now on")
                        }
                        .font(theme.type.body.face(13 * scale))
                        .foregroundStyle(theme.ink.color)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Text("\(DeviceAuth.biometryName) is not set up for Secrets on this \(DeviceAuth.deviceWord) yet, so the first unlock here needs the vault's recovery passphrase (the one chosen when the vault was made). With the box ticked, every unlock after this one is \(DeviceAuth.biometryName).")
                        .font(theme.type.body.face(12 * scale))
                        .foregroundStyle(theme.dimInk.color)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 470)
                }
            }
            if let error = section.vault.lastError {
                Text(error).font(theme.type.body.face(13 * scale)).foregroundStyle(.red).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, pitch * 4)
    }

    private func submit() {
        let pass = passphrase
        guard !pass.isEmpty else { return }
        passphrase = ""
        let setUp: Bool? = offersSetUp ? setUpDevice : nil
        Task { await section.unlock(passphrase: pass, setUpDevice: setUp) }
    }
}

/// The first run: choose the recovery passphrase, make the vault.
struct SetupView: View {
    @Environment(\.notebookTheme) private var theme
    @Bindable var section: SecretsSection
    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var error: String?
    @FocusState private var passphraseFocused: Bool

    private var pitch: CGFloat { theme.linePitch }
    private var scale: CGFloat { theme.type.body.size / 15 }
    private var ready: Bool { passphrase.count >= 8 && passphrase == confirmation }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Keep passwords, keys and codes here, filed A–Z like an address book.")
                .font(theme.type.body.face(15 * scale)).opacity(0.8)
            Text("The vault is one AES-256 encrypted file inside your notebook folder, so it travels with your backups. Day to day it opens with \(DeviceAuth.biometryName)\(DeviceAuth.isPhone ? "" : " or your login password"). The recovery passphrase you choose now is the other way in, and the first way in on another Mac or phone, which can then set up its own \(DeviceAuth.isPhone ? "Touch ID or Face ID" : "Face ID or Touch ID") as it opens: keep it somewhere safe. Nothing in the vault is indexed or searchable from the other tabs.")
                .font(theme.type.body.face(13.5 * scale))
                .foregroundStyle(theme.dimInk.color)
                .fixedSize(horizontal: false, vertical: true)
            SecureField("Recovery passphrase", text: $passphrase)
                .paperField().frame(maxWidth: 320)
                .focused($passphraseFocused)
            SecureField("The same again", text: $confirmation)
                .paperField().frame(maxWidth: 320)
                .onSubmit { if ready { create() } }
            HStack(spacing: 12) {
                Button { create() } label: {
                    Text("Create vault")
                        .font(theme.type.body.face(13, weight: .semibold))
                        .foregroundStyle(theme.accent.color)
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .background(Capsule().fill(theme.accent.color.opacity(0.16)))
                        .overlay(Capsule().stroke(theme.accent.color.opacity(0.35), lineWidth: 0.5))
                }
                .buttonStyle(.plain)
                .disabled(!ready)
                .opacity(ready ? 1 : 0.5)
                if !passphrase.isEmpty && passphrase.count < 8 {
                    Text("At least 8 characters.").font(theme.type.body.face(12 * scale)).foregroundStyle(theme.dimInk.color)
                } else if !confirmation.isEmpty && passphrase != confirmation {
                    Text("The two do not match yet.").font(theme.type.body.face(12 * scale)).foregroundStyle(theme.dimInk.color)
                }
            }
            if let error {
                Text(error).font(theme.type.body.face(13 * scale)).foregroundStyle(.red)
            }
        }
        .colorScheme(theme.isDark ? .dark : .light)
        .frame(maxWidth: 560, alignment: .leading)
        .padding(.top, pitch)
        .onAppear { DispatchQueue.main.async { passphraseFocused = true } }
    }

    private func create() {
        do {
            try section.createVault(passphrase: passphrase)
            passphrase = ""; confirmation = ""; error = nil
        } catch {
            self.error = "Could not create the vault: \(error.localizedDescription)"
        }
    }
}
