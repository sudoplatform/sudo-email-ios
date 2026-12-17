//
// Copyright © 2026 Anonyome Labs, Inc. All rights reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation
import SudoLogging

class DefaultDraftSealingService: DraftSealingService {

    // MARK: - Properties

    let deviceKeyWorker: DeviceKeyWorker

    let logger: Logger

    // MARK: - Lifecycle

    init(deviceKeyWorker: DeviceKeyWorker, logger: Logger = .emailSDKLogger) {
        self.deviceKeyWorker = deviceKeyWorker
        self.logger = logger
    }

    // MARK: - DraftSealingService

    func wrapPerDraftKey(_ perDraftKey: Data, deviceKeyId: String) throws -> String {
        let deviceKey = try requireDeviceSymmetricKey(deviceKeyId)
        let wrapped = try deviceKeyWorker.encryptWithSymmetricKey(deviceKey, data: perDraftKey, initVector: nil)
        return wrapped.base64EncodedString()
    }

    func unwrapPerDraftKey(_ wrappedKey: String, deviceKeyId: String) throws -> Data {
        let deviceKey = try requireDeviceSymmetricKey(deviceKeyId)
        guard let wrappedKeyData = Data(base64Encoded: wrappedKey) else {
            throw SudoEmailError.decodingError
        }
        return try deviceKeyWorker.decryptWithSymmetricKey(deviceKey, data: wrappedKeyData, initVector: nil)
    }

    func unsealBody(sealedData: Data, wrappedKey: String, deviceKeyId: String) throws -> Data {
        let perDraftKey = try unwrapPerDraftKey(wrappedKey, deviceKeyId: deviceKeyId)
        // `sealedData` is the S3 object body, which is base64 text of the ciphertext (not raw
        // ciphertext bytes) - see `DefaultEmailMessageRepository.sealAndUploadDraft`.
        guard let sealedString = String(data: sealedData, encoding: .utf8),
              let encryptedData = Data(base64Encoded: sealedString) else {
            throw SudoEmailError.decodingError
        }
        let decrypted = try deviceKeyWorker.decryptWithSymmetricKey(perDraftKey, data: encryptedData, initVector: nil)
        return decrypted
    }

    func unsealLegacyBody(sealedData: Data, deviceKeyId: String) throws -> Data {
        _ = try requireDeviceSymmetricKey(deviceKeyId)
        guard let sealedString = String(data: sealedData, encoding: .utf8) else {
            throw SudoEmailError.decodingError
        }
        let unsealedString = try deviceKeyWorker.unsealString(
            sealedString,
            withKeyId: deviceKeyId,
            algorithm: DefaultDeviceKeyWorker.Defaults.symmetricAlgorithm
        )
        return Data(unsealedString.utf8)
    }

    // MARK: - Helpers

    /// Checks that the device symmetric key with the given id exists on this device, raising
    /// `SudoEmailError.keyNotFound` if not, rather than letting the underlying
    /// `SudoKeyManagerError.keyNotFound` propagate unmapped.
    private func requireDeviceSymmetricKey(_ deviceKeyId: String) throws -> Data {
        guard deviceKeyWorker.keyExists(keyId: deviceKeyId, keyType: .symmetricKey),
              let deviceKeyString = try deviceKeyWorker.getSymmetricKey(keyId: deviceKeyId),
              let deviceKey = Data(base64Encoded: deviceKeyString) else {
            logger.error("Could not find symmetric key \(deviceKeyId)")
            throw SudoEmailError.keyNotFound
        }
        return deviceKey
    }
}
