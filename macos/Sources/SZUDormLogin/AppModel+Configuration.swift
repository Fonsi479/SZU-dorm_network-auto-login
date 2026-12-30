import Foundation
import SZUNETEmbedded
import SZUNetCore

@MainActor
extension AppModel {
    func saveSettings(
        configuration newConfiguration: AppConfiguration,
        providerConfiguration newProviderConfiguration: CampusProductConfiguration,
        dormPassword: String?,
        teachingPassword: String?
    ) async throws {
        guard let embeddedRuntime else {
            throw SZUNetError.configuration(
                "Embedded Runtime 初始化失败；设置未保存。"
            )
        }
        var normalized = newConfiguration
        normalized.user.username = normalized.user.username.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try normalized.validatedForLogin()

        var syncedProviders = newProviderConfiguration
        let previousUsername = configuration.user.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDormLabel = syncedProviders.dorm.accountLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDormLabel.isEmpty || trimmedDormLabel == previousUsername {
            syncedProviders.dorm.accountLabel = normalized.user.username
        } else {
            syncedProviders.dorm.accountLabel = trimmedDormLabel
        }
        syncedProviders.teaching.accountLabel = syncedProviders.teaching.accountLabel
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try CampusProviderSettingsStore.validate(syncedProviders)

        try coordinator.configurationStore.save(normalized)
        configuration = normalized
        await embeddedRuntime.updateLegacyConfiguration(normalized)
        try await embeddedRuntime.updateProviderConfiguration(syncedProviders)
        campusProviderConfiguration = syncedProviders

        if let dormPassword, !dormPassword.isEmpty {
            try await embeddedRuntime.savePassword(dormPassword, provider: .dorm)
            passwordSaved = true
        }
        if let teachingPassword, !teachingPassword.isEmpty {
            try await embeddedRuntime.savePassword(teachingPassword, provider: .teaching)
        }
        logger.info("原生 Swift 配置与 Provider 设置已保存。")
        refreshStatus(allowAutoLogin: false)
    }

    func saveCampusProviderConfiguration(_ newConfiguration: CampusProductConfiguration) throws {
        try CampusProviderSettingsStore.validate(newConfiguration)
        guard let embeddedRuntime else {
            throw SZUNetError.configuration(
                "Embedded Runtime 初始化失败；Provider 设置未保存。"
            )
        }
        let previousConfiguration = campusProviderConfiguration
        campusProviderConfiguration = newConfiguration
        Task { [weak self] in
            do {
                try await embeddedRuntime.updateProviderConfiguration(newConfiguration)
                self?.refreshCampusProduct(allowAutoLogin: false)
            } catch {
                if self?.campusProviderConfiguration == newConfiguration {
                    self?.campusProviderConfiguration = previousConfiguration
                }
                self?.logger.error("Embedded Provider 配置应用失败：\(error.localizedDescription)")
                self?.onResult?(
                    LoginActionResult(
                        outcome: .failed,
                        title: "Provider 设置保存失败",
                        detail: error.localizedDescription,
                        reason: "provider_settings_error"
                    ),
                    true
                )
            }
        }
    }

    func saveConfiguration(_ newConfiguration: AppConfiguration, password: String?) throws {
        var normalized = newConfiguration
        normalized.user.username = normalized.user.username.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try normalized.validatedForLogin()
        try coordinator.configurationStore.save(normalized)
        configuration = normalized
        if let embeddedRuntime {
            Task { [weak self] in
                await embeddedRuntime.updateLegacyConfiguration(normalized)
                if let password, !password.isEmpty {
                    do {
                        try await embeddedRuntime.savePassword(password, provider: .dorm)
                        self?.passwordSaved = true
                    } catch {
                        self?.onResult?(
                            LoginActionResult(
                                outcome: .failed,
                                title: "保存 Provider 密码失败",
                                detail: error.localizedDescription,
                                reason: "provider_credential_error"
                            ),
                            true
                        )
                    }
                }
                self?.refreshStatus(allowAutoLogin: false)
            }
        } else {
            refreshStatus(allowAutoLogin: false)
        }
        logger.info("原生 Swift 配置已保存。")
    }

    func saveUsername(_ username: String) throws {
        let updated = try coordinator.configurationStore.updateUsername(username)
        configuration = updated
        var providers = campusProviderConfiguration
        providers.dorm.accountLabel = username.trimmingCharacters(in: .whitespacesAndNewlines)
        try CampusProviderSettingsStore.validate(providers)
        guard let embeddedRuntime else {
            throw SZUNetError.configuration("Embedded Runtime 初始化失败；账号未应用。")
        }
        campusProviderConfiguration = providers
        Task { [weak self] in
            await embeddedRuntime.updateLegacyConfiguration(updated)
            do {
                try await embeddedRuntime.updateProviderConfiguration(providers)
                self?.refreshStatus(allowAutoLogin: false)
            } catch {
                self?.logger.error("Embedded 账号更新失败：\(error.localizedDescription)")
            }
        }
    }

    func savePassword(_ password: String) throws {
        try saveProviderPassword(password, providerID: .dorm)
    }

    func savePasswordAsync(_ password: String, providerID: CampusProviderID = .dorm) async throws {
        guard !password.isEmpty else {
            throw SZUNetError.configuration("密码不能为空。")
        }
        let settings = campusProviderConfiguration.settings(for: providerID)
        guard !settings.credentialReference.isEmpty else {
            throw SZUNetError.configuration("credential reference 不能为空。")
        }
        guard let embeddedRuntime else {
            throw SZUNetError.configuration(
                "Embedded Runtime 初始化失败；Provider 密码未保存。"
            )
        }
        try await embeddedRuntime.savePassword(password, provider: providerID)
        if providerID == .dorm { passwordSaved = true }
        logger.info("\(providerID.rawValue) Provider 密码已通过 Embedded Runtime 保存。")
    }

    func saveProviderPassword(
        _ password: String,
        providerID: CampusProviderID,
        providerConfiguration: CampusProductConfiguration? = nil
    ) throws {
        guard !password.isEmpty else {
            throw SZUNetError.configuration("密码不能为空。")
        }
        let settings = (providerConfiguration ?? campusProviderConfiguration).settings(
            for: providerID
        )
        guard !settings.credentialReference.isEmpty else {
            throw SZUNetError.configuration("credential reference 不能为空。")
        }
        guard let embeddedRuntime else {
            throw SZUNetError.configuration(
                "Embedded Runtime 初始化失败；Provider 密码未保存。"
            )
        }
        Task { [weak self] in
            do {
                if let providerConfiguration {
                    try await embeddedRuntime.updateProviderConfiguration(providerConfiguration)
                    self?.campusProviderConfiguration = providerConfiguration
                }
                try await embeddedRuntime.savePassword(password, provider: providerID)
                if providerID == .dorm { self?.passwordSaved = true }
                self?.logger.info("\(providerID.rawValue) Provider 密码已通过 Embedded Runtime 保存。")
            } catch {
                self?.onResult?(
                    LoginActionResult(
                        outcome: .failed,
                        title: "保存 Provider 密码失败",
                        detail: error.localizedDescription,
                        reason: "provider_credential_error"
                    ),
                    true
                )
            }
        }
    }

    /// True until the user has entered any campus account.
    var needsAccountSetup: Bool {
        let username = configuration.user.username.trimmingCharacters(in: .whitespacesAndNewlines)
        return (username.isEmpty || username == UserConfiguration.placeholder)
            && campusProviderConfiguration.dorm.accountLabel.isEmpty
            && campusProviderConfiguration.teaching.accountLabel.isEmpty
    }

    func loadConfiguration() {
        do {
            let result = try coordinator.configurationStore.load()
            configuration = result.configuration
            if let migratedFrom = result.migratedFrom {
                logger.info("已把旧版 YAML 配置迁移到原生 config.json：\(migratedFrom.path)")
                DispatchQueue.main.async { [weak self] in
                    self?.onConfigurationMigrated?(migratedFrom)
                }
            }
        } catch {
            statusText = "●  配置需要检查"
            statusTone = .failure
            statusDetail = error.localizedDescription
        }
    }

}
