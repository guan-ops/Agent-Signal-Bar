import CryptoKit
import Darwin
import Foundation

struct CodexAccountProfile: Codable, Equatable, Identifiable, Sendable {
    enum CredentialKind: String, Codable, Sendable {
        case oauth
        case apiKey
        case unknown
    }

    let id: UUID
    var label: String
    var email: String?
    var accountID: String?
    var credentialKind: CredentialKind
    var planName: String?
    var authFingerprint: String
    var credentialReference: String?
    var authDataBase64: String?
    var managedHomePath: String?
    var createdAt: Date
    var updatedAt: Date
    // Compare OAuth token pairs independently of JSON formatting. No raw secrets go in the index.
    var oauthLoginKey: String? = nil
    var replacedLoginKeys: Set<String>? = nil

    var legacyAuthData: Data? {
        authDataBase64.flatMap { Data(base64Encoded: $0) }
    }

    var displayName: String {
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLabel.isEmpty { return trimmedLabel }
        if let email, !email.isEmpty { return email }
        if let accountID, !accountID.isEmpty {
            return "Codex \(Self.compactAccountID(accountID))"
        }
        return credentialKind == .apiKey ? "OpenAI API Key" : "Codex Account"
    }

    var detailText: String {
        if let email, !email.isEmpty {
            return email
        }
        if let accountID, !accountID.isEmpty {
            return Self.compactAccountID(accountID)
        }
        switch credentialKind {
        case .oauth:
            return "OAuth"
        case .apiKey:
            return "API Key"
        case .unknown:
            return "Unknown"
        }
    }

    static func compactAccountID(_ accountID: String) -> String {
        let trimmed = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 10 else { return trimmed }
        return "\(trimmed.prefix(6))...\(trimmed.suffix(4))"
    }
}

struct CodexCurrentAccount: Equatable, Sendable {
    let email: String?
    let accountID: String?
    let credentialKind: CodexAccountProfile.CredentialKind
    let planName: String?
    let authFingerprint: String
    let authFileURL: URL
    var oauthLoginKey: String? = nil

    var displayName: String {
        if let email, !email.isEmpty { return email }
        if let accountID, !accountID.isEmpty {
            return "Codex \(CodexAccountProfile.compactAccountID(accountID))"
        }
        return credentialKind == .apiKey ? "OpenAI API Key" : "Codex Account"
    }

    var detailText: String {
        let source = authFileURL.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        switch credentialKind {
        case .oauth:
            return "OAuth - \(source)"
        case .apiKey:
            return "API Key - \(source)"
        case .unknown:
            return source
        }
    }
}

struct CodexAccountState: Equatable, Sendable {
    var currentAccount: CodexCurrentAccount?
    var savedAccounts: [CodexAccountProfile]
    var activeSavedAccountID: UUID?
}

enum CodexAccountManagerError: LocalizedError, Equatable {
    case missingAuthFile(String)
    case unreadableAuthFile(String)
    case invalidAuthFile(String)
    case accountNotFound
    case emptyStoredAuth
    case writeFailed(String)
    case missingCodexBinary
    case codexLoginTimedOut(String)
    case codexLoginFailed(Int32, String)
    case codexLoginLaunchFailed(String)
    case missingManagedAuth(String)
    case missingStoredCredential
    case keychainFailure(String)

    var errorDescription: String? {
        switch self {
        case let .missingAuthFile(path):
            return "Codex auth file was not found at \(path)."
        case let .unreadableAuthFile(path):
            return "Codex auth file could not be read at \(path)."
        case let .invalidAuthFile(path):
            return "Invalid or incomplete Codex sign-in at \(path)."
        case .accountNotFound:
            return "Saved Codex account was not found."
        case .emptyStoredAuth:
            return "Saved Codex account has no auth data."
        case let .writeFailed(path):
            return "Could not write Codex auth file at \(path)."
        case .missingCodexBinary:
            return "Could not find the codex command. Install Codex CLI, or run `codex login` in Terminal and then use Save Current."
        case let .codexLoginTimedOut(output):
            let trimmed = Self.trimmedLoginOutput(output)
            if trimmed.isEmpty {
                return "Codex login timed out. If the browser did not open, run `codex login` in Terminal, then use Save Current."
            }
            return """
            Codex login timed out. If the browser did not open, use the login output below, or run `codex login` in Terminal, then use Save Current.

            \(trimmed)
            """
        case let .codexLoginFailed(status, output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "codex login exited with status \(status)."
            }
            return "codex login exited with status \(status): \(trimmed)"
        case let .codexLoginLaunchFailed(message):
            return "Could not start codex login: \(message)"
        case let .missingManagedAuth(path):
            return "Codex login finished, but no auth.json was found at \(path)."
        case .missingStoredCredential:
            return "Saved Codex account credentials were not found in Keychain."
        case let .keychainFailure(message):
            return "Could not access saved Codex account credentials: \(message)"
        }
    }

    private static func trimmedLoginOutput(_ output: String) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = 1200
        guard trimmed.count > limit else { return trimmed }
        let end = trimmed.index(trimmed.startIndex, offsetBy: limit)
        return "\(trimmed[..<end])..."
    }
}

struct CodexAccountLoginResult: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        case success
        case timedOut
        case failed(status: Int32)
        case missingBinary
        case launchFailed(String)
    }

    let outcome: Outcome
    let output: String
}

protocol CodexAccountLoginRunning: Sendable {
    func run(homePath: String, timeout: TimeInterval, environment: [String: String]) async -> CodexAccountLoginResult
}

protocol CodexAccountManaging: AnyObject, Sendable {
    func loadState() throws -> CodexAccountState
    func loadMetadataState() throws -> CodexAccountState
    func saveCurrentAccount(label requestedLabel: String?) throws -> CodexAccountProfile
    func switchToAccount(id: UUID) throws -> CodexAccountProfile
    func authenticateManagedAccount(timeout: TimeInterval) async throws -> CodexAccountProfile
    func removeAccount(id: UUID) throws
    func refreshSavedCurrentAccountIfPossible() throws -> CodexAccountProfile?
}

extension CodexAccountManaging {
    func saveCurrentAccount() throws -> CodexAccountProfile {
        try saveCurrentAccount(label: nil)
    }

    func loadMetadataState() throws -> CodexAccountState {
        try loadState()
    }

    func authenticateManagedAccount() async throws -> CodexAccountProfile {
        try await authenticateManagedAccount(timeout: 120)
    }
}

final class CodexAccountManager: CodexAccountManaging, CodexRefreshedCredentialPersisting, @unchecked Sendable {
    private struct StoreDocument: Codable {
        var version: Int
        var accounts: [CodexAccountProfile]
    }

    private struct ParsedAuthIdentity {
        var email: String?
        var accountID: String?
        var credentialKind: CodexAccountProfile.CredentialKind
        var planName: String?
        var oauthLoginKey: String? = nil

        var suggestedLabel: String {
            if let email, !email.isEmpty { return email }
            if let accountID, !accountID.isEmpty {
                return "Codex \(CodexAccountProfile.compactAccountID(accountID))"
            }
            return credentialKind == .apiKey ? "OpenAI API Key" : "Codex Account"
        }
    }

    private static let currentStoreVersion = 1

    private let environment: [String: String]
    private let fileManager: FileManager
    private let storeURL: URL
    private let managedHomeRootURL: URL
    private let loginRunner: any CodexAccountLoginRunning
    private let credentialStore: any SecretStoring
    private let recoveryKeys: any SecretStoring
    // Only accessed inside CodexActiveAuthFileCoordinator.withLock.
    private var cachedRecoveryKey: SymmetricKey?

    init(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default,
        storeURL: URL? = nil,
        managedHomeRootURL: URL? = nil,
        loginRunner: any CodexAccountLoginRunning = CodexAccountLoginRunner(),
        credentialStore: (any SecretStoring)? = nil,
        allowKeychainInteraction: Bool = true
    ) {
        self.environment = environment
        self.fileManager = fileManager
        let resolvedStoreURL = storeURL ?? Self.defaultStoreURL(fileManager: fileManager)
        self.storeURL = resolvedStoreURL
        self.managedHomeRootURL = managedHomeRootURL ?? Self.defaultManagedHomeRootURL(fileManager: fileManager)
        self.loginRunner = loginRunner
        if storeURL != nil {
            self.recoveryKeys = FileSecretStore(rootURL: resolvedStoreURL.deletingLastPathComponent()
                .appendingPathComponent("fixture-recovery-key"), fileManager: fileManager)
        } else {
            self.recoveryKeys = KeychainSecretStore(service: "com.agentsignallight.codex-recovery",
                                                    allowInteraction: allowKeychainInteraction)
        }
        self.credentialStore = credentialStore ?? Self.defaultCredentialStore(
            explicitStoreURL: storeURL,
            resolvedStoreURL: resolvedStoreURL,
            allowKeychainInteraction: allowKeychainInteraction,
            fileManager: fileManager
        )
    }

    /// Replay only pending rotations that still belong to a saved account.
    /// Never activate a login or touch a Keychain item during an ordinary launch.
    func retryPendingCredentialsAtStartup() {
        CodexActiveAuthFileCoordinator.withLock {
            guard let accounts = try? loadAccountsWithoutCredentialMigration() else { return }
            for account in accounts {
                let fingerprint = account.authFingerprint
                let url = persistedPendingRefreshURL(replacingAuthFingerprint: fingerprint)
                guard fileManager.fileExists(atPath: url.path),
                      let data = try? pendingRefreshedAuthData(replacingAuthFingerprint: fingerprint)
                else { continue }
                // A locked Keychain leaves the encrypted copy for a later attempt.
                try? persistRefreshedAuthData(data, replacingAuthFingerprint: fingerprint)
            }
        }
    }

    func loadState() throws -> CodexAccountState {
        let accounts = try CodexActiveAuthFileCoordinator.withLock { try loadAccounts() }
        let current = try? currentAccount()
        return CodexAccountState(
            currentAccount: current,
            savedAccounts: accounts,
            activeSavedAccountID: current.flatMap { activeAccountID(for: $0, in: accounts) }
        )
    }

    func loadMetadataState() throws -> CodexAccountState {
        let accounts = try loadAccountsWithoutCredentialMigration()
        let current = try? currentAccount()
        return CodexAccountState(
            currentAccount: current,
            savedAccounts: accounts,
            activeSavedAccountID: current.flatMap { activeAccountID(for: $0, in: accounts) }
        )
    }

    func currentAccount() throws -> CodexCurrentAccount {
        let url = authFileURL()
        guard fileManager.fileExists(atPath: url.path) else {
            throw CodexAccountManagerError.missingAuthFile(url.path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CodexAccountManagerError.unreadableAuthFile(url.path)
        }
        let identity = try parseAuthIdentity(data: data, authFileURL: url)
        return CodexCurrentAccount(
            email: identity.email,
            accountID: identity.accountID,
            credentialKind: identity.credentialKind,
            planName: identity.planName,
            authFingerprint: Self.fingerprint(data),
            authFileURL: url,
            oauthLoginKey: identity.oauthLoginKey
        )
    }

    func saveCurrentAccount(label requestedLabel: String? = nil) throws -> CodexAccountProfile {
        try CodexActiveAuthFileCoordinator.withLock {
            try saveCurrentAccountWithoutCoordination(label: requestedLabel)
        }
    }

    private func saveCurrentAccountWithoutCoordination(
        label requestedLabel: String?
    ) throws -> CodexAccountProfile {
        let url = authFileURL()
        guard fileManager.fileExists(atPath: url.path) else {
            throw CodexAccountManagerError.missingAuthFile(url.path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw CodexAccountManagerError.unreadableAuthFile(url.path)
        }
        let identity = try parseAuthIdentity(data: data, authFileURL: url)
        let fingerprint = Self.fingerprint(data)
        let now = Date()
        var accounts = try loadAccounts()
        let requestedLabel = requestedLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (requestedLabel?.isEmpty == false) ? requestedLabel! : identity.suggestedLabel

        if let index = matchingAccountIndex(
            identity: identity,
            fingerprint: fingerprint,
            in: accounts
        ) {
            let existing = accounts[index]
            if let key = identity.oauthLoginKey {
                if existing.replacedLoginKeys?.contains(key) == true && key != existing.oauthLoginKey { return existing }
                if key == existing.oauthLoginKey,
                   try pendingRefreshedAuthData(replacingAuthFingerprint: existing.authFingerprint) != nil {
                    return existing
                }
            }
            let credentialReference = existing.credentialReference ?? Self.credentialReference(for: existing.id)
            accounts[index] = CodexAccountProfile(
                id: existing.id,
                label: (requestedLabel?.isEmpty == false) ? label : existing.displayName,
                email: identity.email,
                accountID: identity.accountID,
                credentialKind: identity.credentialKind,
                planName: identity.planName,
                authFingerprint: fingerprint,
                credentialReference: credentialReference,
                authDataBase64: nil,
                managedHomePath: nil,
                createdAt: existing.createdAt,
                updatedAt: now,
                oauthLoginKey: identity.oauthLoginKey,
                replacedLoginKeys: existing.replacedLoginKeys
            )
            do {
                try storeAuthData(data, reference: credentialReference)
                try storeAccounts(accounts)
                CodexActiveAuthFileCoordinator.clearRefreshedAuthData(
                    replacingAuthFingerprint: existing.authFingerprint
                )
                removePersistedPendingRefresh(
                    replacingAuthFingerprint: existing.authFingerprint
                )
            } catch {
                let originalError = error
                CodexActiveAuthFileCoordinator.rememberRefreshedAuthData(
                    data,
                    replacingAuthFingerprint: existing.authFingerprint
                )
                do {
                    try persistPendingRefresh(
                        data,
                        replacingAuthFingerprint: existing.authFingerprint
                    )
                } catch {
                    throw originalError
                }
            }
            if let managedHomeURL = managedHomeURL(for: existing) {
                try? removeManagedHomeIfSafe(at: managedHomeURL)
            }
            return accounts[index]
        }

        let id = UUID()
        let credentialReference = Self.credentialReference(for: id)
        let account = CodexAccountProfile(
            id: id,
            label: uniqueLabel(label, existingAccounts: accounts),
            email: identity.email,
            accountID: identity.accountID,
            credentialKind: identity.credentialKind,
            planName: identity.planName,
            authFingerprint: fingerprint,
            credentialReference: credentialReference,
            authDataBase64: nil,
            managedHomePath: nil,
            createdAt: now,
            updatedAt: now,
            oauthLoginKey: identity.oauthLoginKey
        )
        try storeAuthData(data, reference: credentialReference)
        accounts.append(account)
        do { try storeAccounts(accounts) }
        catch {
            try deleteStoredAuthData(for: account)
            throw error
        }
        return account
    }

    func switchToAccount(id: UUID) throws -> CodexAccountProfile {
        try CodexActiveAuthFileCoordinator.withLock {
            let stateBeforeSwitch = try loadState()
            if let currentAccount = stateBeforeSwitch.currentAccount,
               stateBeforeSwitch.activeSavedAccountID != id {
                let activeSavedAccount = stateBeforeSwitch.activeSavedAccountID.flatMap { activeID in
                    stateBeforeSwitch.savedAccounts.first { $0.id == activeID }
                }
                let pendingRefreshMatchesCurrent = try activeSavedAccount.flatMap { account in
                    try pendingRefreshedAuthData(
                        replacingAuthFingerprint: account.authFingerprint
                    )
                }.map(Self.fingerprint) == currentAccount.authFingerprint
                if activeSavedAccount == nil
                    || (activeSavedAccount?.authFingerprint != currentAccount.authFingerprint
                        && !pendingRefreshMatchesCurrent) {
                    _ = try saveCurrentAccount()
                }
            }

            let accounts = try loadAccounts()
            guard let account = accounts.first(where: { $0.id == id }) else {
                throw CodexAccountManagerError.accountNotFound
            }
            let credential = try activationCredential(for: account)
            try writeActiveAuthData(credential.data)
            retryPendingCredentialPersistence(credential, for: account)
            return account
        }
    }

    func persistRefreshedAuthData(
        _ data: Data,
        replacingAuthFingerprint authFingerprint: String,
        previousAuthData: Data? = nil
    ) throws {
        try CodexActiveAuthFileCoordinator.withLock {
            let identity = try parseAuthIdentity(data: data, authFileURL: authFileURL())
            var accounts = try loadAccounts()
            let refreshedFingerprint = Self.fingerprint(data)
            let direct = accounts.firstIndex { $0.authFingerprint == authFingerprint }
            let index = try direct ?? accounts.firstIndex { account in
                guard let pendingData = try pendingRefreshedAuthData(
                    replacingAuthFingerprint: account.authFingerprint
                ) else { return false }
                return Self.fingerprint(pendingData) == authFingerprint
            }
            guard let index else {
                CodexActiveAuthFileCoordinator.clearRefreshedAuthData(replacingAuthFingerprint: authFingerprint)
                removePersistedPendingRefresh(replacingAuthFingerprint: authFingerprint)
                return
            }
            let existing = accounts[index]
            try validate(identity, for: existing)
            let pendingStorageFingerprint = existing.authFingerprint
            CodexActiveAuthFileCoordinator.rememberRefreshedAuthData(
                data, replacingAuthFingerprint: pendingStorageFingerprint
            )
            do {
                if pendingStorageFingerprint != authFingerprint {
                    CodexActiveAuthFileCoordinator.clearRefreshedAuthData(
                        replacingAuthFingerprint: authFingerprint
                    )
                    removePersistedPendingRefresh(
                        replacingAuthFingerprint: authFingerprint
                    )
                }
                let credentialReference = existing.credentialReference
                    ?? Self.credentialReference(for: existing.id)
                // The caller already read the previous login. This also covers pre-upgrade
                // indexes without a token-pair key, without reading the Keychain again.
                let previousKey = previousAuthData.flatMap { original -> String? in
                    guard Self.fingerprint(original) == authFingerprint else { return nil }
                    return try? parseAuthIdentity(data: original, authFileURL: authFileURL()).oauthLoginKey
                } ?? existing.oauthLoginKey
                // An external client may restore a login from more than one refresh ago.
                var superseded = existing.replacedLoginKeys ?? []
                if let previousKey { superseded.insert(previousKey) }
                if let key = existing.oauthLoginKey { superseded.insert(key) }
                if let key = identity.oauthLoginKey { superseded.remove(key) }
                let now = Date()
                let updated = CodexAccountProfile(
                    id: existing.id,
                    label: existing.label,
                    email: identity.email ?? existing.email,
                    accountID: identity.accountID ?? existing.accountID,
                    credentialKind: identity.credentialKind,
                    planName: identity.planName ?? existing.planName,
                    authFingerprint: refreshedFingerprint,
                    credentialReference: credentialReference,
                    authDataBase64: nil,
                    managedHomePath: nil,
                    createdAt: existing.createdAt,
                    updatedAt: now,
                    oauthLoginKey: identity.oauthLoginKey,
                    replacedLoginKeys: superseded.isEmpty ? nil : superseded
                )
                try storeAuthData(data, reference: credentialReference)
                accounts[index] = updated
                try storeAccounts(accounts)
                CodexActiveAuthFileCoordinator.clearRefreshedAuthData(
                    replacingAuthFingerprint: pendingStorageFingerprint
                )
                removePersistedPendingRefresh(
                    replacingAuthFingerprint: pendingStorageFingerprint
                )
            } catch {
                let originalError = error
                do {
                    try persistPendingRefresh(
                        data,
                        replacingAuthFingerprint: pendingStorageFingerprint
                    )
                } catch {
                    throw originalError
                }
            }
        }
    }

    func authenticateManagedAccount(timeout: TimeInterval = 120) async throws -> CodexAccountProfile {
        let homeURL = makeManagedHomeURL()
        try fileManager.createDirectory(at: homeURL, withIntermediateDirectories: true)
        defer { try? removeManagedHomeIfSafe(at: homeURL) }
        try? fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: homeURL.path
        )

        let result = await loginRunner.run(
            homePath: homeURL.path,
            timeout: timeout,
            environment: environment
        )
        guard case .success = result.outcome else {
            throw error(from: result)
        }

        let authURL = homeURL.appendingPathComponent("auth.json", isDirectory: false)
        guard fileManager.fileExists(atPath: authURL.path) else {
            throw CodexAccountManagerError.missingManagedAuth(authURL.path)
        }

        let data: Data
        do {
            data = try Data(contentsOf: authURL)
        } catch {
            throw CodexAccountManagerError.unreadableAuthFile(authURL.path)
        }

        let (account, existingManagedHomeToRemove) = try CodexActiveAuthFileCoordinator.withLock {
            let identity = try parseAuthIdentity(data: data, authFileURL: authURL)
            let fingerprint = Self.fingerprint(data)
            let now = Date()
            var accounts = try loadAccounts()
            let label = uniqueLabel(identity.suggestedLabel, existingAccounts: accounts)
            let existingIndex = matchingAccountIndex(
                identity: identity,
                fingerprint: fingerprint,
                in: accounts
            )
            let existing = existingIndex.map { accounts[$0] }
            if let existing, let key = identity.oauthLoginKey,
               existing.replacedLoginKeys?.contains(key) == true && key != existing.oauthLoginKey {
                return (existing, nil as URL?)
            }
            let existingManagedHomeToRemove = existing?.managedHomePath.flatMap(URL.init(fileURLWithPath:))
            let id = existing?.id ?? UUID()
            let credentialReference = existing?.credentialReference ?? Self.credentialReference(for: id)

            let account = CodexAccountProfile(
                id: id,
                label: existing?.displayName ?? label,
                email: identity.email,
                accountID: identity.accountID,
                credentialKind: identity.credentialKind,
                planName: identity.planName,
                authFingerprint: fingerprint,
                credentialReference: credentialReference,
                authDataBase64: nil,
                managedHomePath: nil,
                createdAt: existing?.createdAt ?? now,
                updatedAt: now,
                oauthLoginKey: identity.oauthLoginKey,
                replacedLoginKeys: existing?.replacedLoginKeys
            )
            try storeAuthData(data, reference: credentialReference)

            if let existingIndex {
                accounts[existingIndex] = account
            } else {
                accounts.append(account)
            }
            do { try storeAccounts(accounts) }
            catch {
                if existing == nil { try deleteStoredAuthData(for: account) }
                throw error
            }
            if let existing {
                CodexActiveAuthFileCoordinator.clearRefreshedAuthData(
                    replacingAuthFingerprint: existing.authFingerprint
                )
                removePersistedPendingRefresh(
                    replacingAuthFingerprint: existing.authFingerprint
                )
            }
            return (account, existingManagedHomeToRemove)
        }

        if let existingManagedHomeToRemove {
            try? removeManagedHomeIfSafe(at: existingManagedHomeToRemove)
        }

        return account
    }

    func removeAccount(id: UUID) throws {
        try CodexActiveAuthFileCoordinator.withLock {
            try removeAccountWithoutCoordination(id: id)
        }
    }

    private func removeAccountWithoutCoordination(id: UUID) throws {
        let accounts = try loadAccounts()
        let removedAccounts = accounts.filter { $0.id == id }
        let filtered = accounts.filter { $0.id != id }
        guard filtered.count != accounts.count else { return }

        let current = try? currentAccount()
        let removesActiveAccount = current.flatMap { activeAccountID(for: $0, in: accounts) } == id
        let nextAccount = removesActiveAccount ? filtered.first : nil
        let nextCredential = try nextAccount.map(activationCredential(for:))

        let original = removesActiveAccount ? try Data(contentsOf: authFileURL()) : nil
        if let original, Self.fingerprint(original) != current?.authFingerprint {
            throw CodexAccountManagerError.writeFailed(authFileURL().path)
        }
        try storeAccounts(filtered)
        var changedLogin = false
        do {
            if removesActiveAccount {
                if let nextCredential {
                    try writeActiveAuthData(nextCredential.data)
                } else {
                    try removeActiveAuthData()
                }
                changedLogin = true
            }
            for account in removedAccounts {
                let pending = persistedPendingRefreshURL(replacingAuthFingerprint: account.authFingerprint)
                // The encrypted rotation can be newer than the Keychain copy.
                // Keep it recoverable if deletion is denied and the row returns.
                let backup = fileManager.fileExists(atPath: pending.path) ? try Data(contentsOf: pending) : nil
                if backup != nil { try fileManager.removeItem(at: pending) }
                do {
                    try deleteStoredAuthData(for: account)
                } catch {
                    if let backup {
                        try backup.write(to: pending, options: .atomic)
                        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)
                    }
                    throw error
                }
            }
        } catch {
            try storeAccounts(accounts)
            // Never roll back over a login changed externally during the operation.
            if changedLogin, let original {
                let url = authFileURL()
                let stillOurs = nextCredential.map { (try? Data(contentsOf: url)) == $0.data }
                    ?? !fileManager.fileExists(atPath: url.path)
                if stillOurs { try writeActiveAuthData(original) }
            }
            throw error
        }
        if let nextAccount, let nextCredential {
            retryPendingCredentialPersistence(nextCredential, for: nextAccount)
        }
        for account in removedAccounts {
            CodexActiveAuthFileCoordinator.clearRefreshedAuthData(
                replacingAuthFingerprint: account.authFingerprint
            )
            if let managedHomeURL = managedHomeURL(for: account) {
                try? removeManagedHomeIfSafe(at: managedHomeURL)
            }
        }
    }

    func refreshSavedCurrentAccountIfPossible() throws -> CodexAccountProfile? {
        let state = try loadState()
        guard let activeSavedAccountID = state.activeSavedAccountID,
              let savedAccount = state.savedAccounts.first(where: {
                  $0.id == activeSavedAccountID
              })
        else {
            return nil
        }
        if savedAccount.authFingerprint == state.currentAccount?.authFingerprint {
            return savedAccount
        }
        return try saveCurrentAccount()
    }

    private func validateIndex(_ document: StoreDocument) throws {
        let accounts = document.accounts
        let references = accounts.compactMap(\.credentialReference)
        guard (0...Self.currentStoreVersion).contains(document.version),
              Set(accounts.map(\.id)).count == accounts.count,
              Set(references).count == references.count,
              accounts.allSatisfy({ !$0.authFingerprint.isEmpty })
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func loadAccounts() throws -> [CodexAccountProfile] {
        guard fileManager.fileExists(atPath: storeURL.path) else { return [] }
        let data = try Data(contentsOf: storeURL)
        let document = try JSONDecoder().decode(StoreDocument.self, from: data)
        try validateIndex(document)
        return try migrateAccountsIfNeeded(document.accounts)
    }

    private func loadAccountsWithoutCredentialMigration() throws -> [CodexAccountProfile] {
        guard fileManager.fileExists(atPath: storeURL.path) else { return [] }
        let data = try Data(contentsOf: storeURL)
        let document = try JSONDecoder().decode(StoreDocument.self, from: data)
        try validateIndex(document)
        return document.accounts.sorted { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private func migrateAccountsIfNeeded(_ loadedAccounts: [CodexAccountProfile]) throws -> [CodexAccountProfile] {
        var didMigrate = false
        var accounts: [CodexAccountProfile] = []

        for var account in loadedAccounts {
            let reference = account.credentialReference ?? Self.credentialReference(for: account.id)
            var dataToStore: Data?

            // A credential reference is written only after its secret has been stored.
            // Once present, normal state loading must not touch Keychain: doing so made
            // every account switch prompt once per saved account, several times over.
            if account.credentialReference == nil,
               try keychainAuthData(reference: reference) == nil {
                if let legacyData = account.legacyAuthData, !legacyData.isEmpty {
                    dataToStore = legacyData
                } else if let managedHomeURL = managedHomeURL(for: account) {
                    let authURL = managedHomeURL.appendingPathComponent("auth.json", isDirectory: false)
                    if fileManager.fileExists(atPath: authURL.path),
                       let managedData = try? Data(contentsOf: authURL),
                       !managedData.isEmpty {
                        dataToStore = managedData
                    }
                }
            }

            if let dataToStore {
                try storeAuthData(dataToStore, reference: reference)
                didMigrate = true
            }

            if account.credentialReference != reference
                || account.authDataBase64 != nil
                || account.managedHomePath != nil {
                if let managedHomeURL = managedHomeURL(for: account) {
                    try? removeManagedHomeIfSafe(at: managedHomeURL)
                }
                account.credentialReference = reference
                account.authDataBase64 = nil
                account.managedHomePath = nil
                didMigrate = true
            }

            accounts.append(account)
        }

        if didMigrate {
            try storeAccounts(accounts)
        }
        return accounts
    }

    private struct ActivationCredential {
        let data: Data
        let isPendingRefresh: Bool
    }

    private func activationCredential(for account: CodexAccountProfile) throws -> ActivationCredential {
        let pending = try pendingRefreshedAuthData(replacingAuthFingerprint: account.authFingerprint)
        let data = try pending ?? storedAuthData(for: account)
        let identity = try parseAuthIdentity(data: data, authFileURL: authFileURL())
        try validate(identity, for: account)
        return ActivationCredential(data: data, isPendingRefresh: pending != nil)
    }

    private func validate(_ identity: ParsedAuthIdentity, for account: CodexAccountProfile) throws {
        guard account.credentialKind == .unknown || account.credentialKind == identity.credentialKind,
              account.accountID == nil || normalize(account.accountID) == identity.accountID,
              account.email == nil || identity.email == nil || account.email?.lowercased() == identity.email?.lowercased()
        else { throw CodexAccountManagerError.invalidAuthFile(authFileURL().path) }
    }

    private func retryPendingCredentialPersistence(
        _ credential: ActivationCredential, for account: CodexAccountProfile
    ) {
        guard credential.isPendingRefresh else { return }
        // Activation remains usable while Keychain is unavailable. Only retry
        // after the active auth transaction succeeds, keeping rollback intact.
        try? persistRefreshedAuthData(
            credential.data, replacingAuthFingerprint: account.authFingerprint)
    }

    private func storedAuthData(for account: CodexAccountProfile) throws -> Data {
        if let reference = account.credentialReference,
           let data = try keychainAuthData(reference: reference),
           !data.isEmpty {
            return data
        }
        if let legacyData = account.legacyAuthData, !legacyData.isEmpty {
            return legacyData
        }
        throw CodexAccountManagerError.missingStoredCredential
    }

    private func keychainAuthData(reference: String) throws -> Data? {
        do {
            return try credentialStore.data(for: reference)
        } catch {
            throw CodexAccountManagerError.keychainFailure(error.localizedDescription)
        }
    }

    private func storeAuthData(_ data: Data, reference: String) throws {
        do {
            try credentialStore.set(data, for: reference)
            // Prepare while the Keychain is accessible. A later failure cannot force a plaintext backup.
            _ = try? recoveryKey(create: true)
        } catch {
            throw CodexAccountManagerError.keychainFailure(error.localizedDescription)
        }
    }

    private func deleteStoredAuthData(for account: CodexAccountProfile) throws {
        let reference = account.credentialReference ?? Self.credentialReference(for: account.id)
        do {
            try credentialStore.delete(key: reference)
        } catch {
            throw CodexAccountManagerError.keychainFailure(error.localizedDescription)
        }
    }

    private func storeAccounts(_ accounts: [CodexAccountProfile]) throws {
        let document = StoreDocument(
            version: Self.currentStoreVersion,
            accounts: accounts.sorted { lhs, rhs in
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(document)
        let directory = storeURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: storeURL, options: .atomic)
        try? fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: storeURL.path
        )
    }

    private func activeAccountID(
        for current: CodexCurrentAccount,
        in accounts: [CodexAccountProfile]
    ) -> UUID? {
        let identity = ParsedAuthIdentity(
            email: current.email,
            accountID: current.accountID,
            credentialKind: current.credentialKind,
            planName: current.planName,
            oauthLoginKey: current.oauthLoginKey
        )
        return matchingAccountIndex(
            identity: identity,
            fingerprint: current.authFingerprint,
            in: accounts
        ).map { accounts[$0].id }
    }

    private func matchingAccountIndex(
        identity: ParsedAuthIdentity,
        fingerprint: String,
        in accounts: [CodexAccountProfile]
    ) -> Int? {
        if let exact = accounts.firstIndex(where: { $0.authFingerprint == fingerprint }) { return exact }
        let owner = normalize(identity.email)?.lowercased()
        if let accountID = normalize(identity.accountID) {
            return accounts.firstIndex {
                normalize($0.accountID) == accountID && normalize($0.email)?.lowercased() == owner
                    && $0.credentialKind == identity.credentialKind
            }
        }
        if let email = owner,
           let index = accounts.firstIndex(where: {
               normalize($0.email)?.lowercased() == email
                   && normalize($0.accountID) == nil
                   && $0.credentialKind == identity.credentialKind
           }) {
            return index
        }
        guard owner == nil, let key = identity.oauthLoginKey else { return nil }
        return accounts.firstIndex {
            $0.accountID == nil && $0.email == nil && ($0.oauthLoginKey == key || $0.replacedLoginKeys?.contains(key) == true)
        }
    }

    private func uniqueLabel(
        _ baseLabel: String,
        existingAccounts: [CodexAccountProfile]
    ) -> String {
        let trimmed = baseLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "Codex Account" : trimmed
        let existing = Set(existingAccounts.map { $0.displayName.lowercased() })
        guard existing.contains(base.lowercased()) else { return base }

        var index = 2
        while existing.contains("\(base) \(index)".lowercased()) {
            index += 1
        }
        return "\(base) \(index)"
    }

    private func recoveryKey(create: Bool) throws -> SymmetricKey {
        if let cachedRecoveryKey { return cachedRecoveryKey }
        let name = "pending-auth-v1"
        let key: SymmetricKey
        if let bytes = try recoveryKeys.data(for: name) {
            guard bytes.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
            key = SymmetricKey(data: bytes)
        } else {
            guard create else { throw CodexAccountManagerError.missingStoredCredential }
            key = SymmetricKey(size: .bits256)
            try recoveryKeys.set(key.withUnsafeBytes { Data($0) }, for: name)
        }
        cachedRecoveryKey = key
        return key
    }

    private func pendingRefreshedAuthData(
        replacingAuthFingerprint authFingerprint: String
    ) throws -> Data? {
        if let data = CodexActiveAuthFileCoordinator.refreshedAuthData(replacingAuthFingerprint: authFingerprint) {
            _ = try parseAuthIdentity(data: data, authFileURL: authFileURL())
            return data
        }
        let url = persistedPendingRefreshURL(replacingAuthFingerprint: authFingerprint)
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let bytes = try Data(contentsOf: url)
        let data: Data
        if bytes.starts(with: Self.recoveryHeader) {
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(Self.recoveryHeader.count))
            data = try AES.GCM.open(box, using: recoveryKey(create: false), authenticating: Data(authFingerprint.utf8))
        } else {
            // Migrate a legacy owner-only JSON file on its first authenticated read.
            _ = try parseAuthIdentity(data: bytes, authFileURL: url)
            try persistPendingRefresh(bytes, replacingAuthFingerprint: authFingerprint)
            data = bytes
        }
        _ = try parseAuthIdentity(data: data, authFileURL: url)
        return data
    }

    private static let recoveryHeader = Data("ASB-RECOVERY-1\n".utf8)

    private func persistPendingRefresh(
        _ data: Data,
        replacingAuthFingerprint authFingerprint: String
    ) throws {
        _ = try parseAuthIdentity(data: data, authFileURL: authFileURL())
        let box = try AES.GCM.seal(data, using: recoveryKey(create: true), authenticating: Data(authFingerprint.utf8))
        guard let sealed = box.combined else { throw CocoaError(.fileWriteUnknown) }
        let url = persistedPendingRefreshURL(
            replacingAuthFingerprint: authFingerprint
        )
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: directory.path
        )
        try (Self.recoveryHeader + sealed).write(to: url, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: url.path
        )
    }

    private func removePersistedPendingRefresh(
        replacingAuthFingerprint authFingerprint: String
    ) {
        try? fileManager.removeItem(at: persistedPendingRefreshURL(
            replacingAuthFingerprint: authFingerprint
        ))
    }

    private func persistedPendingRefreshURL(
        replacingAuthFingerprint authFingerprint: String
    ) -> URL {
        let fileName = Self.fingerprint(Data(authFingerprint.utf8))
        return storeURL.deletingLastPathComponent()
            .appendingPathComponent("PendingCodexCredentialRefreshes", isDirectory: true)
            .appendingPathComponent("\(fileName).json", isDirectory: false)
    }

    private func writeActiveAuthData(_ data: Data) throws {
        try CodexActiveAuthFileCoordinator.withLock {
            let url = authFileURL()
            let directory = url.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let stagedURL = directory.appendingPathComponent(
                "auth.json.agent-signal-staged-\(UUID().uuidString)",
                isDirectory: false
            )

            do {
                try data.write(to: stagedURL)
                try fileManager.setAttributes(
                    [.posixPermissions: NSNumber(value: Int16(0o600))],
                    ofItemAtPath: stagedURL.path
                )
                let result = stagedURL.path.withCString { sourcePath in
                    url.path.withCString { destinationPath in
                        rename(sourcePath, destinationPath)
                    }
                }
                guard result == 0 else {
                    throw CodexAccountManagerError.writeFailed(url.path)
                }
            } catch let error as CodexAccountManagerError {
                try? fileManager.removeItem(at: stagedURL)
                throw error
            } catch {
                try? fileManager.removeItem(at: stagedURL)
                throw CodexAccountManagerError.writeFailed(url.path)
            }
        }
    }

    private func removeActiveAuthData() throws {
        try CodexActiveAuthFileCoordinator.withLock {
            let url = authFileURL()
            guard fileManager.fileExists(atPath: url.path) else { return }
            do {
                try fileManager.removeItem(at: url)
            } catch {
                throw CodexAccountManagerError.writeFailed(url.path)
            }
        }
    }

    private func makeManagedHomeURL() -> URL {
        managedHomeRootURL
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func managedHomeURL(for account: CodexAccountProfile) -> URL? {
        guard let managedHomePath = account.managedHomePath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !managedHomePath.isEmpty
        else {
            return nil
        }
        return URL(fileURLWithPath: (managedHomePath as NSString).expandingTildeInPath, isDirectory: true)
    }

    private func removeManagedHomeIfSafe(at url: URL) throws {
        let standardizedRoot = managedHomeRootURL.standardizedFileURL.path
        let standardizedPath = url.standardizedFileURL.path
        let rootPrefix = standardizedRoot.hasSuffix("/") ? standardizedRoot : "\(standardizedRoot)/"
        guard standardizedPath.hasPrefix(rootPrefix),
              standardizedPath != standardizedRoot
        else {
            return
        }
        if fileManager.fileExists(atPath: standardizedPath) {
            try fileManager.removeItem(at: url)
        }
    }

    private func error(from result: CodexAccountLoginResult) -> CodexAccountManagerError {
        switch result.outcome {
        case .success:
            return .missingManagedAuth(makeManagedHomeURL().appendingPathComponent("auth.json").path)
        case .timedOut:
            return .codexLoginTimedOut(result.output)
        case let .failed(status):
            return .codexLoginFailed(status, result.output)
        case .missingBinary:
            return .missingCodexBinary
        case let .launchFailed(message):
            return .codexLoginLaunchFailed(message)
        }
    }

    private func authFileURL() -> URL {
        if let codexHome = environment["CODEX_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !codexHome.isEmpty {
            return URL(fileURLWithPath: (codexHome as NSString).expandingTildeInPath)
                .appendingPathComponent("auth.json", isDirectory: false)
        }

        return fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("auth.json", isDirectory: false)
    }

    private func parseAuthIdentity(data: Data, authFileURL: URL) throws -> ParsedAuthIdentity {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CodexAccountManagerError.invalidAuthFile(authFileURL.path)
        }

        if let apiKey = json["OPENAI_API_KEY"] as? String,
           !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ParsedAuthIdentity(
                email: nil,
                accountID: nil,
                credentialKind: .apiKey,
                planName: nil
            )
        }

        let tokens = json["tokens"] as? [String: Any] ?? [:]
        let idToken = stringValue(in: tokens, keys: ["id_token", "idToken"])
        let payload = idToken.flatMap(Self.jwtPayload)
        let authPayload = payload?["https://api.openai.com/auth"] as? [String: Any]
        let email = firstString([
            payload?["email"],
            payload?["preferred_username"],
            authPayload?["email"]
        ])
        let accountID = Self.oauthAccountID(json: json, tokens: tokens, payload: payload)
        let planName = firstString([
            authPayload?["plan"],
            authPayload?["plan_name"],
            authPayload?["plan_type"],
            authPayload?["chatgpt_plan"],
            authPayload?["chatgpt_plan_name"],
            authPayload?["chatgpt_plan_type"],
            payload?["plan"],
            payload?["plan_name"],
            payload?["plan_type"],
            payload?["chatgpt_plan"],
            payload?["chatgpt_plan_name"],
            payload?["chatgpt_plan_type"],
            json["plan"],
            json["plan_name"],
            json["plan_type"]
        ])

        guard let access = stringValue(in: tokens, keys: ["access_token", "accessToken"]) else {
            throw CodexAccountManagerError.invalidAuthFile(authFileURL.path)
        }
        let refresh = stringValue(in: tokens, keys: ["refresh_token", "refreshToken"]) ?? ""
        return ParsedAuthIdentity(
            email: normalize(email),
            accountID: normalize(accountID),
            credentialKind: .oauth,
            planName: normalize(planName),
            oauthLoginKey: Self.fingerprint(try JSONEncoder().encode([access, refresh]))
        )
    }

    static func oauthAccountID(json: [String: Any], tokens: [String: Any], payload: [String: Any]?) -> String? {
        let auth = payload?["https://api.openai.com/auth"] as? [String: Any]
        for field in [tokens["account_id"], tokens["accountId"], json["account_id"], json["accountId"],
                      auth?["chatgpt_account_id"], payload?["chatgpt_account_id"]] {
            if let value = (field as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty { return value }
        }
        return nil
    }

    private func stringValue(in dictionary: [String: Any], keys: [String]) -> String? {
        firstString(keys.map { dictionary[$0] })
    }

    private func firstString(_ values: [Any?]) -> String? {
        for value in values {
            if let string = value as? String,
               let normalized = normalize(string) {
                return normalized
            }
        }
        return nil
    }

    private func normalize(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty
        else {
            return nil
        }
        return trimmed
    }

    static func jwtPayload(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let padding = payload.count % 4
        if padding > 0 {
            payload += String(repeating: "=", count: 4 - padding)
        }
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return json
    }

    private static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private static func credentialReference(for id: UUID) -> String {
        "codex-account.\(id.uuidString)"
    }

    private static func defaultCredentialStore(
        explicitStoreURL: URL?,
        resolvedStoreURL: URL,
        allowKeychainInteraction: Bool,
        fileManager: FileManager
    ) -> any SecretStoring {
        if explicitStoreURL != nil {
            return FileSecretStore(
                rootURL: resolvedStoreURL
                    .deletingLastPathComponent()
                    .appendingPathComponent("codex-account-credentials", isDirectory: true),
                fileManager: fileManager
            )
        }
        return KeychainSecretStore(service: "com.agentsignallight.codex-accounts", allowInteraction: allowKeychainInteraction)
    }

    private static func defaultStoreURL(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("AgentSignalLight", isDirectory: true)
            .appendingPathComponent("codex-accounts.json", isDirectory: false)
    }

    private static func defaultManagedHomeRootURL(fileManager: FileManager) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("AgentSignalLight", isDirectory: true)
            .appendingPathComponent("managed-codex-homes", isDirectory: true)
    }
}

struct CodexAccountLoginRunner: CodexAccountLoginRunning {
    func run(
        homePath: String,
        timeout: TimeInterval,
        environment: [String: String]
    ) async -> CodexAccountLoginResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runSynchronously(
                    homePath: homePath,
                    timeout: timeout,
                    environment: environment
                ))
            }
        }
    }

    private static func runSynchronously(
        homePath: String,
        timeout: TimeInterval,
        environment: [String: String]
    ) -> CodexAccountLoginResult {
        var scopedEnvironment = environment
        scopedEnvironment["CODEX_HOME"] = homePath
        scopedEnvironment = CodexExecutableResolver.effectiveEnvironment(from: scopedEnvironment)

        guard let executable = CodexExecutableResolver.resolve(
            environment: scopedEnvironment,
            includeLoginShellLookup: true
        ) else {
            return CodexAccountLoginResult(outcome: .missingBinary, output: "")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [executable, "login"]
        process.environment = scopedEnvironment

        let stdoutURL = temporaryCaptureURL(suffix: "out")
        let stderrURL = temporaryCaptureURL(suffix: "err")
        do {
            try Data().write(to: stdoutURL)
            try Data().write(to: stderrURL)
            let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
            let stderrHandle = try FileHandle(forWritingTo: stderrURL)
            defer {
                try? stdoutHandle.close()
                try? stderrHandle.close()
                try? FileManager.default.removeItem(at: stdoutURL)
                try? FileManager.default.removeItem(at: stderrURL)
            }
            process.standardOutput = stdoutHandle
            process.standardError = stderrHandle

            do {
                try process.run()
            } catch {
                return CodexAccountLoginResult(
                    outcome: .launchFailed(error.localizedDescription),
                    output: ""
                )
            }

            let timedOut = waitForProcess(
                process,
                timeout: timeout,
                stdoutURL: stdoutURL,
                stderrURL: stderrURL
            )
            let output = combinedOutput(stdoutURL: stdoutURL, stderrURL: stderrURL)
            if timedOut {
                return CodexAccountLoginResult(outcome: .timedOut, output: output)
            }
            if process.terminationStatus == 0 {
                return CodexAccountLoginResult(outcome: .success, output: output)
            }
            return CodexAccountLoginResult(
                outcome: .failed(status: process.terminationStatus),
                output: output
            )
        } catch {
            return CodexAccountLoginResult(
                outcome: .launchFailed(error.localizedDescription),
                output: ""
            )
        }
    }

    private static func waitForProcess(
        _ process: Process,
        timeout: TimeInterval,
        stdoutURL: URL,
        stderrURL: URL
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        var nextOutputScan = Date()
        var didOpenAuthenticationURL = false
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            let now = Date()
            if !didOpenAuthenticationURL, now >= nextOutputScan {
                let output = combinedOutput(stdoutURL: stdoutURL, stderrURL: stderrURL)
                if let url = authenticationURL(in: output) {
                    openAuthenticationURL(url)
                    didOpenAuthenticationURL = true
                }
                nextOutputScan = now.addingTimeInterval(0.25)
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if !didOpenAuthenticationURL {
            let output = combinedOutput(stdoutURL: stdoutURL, stderrURL: stderrURL)
            if let url = authenticationURL(in: output) {
                openAuthenticationURL(url)
            }
        }
        guard process.isRunning else { return false }
        BoundedProcessTermination.terminate(process)
        return true
    }

    static func authenticationURL(in output: String) -> URL? {
        let pattern = #"https://auth\.openai\.com/[^\s"'<>)]+"#
        guard let range = output.range(of: pattern, options: .regularExpression) else {
            return nil
        }
        let rawURL = String(output[range])
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:"))
        return URL(string: rawURL)
    }

    private static func openAuthenticationURL(_ url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = [url.absoluteString]
        try? process.run()
    }

    private static func combinedOutput(stdoutURL: URL, stderrURL: URL) -> String {
        let stdout = String(
            data: (try? Data(contentsOf: stdoutURL)) ?? Data(),
            encoding: .utf8
        ) ?? ""
        let stderr = String(
            data: (try? Data(contentsOf: stderrURL)) ?? Data(),
            encoding: .utf8
        ) ?? ""
        return [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func temporaryCaptureURL(suffix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-signal-codex-login-\(UUID().uuidString).\(suffix)")
    }

}
