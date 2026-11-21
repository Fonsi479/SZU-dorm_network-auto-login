import AppKit
import SZUNetCore

@MainActor
extension MenuBarController {
    @objc func loginNow() {
        model.loginNow()
    }

    @objc func logout() {
        model.logout()
    }

    @objc func toggleAutoLogin() {
        model.setAutoLoginEnabled(!model.autoLoginEnabled)
    }

    @objc func toggleProbe() {
        model.setNetworkProbeEnabled(!model.networkProbeEnabled)
    }

    @objc func setProbeInterval30() {
        model.setNetworkProbeIntervalSeconds(30)
    }

    @objc func setProbeInterval60() {
        model.setNetworkProbeIntervalSeconds(60)
    }

    @objc func setProbeInterval120() {
        model.setNetworkProbeIntervalSeconds(120)
    }

    @objc func setProbeInterval300() {
        model.setNetworkProbeIntervalSeconds(300)
    }

    @objc func toggleDormProvider() {
        model.setProviderEnabled(.dorm, enabled: !model.campusProviderConfiguration.dorm.enabled)
    }

    @objc func toggleTeachingProvider() {
        model.setProviderEnabled(.teaching, enabled: !model.campusProviderConfiguration.teaching.enabled)
    }

    @objc func toggleLaunchAtLogin() {
        let enable: Bool
        switch model.launchAtLoginState {
        case .enabled: enable = false
        case .disabled, .requiresApproval, .unavailable: enable = true
        }
        model.setLaunchAtLoginEnabled(enable)
    }

    @objc func openSettings() {
        NSApp.setActivationPolicy(.regular)
        settingsWindow.show()
    }

    @objc func changeUsername() {
        let alert = NSAlert()
        alert.messageText = "修改校园网账号"
        alert.informativeText = "密码仍保存在 macOS 钥匙串中。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let field = NSTextField(
            string: model.configuration.user.username == UserConfiguration.placeholder
                ? ""
                : model.configuration.user.username
        )
        field.placeholderString = "学号或校园网账号"
        field.setAccessibilityLabel("校园网账号")
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try model.saveUsername(field.stringValue)
            present(
                result: LoginActionResult(
                    outcome: .unchanged,
                    title: "账号已保存",
                    detail: "配置已更新。"
                ),
                showAlert: false
            )
        } catch {
            showError(title: "修改账号失败", detail: error.localizedDescription)
        }
    }

    @objc func changePassword() {
        promptForPassword(title: "修改校园网密码", providerID: .dorm, retryLoginAfterSave: false)
    }

    func promptForPassword(
        title: String,
        providerID: CampusProviderID = .dorm,
        retryLoginAfterSave: Bool = false
    ) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "密码将直接保存到 macOS 钥匙串，不会写入配置或日志。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "校园网密码"
        field.setAccessibilityLabel("校园网密码")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let password = field.stringValue
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.model.savePasswordAsync(password, providerID: providerID)
                self.present(
                    result: LoginActionResult(
                        outcome: .unchanged,
                        title: "密码已保存",
                        detail: "已写入 macOS 钥匙串。"
                    ),
                    showAlert: false
                )
                if retryLoginAfterSave {
                    self.model.loginNow()
                }
            } catch {
                self.showError(title: "保存密码失败", detail: error.localizedDescription)
            }
        }
    }
}
