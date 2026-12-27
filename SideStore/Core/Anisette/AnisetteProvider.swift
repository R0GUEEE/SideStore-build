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
        if UserDefaults.standard.useOnDeviceAnisette {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            return try await OnDeviceAnisetteManager.shared.fetchAnisetteData()
        } else {
            debugLog("[AnisetteProvider] Fetching anisette via remote server...")
            return try await fetchRemote(handler: handler, recoveryStage: 0)
        }
    }

    /// recoveryStage 0: normal, 1: drop stored adi.pb + cache, 2: rotate device identifier.
    private static func fetchRemote(handler: AnisetteServerHandler? = nil, recoveryStage: Int) async throws -> ALTAnisetteData {
        let serverUrlStrings = await AnisetteServersManager.shared.getActiveServerURLs()
        let servers = serverUrlStrings.compactMap { URL(string: $0) }
        guard !servers.isEmpty else {
            throw AnisetteError.noServersConfigured
        }

        let lastServer = UserDefaults.standard.menuAnisetteURL
        let startIndex = servers.firstIndex(where: { $0.absoluteString == lastServer }) ?? 0

        let provider = SideSign.AnisetteDataManager.shared
        let existingBlob = recoveryStage >= 1 ? nil : AnisetteConfigManager.shared.anisetteAdiBlob.flatMap { Data(base64Encoded: $0) }
        let identifier: UUID
        if recoveryStage >= 2 {
            identifier = await AnisetteConfigManager.shared.regenerateDeviceIdentifier()
        } else {
            identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        }
        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let result: (data: AnisetteData, newAdiBlob: Data?)
        do {
            result = try await provider.fetchAnisetteDataWithFailover(
                servers: UserDefaults.standard.disableAnisetteRotation ? [servers[startIndex]] : servers,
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
        } catch {
            if recoveryStage < 2 {
                if Self.isReprovisionableADIError(error) {
                    debugLog("[AnisetteProvider] ADI rejected the stored adi.pb (\(error)) -> clearing it and retrying with fresh provisioning")
                    AnisetteConfigManager.shared.anisetteAdiBlob = nil
                    provider.clearCache()
                    return try await fetchRemote(handler: handler, recoveryStage: 1)
                }
                if recoveryStage == 1, Self.isPendingSessionADIError(error) {
                    debugLog("[AnisetteProvider] ADI session still pending (\(error)) -> rotating device identifier")
                    return try await fetchRemote(handler: handler, recoveryStage: 2)
                }
            }
            throw error
        }

        if let freshBlob = result.newAdiBlob {
            AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
        }

        return result.data
    }

    /// Remote servers report an unprovisioned/stale adi.pb as -45061 (or -45062/-45001).
    private static func isReprovisionableADIError(_ error: Error) -> Bool {
        let description = "\(error) \(error.localizedDescription)"
        return ["-45061", "-45062", "-45001"].contains { description.contains($0) }
    }

    private static func isPendingSessionADIError(_ error: Error) -> Bool {
        "\(error) \(error.localizedDescription)".contains("-45063")
    }
}
