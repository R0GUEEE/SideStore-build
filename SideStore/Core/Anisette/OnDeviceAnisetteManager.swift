//
//  OnDeviceAnisetteManager.swift
//  SideStore
//
//  Created by Magesh K on 18/08/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import AnisetteKit
import SideSign

public actor OnDeviceAnisetteManager {
    public static let shared = OnDeviceAnisetteManager()

    private let provider: AnisetteDataManager

    private init() {
        let baseDir: URL?
        if let sharedDir = FileManager.default.altstoreSharedDirectory {
            baseDir = sharedDir.appendingPathComponent(AppConstants.Anisette.hiddenBaseDirectoryName, isDirectory: true)
        } else {
            baseDir = FileManager.default.applicationSupportDirectory
                .appendingPathComponent(AppConstants.Anisette.appSupportSubdirectory, isDirectory: true)
                .appendingPathComponent(AppConstants.Anisette.hiddenBaseDirectoryName, isDirectory: true)
        }
        self.provider = AnisetteDataManager(baseDirectory: baseDir)
    }

    public nonisolated var baseAnisetteDirectory: URL? {
        provider.baseAnisetteDirectory
    }

    public nonisolated var librariesDirectory: URL? {
        provider.libsDir
    }

    public nonisolated var provisioningDirectory: URL? {
        provider.provisioningDir
    }

    public func isReady() async -> Bool {
        provider.isReady()
    }

    public func fetchAnisetteData() async throws -> ALTAnisetteData {
        try await fetchAnisetteData(recoveryStage: 0)
    }

    /// recoveryStage 0: normal, 1: drop stale adi.pb + local provisioning state,
    /// 2: rotate the anisette device identifier to abandon a stuck ADI session.
    private func fetchAnisetteData(recoveryStage: Int) async throws -> ALTAnisetteData {
        debugLog("[OnDeviceAnisetteManager] [Fetch] Fetching on-device Anisette headers (stage \(recoveryStage))...")

        let identifierUUID: UUID
        if recoveryStage >= 2 {
            identifierUUID = await AnisetteConfigManager.shared.regenerateDeviceIdentifier()
            clearStoredProvisioning()
        } else {
            identifierUUID = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
        }

        var existingAdiPbData: Data? = nil
        if recoveryStage >= 1 {
            debugLog("[OnDeviceAnisetteManager] [Fetch] Re-provisioning with fresh ADI state")
        } else if let base64Blob = AnisetteConfigManager.shared.anisetteAdiBlob,
                  let decoded = Data(base64Encoded: base64Blob, options: .ignoreUnknownCharacters),
                  !decoded.isEmpty {
            existingAdiPbData = decoded
            debugLog("[OnDeviceAnisetteManager] [Fetch] Reusing existing adi.pb from Keychain (\(decoded.count) bytes)")
        } else {
            debugLog("[OnDeviceAnisetteManager] [Fetch] No existing adi.pb in Keychain -> local in-memory provisioning will be performed")
        }

        let headers = await AnisetteConfigManager.shared.makeRequestHeaders()

        let sourceURLString = UserDefaults.standard.menuAnisetteList.isEmpty ? AnisetteServersManager.defaultSource : UserDefaults.standard.menuAnisetteList
        let sourceURL = URL(string: sourceURLString) ?? AppConstants.Anisette.defaultODAMetadataURL
        let fallbackURL = AppConstants.Anisette.defaultODAMetadataURL

        let mode = AnisetteMode.remoteODA(sourceURL: sourceURL, fallbackURL: fallbackURL)

        do {
            let (anisetteData, newAdiPb) = try await provider.fetchAnisetteData(
                mode: mode,
                identifier: identifierUUID,
                existingAdiBlob: existingAdiPbData,
                headers: headers
            )

            if let freshBlob = newAdiPb {
                AnisetteConfigManager.shared.anisetteAdiBlob = freshBlob.base64EncodedString()
                debugLog("[OnDeviceAnisetteManager] [Fetch] Fresh local provisioning completed -> saved new adi.pb (\(freshBlob.count) bytes) to Keychain")
            }

            debugLog("[OnDeviceAnisetteManager] [Fetch] SUCCESS: AnisetteData generated successfully.")
            return anisetteData
        } catch {
            if recoveryStage < 2 {
                if Self.isReprovisionableADIError(error) {
                    debugLog("[OnDeviceAnisetteManager] [Fetch] ADI rejected the stored adi.pb (\(error)) -> clearing it and retrying with fresh provisioning")
                    clearStoredProvisioning()
                    return try await fetchAnisetteData(recoveryStage: 1)
                }
                if recoveryStage == 1, Self.isPendingSessionADIError(error) {
                    debugLog("[OnDeviceAnisetteManager] [Fetch] ADI session still pending (\(error)) -> rotating device identifier")
                    return try await fetchAnisetteData(recoveryStage: 2)
                }
            }
            throw error
        }
    }

    private func clearStoredProvisioning() {
        AnisetteConfigManager.shared.anisetteAdiBlob = nil
        if let provDir = provider.provisioningDir {
            try? FileManager.default.removeItem(at: provDir)
        }
        provider.clearCache()
    }

    /// -45061 ADI_ERR_NOT_PROVISIONED, -45062 ADI_ERR_CANNOT_ERASE_NOT_PROVISIONED,
    /// -45001 ADI_ERR_INVALID_PARAMS: a stale/foreign adi.pb cannot be replayed forever.
    private static func isReprovisionableADIError(_ error: Error) -> Bool {
        let description = "\(error) \(error.localizedDescription)"
        return ["-45061", "-45062", "-45001"].contains { description.contains($0) }
    }

    /// -45063 ADI_ERR_PENDING_SESSION: a failed provisioning left local ADI state mid-session.
    private static func isPendingSessionADIError(_ error: Error) -> Bool {
        let description = "\(error) \(error.localizedDescription)"
        return description.contains("-45063")
    }
}
