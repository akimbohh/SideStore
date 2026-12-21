//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import SideSign

enum AnisetteProvider {
    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        // hub: only our anisette server (tailnet), never on-device or public servers
        debugLog("[AnisetteProvider] Fetching anisette via \(AppConstants.Anisette.Servers.defaultServerURL)...")
        return try await fetchRemote(handler: handler)
    }

    /// hub: which path produced the last anisette data ("v3", "v3 (re-provisioned)", "v1 fallback"); logged by HubBridge.
    nonisolated(unsafe) static var lastPath = "none"
    /// hub: last v3 error, if the v1 fallback was used.
    nonisolated(unsafe) static var lastV3Error: String?

    /// hub: v3 first (Base64 identifier, see hub/patches), re-provision once on a stale blob, then the server's v1 identity.
    private static func fetchRemote(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        // Blobs made before the Base64 identifier fix were never accepted by our server; drop them once.
        if !UserDefaults.standard.bool(forKey: "hubAnisetteBase64Reset1") {
            AnisetteConfigManager.shared.anisetteAdiBlob = nil
            UserDefaults.standard.set(true, forKey: "hubAnisetteBase64Reset1")
            debugLog("[AnisetteProvider] hub: cleared pre-fix ADI blob")
        }
        lastV3Error = nil
        do {
            let d = try await fetchRemoteV3(handler: handler)
            lastPath = "v3"
            return d
        } catch {
            debugLog("[AnisetteProvider] hub: v3 failed: \(error)")
            lastV3Error = "\(error.localizedDescription)"
        }
        if AnisetteConfigManager.shared.anisetteAdiBlob != nil {
            AnisetteConfigManager.shared.anisetteAdiBlob = nil
            do {
                let d = try await fetchRemoteV3(handler: handler)
                lastPath = "v3 (re-provisioned)"
                lastV3Error = nil
                return d
            } catch {
                debugLog("[AnisetteProvider] hub: v3 after re-provisioning failed: \(error)")
                lastV3Error = "\(error.localizedDescription)"
            }
        }
        let d = try await fetchV1(URL(string: AppConstants.Anisette.Servers.defaultServerURL)!)
        lastPath = "v1 fallback"
        return d
    }

    /// The server's own (v1) machine identity: GET / → all Anisette headers as JSON.
    private static func fetchV1(_ server: URL) async throws -> ALTAnisetteData {
        var req = URLRequest(url: server, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard status == 200, var dict = try JSONSerialization.jsonObject(with: data) as? [String: String] else {
            throw SideSign.AnisetteError.badServerResponse(statusCode: status, payload: String(decoding: data.prefix(300), as: UTF8.self))
        }
        // hub: servers spell some keys differently (anisette-server-rs: "X-MMe-Client-Info"); AnisetteKit looks up exact spellings
        for key in ["X-Mme-Client-Info", "X-Mme-Device-Id", "X-Apple-I-MD-LU", "X-Apple-I-MD-RINFO", "X-Apple-I-MD", "X-Apple-I-MD-M",
                    "X-Apple-I-SRL-NO", "X-Apple-I-Client-Time", "X-Apple-Locale", "X-Apple-I-TimeZone", "User-Agent"] where dict[key] == nil {
            if let match = dict.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame }) { dict[key] = match.value }
        }
        return try SideSign.AnisetteDataManager.validateAndCreateAnisetteData(from: dict)
    }

    private static func fetchRemoteV3(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let servers = [URL(string: AppConstants.Anisette.Servers.defaultServerURL)!]   // hub: no list, no fallback
        let startIndex = 0

        let provider = SideSign.AnisetteDataManager.shared
        let existingBlob = AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
        let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteDataWithFailover(
            servers: servers,
            startIndex: startIndex,
            identifier: identifier,
            existingAdiBlob: existingBlob,
            headers: headers,
            onError: { error in
                if let anisetteError = error as? SideSign.AnisetteError,
                   case .outdatedV1Server(let serverURL, _) = anisetteError {
                    if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                        return true
                    }
                    if let handler = handler {
                        let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                        if shouldContinue {
                            UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                        }
                        return shouldContinue
                    }
                }
                return false
            },
            onSuccess: { successfulServer in
                UserDefaults.standard.menuAnisetteURL = successfulServer.absoluteString
                debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(successfulServer.absoluteString)")
            }
        )

        if let freshBlob = newAdiBlob {
            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
        }

        return anisetteData
    }
}
