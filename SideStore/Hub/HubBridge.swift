//
//  HubBridge.swift
//  SideStore (akimbohh "hub" fork)
//
//  Headless entry point used by Andrew's Hub app (LiveContainer fork). SideStore runs inside
//  Hub's LiveProcess extension with no UI; Hub sends JSON commands over XPC (SideStoreSupport)
//  and gets JSON replies + events (log lines, 2FA prompts). Every stage logs "[hub][stage] ...".
//
//  Commands: configure, status, signIn, twoFactor, signOut, importPairing, refresh, install, log
//

import Foundation
import UIKit
import SideSign

@objc(HubBridge)
public final class HubBridge: NSObject, @unchecked Sendable {
    @objc public static let shared = HubBridge()

    /// Set by SideStoreSupport (XPCClient.m): forwards a JSON event string to Hub.
    @objc public var eventSink: ((String) -> Void)?

    private let lock = NSLock()
    private var logLines: [String] = []
    private var pendingCode: CheckedContinuation<TwoFactorResponse, Never>?
    private var lastPhones: [TrustedPhoneNumber] = []
    private var busy: String?

    private static let logURL: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("hub-bridge.log")
    }()

    // MARK: entry point (called from XPCClient.m)

    @objc(handleJSON:args:reply:)
    public func handle(_ command: String, args json: String, reply: @escaping (String) -> Void) {
        let args = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
        Task.detached {
            var out: [String: Any]
            do {
                out = try await self.run(command, args: args)
                if out["ok"] == nil { out["ok"] = true }
            } catch {
                let stage = self.lock.withLock { self.currentStage }
                self.log(stage, "FAILED: \(Self.describe(error))")
                out = ["ok": false, "stage": stage, "error": Self.describe(error)]
            }
            out["log"] = self.lock.withLock { Array(self.logLines.suffix(60)) }
            reply(Self.json(out))
        }
    }

    private var currentStage = "bridge"

    private func run(_ command: String, args: [String: Any]) async throws -> [String: Any] {
        log("bridge", "command \(command)")
        // twoFactor must not wait behind a running signIn
        if command == "twoFactor" { return submitCode(args) }
        if command == "log" { return ["lines": lock.withLock { logLines }] }

        try await prepare(args)
        switch command {
        case "configure": return try await status()
        case "status": return try await status()
        case "signIn": return try await exclusive("signIn") { try await self.signIn(args) }
        case "signOut": return try await exclusive("signOut") { try await self.signOut() }
        case "importPairing": return try await exclusive("pairing") { try await self.importPairing(args) }
        case "refresh": return try await exclusive("refresh") { try await self.refresh() }
        case "install": return try await exclusive("install") { try await self.install(args) }
        default: throw HubError("unknown command \(command)")
        }
    }

    private func exclusive(_ name: String, _ body: () async throws -> [String: Any]) async throws -> [String: Any] {
        try lock.withLock {
            if let b = busy { throw HubError("busy: \(b) is still running") }
            busy = name
        }
        defer { lock.withLock { busy = nil } }
        return try await body()
    }

    // MARK: setup that every command needs

    private var prepared = false

    private func prepare(_ args: [String: Any]) async throws {
        stage("setup")
        UserDefaults.standard.hasCompletedOnboarding = true
        UserDefaults.standard.useOnDeviceAnisette = false
        UserDefaults.standard.menuAnisetteURL = AppConstants.Anisette.Servers.defaultServerURL
        UserDefaults.standard.isVerboseOperationsLoggingEnabled = true

        let ip = (args["deviceIP"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? AppConstants.Connection.defaultRemoteServerIP
        await MainActor.run {
            let c = ConnectionConfig.shared
            if c.useLocalVPN { c.useLocalVPN = false }
            if c.remoteServerIp != ip { c.remoteServerIp = ip }
        }
        if !prepared {
            log("setup", "device IP \(ip) (remote endpoint, no VPN); anisette \(AppConstants.Anisette.Servers.defaultServerURL)")
            try await DatabaseManager.shared.start()
            await MaintenanceManager.shared.performMaintenanceIfNeeded()
            prepared = true
            log("setup", "database ready")
        }
    }

    /// Starts minimuxer against the reflector if a pairing file exists. Logs, never throws.
    private func startDeviceLink() async -> Bool {
        stage("reflector")
        PairingFileManager.shared.migratePairingFilesIfNeeded()
        guard let pf = PairingFileManager.shared.fetchPairingFile() else {
            log("reflector", "no pairing file yet (import it in Hub ▸ Settings ▸ Pairing file)")
            return false
        }
        do {
            log("reflector", "connecting to \(ConnectionConfig.shared.remoteServerIp) with the pairing file…")
            try await AppBootManager.shared.startMinimuxer(pairingFile: pf)
            try await ensureMinimuxerReady()
            log("reflector", "device link OK")
            return true
        } catch {
            log("reflector", "device link FAILED: \(Self.describe(error)) — is Tailscale on and the reflector up?")
            return false
        }
    }

    private func fetchAnisette() async throws {
        stage("anisette")
        _ = try await AnisetteProvider.fetch(handler: nil)
        if let v3 = AnisetteProvider.lastV3Error {
            log("anisette", "v3 didn't work (\(v3)); using the server's v1 identity")
        }
        log("anisette", "OK via \(AnisetteProvider.lastPath)")
    }

    // MARK: status

    private func status() async throws -> [String: Any] {
        var out: [String: Any] = [:]
        out["signedIn"] = AuthManager.shared.isAuthenticated
        out["appleID"] = AuthManager.shared.currentAppleID ?? ""
        out["anisetteURL"] = AppConstants.Anisette.Servers.defaultServerURL
        out["deviceIP"] = ConnectionConfig.shared.remoteServerIp
        out["pairingFile"] = PairingFileManager.shared.hasPairingFile()
        if let cert = CertificateManager.shared.activeCertificate {
            out["certExpiry"] = Self.iso(cert.certificate.x509.expiryDate)
            out["certSerial"] = cert.serialNumber
        }
        let ctx = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let dbInfo: [String: Any] = await ctx.perform {
            var d: [String: Any] = [:]
            if let team = DatabaseManager.shared.activeTeam(in: ctx) {
                d["team"] = team.name
                d["teamID"] = team.identifier
                // free-team App IDs live 7 days; the live ones count toward Apple's 10 per 7 days
                d["appIDsThisWeek"] = team.appIDs.filter { ($0.expirationDate ?? .distantFuture) > Date() }.count
            }
            let apps = InstalledApp.fetchActiveApps(in: ctx)
            d["apps"] = apps.map { app -> [String: Any] in
                ["name": app.name, "bundleID": app.bundleIdentifier, "resignedBundleID": app.resignedBundleIdentifier,
                 "expires": Self.iso(app.expirationDate), "refreshed": Self.iso(app.refreshedDate),
                 "isHub": app.bundleIdentifier == StoreApp.altstoreAppID]
            }
            d["activeApps"] = apps.count
            return d
        }
        out.merge(dbInfo) { a, _ in a }
        out["appIDLimit"] = 10
        out["activeAppsLimit"] = UserDefaults.standard.activeAppsLimit ?? 3
        return out
    }

    // MARK: sign-in (our anisette only) with 2FA through Hub

    private func signIn(_ args: [String: Any]) async throws -> [String: Any] {
        guard let email = args["email"] as? String, let password = args["password"] as? String,
              !email.isEmpty, !password.isEmpty else { throw HubError("email and password are required") }
        _ = await startDeviceLink()   // device registration needs the UDID; sign-in still works without it

        stage("anisette")
        log("anisette", "fetching anisette data from \(AppConstants.Anisette.Servers.defaultServerURL)…")
        try await fetchAnisette()

        stage("apple")
        log("apple", "signing in as \(Self.mask(email))…")
        let handler = HeadlessSignInHandler(email: email, password: password, bridge: self)
        let result = try await AuthManager.shared.signIn(skipResign: true, skipHowTos: true, handler: handler)
        if let err = handler.lastError, result.certificate == nil { throw err }
        stage("certificate")
        log("certificate", result.certificate != nil ? "signing certificate ready" : "no certificate (skipped)")
        log("apple", "signed in; team \(result.team.name) (\(result.team.identifier))")
        return try await status()
    }

    /// Called by the headless handler when Apple asks for a code. Emits an event and waits for Hub.
    fileprivate func askForCode(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        stage("2fa")
        var event: [String: Any] = ["event": "twoFactor"]
        switch request {
        case .selectDeliveryMethod(_, let phones):
            lastPhones = phones
            log("2fa", "Apple wants a code; asking for it on your trusted devices")
            return .requestTrustedDevice
        case .trustedDevice(let error):
            event["kind"] = "trustedDevice"; event["error"] = error ?? ""
        case .sms(let phones, _, let error):
            lastPhones = phones
            event["kind"] = "sms"; event["error"] = error ?? ""
        case .voice(let phones, _, let error):
            lastPhones = phones
            event["kind"] = "voice"; event["error"] = error ?? ""
        }
        event["phones"] = lastPhones.map { ["id": $0.id, "number": $0.number] }
        log("2fa", "waiting for the 6-digit code (\(event["kind"] ?? ""))")
        emit(event)
        let answer: TwoFactorResponse = await withCheckedContinuation { c in
            lock.withLock { pendingCode?.resume(returning: .cancel); pendingCode = c }
        }
        return answer
    }

    private func submitCode(_ args: [String: Any]) -> [String: Any] {
        let code = (args["code"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let response: TwoFactorResponse
        if code == "sms", let phone = (args["phoneID"] as? String) ?? lastPhones.first?.id {
            log("2fa", "text me instead → requesting SMS")
            response = .requestSMS(phoneID: phone)
        } else if code == "cancel" || code.isEmpty {
            log("2fa", "cancelled")
            response = .cancel
        } else {
            log("2fa", "code entered")
            response = .verificationCode(code)
        }
        let c: CheckedContinuation<TwoFactorResponse, Never>? = lock.withLock { let p = pendingCode; pendingCode = nil; return p }
        guard let c else { return ["ok": false, "error": "no sign-in is waiting for a code"] }
        c.resume(returning: response)
        return ["ok": true]
    }

    private func signOut() async throws -> [String: Any] {
        stage("apple")
        await AuthManager.shared.signOut(keepCertificate: false, keepAnisetteData: true, keepAnisetteHeaders: true, keepSideSignHeaders: true)
        log("apple", "signed out")
        return try await status()
    }

    // MARK: pairing

    private func importPairing(_ args: [String: Any]) async throws -> [String: Any] {
        stage("pairing")
        guard let contents = args["contents"] as? String, !contents.isEmpty else { throw HubError("pairing file is empty") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hub-pairing-\(UUID().uuidString).plist")
        try contents.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }
        // hub: Tailscale/reflector path needs RemotePairing (iOS refuses lockdown sessions over a non-IPsec tunnel),
        // so a file with both credential sets is imported as RemotePairing instead of failing as "ambiguous".
        do {
            try PairingFileManager.shared.importPairingFile(from: tmp)
        } catch {
            log("pairing", "file has both RemotePairing and lockdown credentials; using RemotePairing (works over Tailscale)")
            try PairingFileManager.shared.importPairingFile(from: tmp, preferred: .rppairing)
        }
        log("pairing", "protocol: \(PairingFileManager.shared.preferredProtocol.map { "\($0)" } ?? "auto")")
        UserDefaults.standard.isPairingReset = false
        log("pairing", "pairing file imported")
        let linked = await startDeviceLink()
        var s = try await status()
        s["deviceLink"] = linked
        return s
    }

    // MARK: refresh Hub + standalone apps (7-day)

    private func refresh() async throws -> [String: Any] {
        stage("apple")
        guard AuthManager.shared.isAuthenticated else { throw HubError("not signed in to an Apple ID (Hub ▸ Settings ▸ Apple ID)") }
        stage("anisette")
        log("anisette", "checking \(AppConstants.Anisette.Servers.defaultServerURL)…")
        try await fetchAnisette()
        guard await startDeviceLink() else { stage("reflector"); throw HubError("can't reach the phone through the reflector") }

        stage("refresh")
        let ctx = DatabaseManager.shared.persistentContainer.newBackgroundContext()
        let apps = await ctx.perform { InstalledApp.fetchAppsForRefreshingAll(in: ctx) }
        let names = await ctx.perform { apps.map { $0.name } }
        log("refresh", "refreshing \(apps.count) app(s): \(names.joined(separator: ", "))")
        let results: [String: Result<InstalledApp, Error>] = try await withCheckedThrowingContinuation { cont in
            do {
                let op = try AppManager.shared.backgroundRefresh(apps, presentsNotifications: false) { result in
                    cont.resume(with: result)
                }
                op.ignoresServerNotFoundError = false
            } catch {
                cont.resume(throwing: error)
            }
        }
        var failures: [String: String] = [:]
        for (id, r) in results {
            switch r {
            case .success: log("refresh", "\(id): refreshed")
            case .failure(let e):
                let st = Self.stageFor(e)
                failures[id] = "\(st): \(Self.describe(e))"
                log(st, "\(id): FAILED: \(Self.describe(e))")
            }
        }
        var s = try await status()
        s["refreshed"] = results.filter { if case .success = $0.value { return true }; return false }.count
        if !failures.isEmpty {
            s["ok"] = false
            s["failures"] = failures
            s["stage"] = Self.stageFor(results.values.compactMap { if case .failure(let e) = $0 { return e }; return nil }.first)
            s["error"] = failures.values.sorted().joined(separator: "\n")
        }
        return s
    }

    // MARK: standalone install

    private func install(_ args: [String: Any]) async throws -> [String: Any] {
        guard let s = args["url"] as? String, let url = URL(string: s) else { throw HubError("missing url") }
        stage("apple")
        guard AuthManager.shared.isAuthenticated else { throw HubError("not signed in to an Apple ID (Hub ▸ Settings ▸ Apple ID)") }
        stage("anisette")
        try await fetchAnisette()
        guard await startDeviceLink() else { stage("reflector"); throw HubError("can't reach the phone through the reflector") }
        stage("install")
        log("install", "downloading \(url.lastPathComponent), then sign + install as a standalone app…")
        let app: InstalledApp = try await withCheckedThrowingContinuation { cont in
            _ = AppManager.shared.install(.url(url)) { result in cont.resume(with: result) }
        }
        let name = await app.managedObjectContext?.perform { app.name } ?? "app"
        log("install", "\(name) installed")
        var st = try await status()
        st["installed"] = name
        return st
    }

    // MARK: logging + helpers

    private func stage(_ s: String) { lock.withLock { currentStage = s } }

    fileprivate func log(_ stage: String, _ message: String) {
        let line = "\(Self.time()) [hub][\(stage)] \(message)"
        debugLog(line)
        lock.withLock {
            logLines.append(line)
            if logLines.count > 400 { logLines.removeFirst(logLines.count - 400) }
        }
        if let h = try? FileHandle(forWritingTo: Self.logURL) {
            h.seekToEndOfFile(); h.write(Data((line + "\n").utf8)); try? h.close()
        } else {
            try? Data((line + "\n").utf8).write(to: Self.logURL)
        }
        emit(["event": "log", "line": line])
    }

    private func emit(_ event: [String: Any]) { eventSink?(Self.json(event)) }

    static func stageFor(_ error: Error?) -> String {
        guard let error else { return "refresh" }
        let text = "\(error) \(String(reflecting: type(of: error))) \((error as NSError).domain)".lowercased()
        if text.contains("anisette") { return "anisette" }
        if text.contains("minimuxer") || text.contains("pairing") || text.contains("vpn") || text.contains("reachable")
            || text.contains("nodevice") || text.contains("lockdown") || text.contains("afc") { return "reflector" }
        if text.contains("provisioning") || text.contains("profile") || text.contains("appid") || text.contains("app id") { return "profile" }
        if text.contains("certificate") { return "certificate" }
        if text.contains("sign") && !text.contains("signin") && !text.contains("sign in") { return "sign" }
        if text.contains("install") { return "install" }
        if text.contains("auth") || text.contains("apple") || text.contains("session") || text.contains("token") { return "apple" }
        return "refresh"
    }

    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var s = ns.localizedDescription
        if let r = ns.localizedFailureReason, !s.contains(r) { s += " — \(r)" }
        if let r = ns.localizedRecoverySuggestion, !s.contains(r) { s += " (\(r))" }
        return "\(s) [\(ns.domain) \(ns.code)]"
    }

    static func json(_ obj: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }

    static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
    static func time() -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: Date())
    }
    static func mask(_ email: String) -> String {
        guard let at = email.firstIndex(of: "@") else { return "***" }
        return String(email.prefix(2)) + "***" + String(email[at...])
    }
}

struct HubError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

/// SignInHandler with no UI: credentials from Hub, 2FA codes from Hub via events.
private final class HeadlessSignInHandler: SignInHandler, AnisetteServerHandler, @unchecked Sendable {
    let email: String
    let password: String
    weak var bridge: HubBridge?
    private var attempts = 0
    var lastError: Error?

    init(email: String, password: String, bridge: HubBridge) {
        self.email = email; self.password = password; self.bridge = bridge
    }

    func credentials() async throws -> (String, String) {
        attempts += 1
        if attempts > 1 { throw lastError ?? HubError("sign-in failed") }   // the operation loops forever otherwise
        return (email, password)
    }

    func verificationCode(for request: TwoFactorRequest) async throws -> TwoFactorResponse {
        guard let bridge else { return .cancel }
        return await bridge.askForCode(request)
    }

    func accountRepair(url: URL, message: String) async -> AccountRepairDecision {
        bridge?.log("apple", "Apple asked for account repair: \(message) — continuing")
        return .proceed
    }

    func handleSignInResult(_ result: Result<(ALTAccount, ALTAppleAPISession), Error>) async {
        if case .failure(let e) = result {
            lastError = e
            bridge?.log("apple", "sign-in attempt failed: \(HubBridge.describe(e))")
        }
    }

    func resolveTeam(_ teams: [ALTTeam]) async throws -> ALTTeam {
        guard let t = teams.first(where: { $0.type == .free }) ?? teams.first else { throw HubError("this Apple ID has no developer team") }
        bridge?.log("apple", "team: \(t.name) (\(teams.count) available)")
        return t
    }

    func resolveProvisioningError(_ error: Error) async -> ProvisioningErrorDecision {
        bridge?.log("certificate", "provisioning error: \(HubBridge.describe(error))")
        return .cancel
    }

    func resolveDeviceRegistrationErrors(_ error: Error) async -> ProvisioningErrorDecision {
        bridge?.log("apple", "device registration skipped: \(HubBridge.describe(error)) (retried on refresh)")
        return .skip
    }

    func resolveRevocation(certificates: [ALTX509Certificate], teamType: ALTTeamType) async throws -> RevokeDecision {
        bridge?.log("certificate", "revoking \(certificates.count) old certificate(s) so Hub can make a new one")
        return .revokeSelected(certificates)
    }

    func resolveResign(mismatchReason: CodeSignValidationReason, context: StandaloneOperationContext) async throws -> Bool { false }
    func resolvePostAuth() async {}
    func showCertificateSkipAcknowledgment() async {}
    func showDeviceRegistrationSkipAcknowledgment() async {}
    func complete() async {}
    func warnOutdatedAnisetteServer() async throws -> Bool { true }
}
