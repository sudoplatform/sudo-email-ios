//
// Copyright © 2026 Anonyome Labs, Inc. All rights reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

/// Core entity representation of a draft email message sealing service used in business logic.
///
/// Each draft email message is sealed with its own randomly generated per-draft symmetric key,
/// rather than the device's long-lived symmetric key. The per-draft key is itself wrapped (sealed)
/// under the device's current symmetric key, so it can be safely stored alongside the draft.
///
/// Drafts created before per-draft keys were introduced ("legacy" drafts) have no wrapped key and
/// were sealed directly with the device key. This service also supports unsealing those.
protocol DraftSealingService: AnyObject {

    /// Wraps (seals) a per-draft key under the device's symmetric key with the given id.
    /// - Parameters:
    ///   - perDraftKey: The raw per-draft key data to wrap.
    ///   - deviceKeyId: Identifier of the device symmetric key to wrap the per-draft key under.
    /// - Returns: The base64-encoded wrapped per-draft key.
    /// - Throws: `SudoEmailError.keyNotFound` if the device key does not exist on this device.
    func wrapPerDraftKey(_ perDraftKey: Data, deviceKeyId: String) throws -> String

    /// Unwraps (unseals) a per-draft key that was wrapped under a device symmetric key.
    /// - Parameters:
    ///   - wrappedKey: The base64-encoded wrapped per-draft key.
    ///   - deviceKeyId: Identifier of the device symmetric key the per-draft key was wrapped under.
    /// - Returns: The raw, unwrapped per-draft key data.
    /// - Throws: `SudoEmailError.keyNotFound` if the device key does not exist on this device.
    func unwrapPerDraftKey(_ wrappedKey: String, deviceKeyId: String) throws -> Data

    /// Unwraps a draft's per-draft key and uses it to unseal the draft body.
    /// - Parameters:
    ///   - sealedData: The sealed (encrypted) draft body.
    ///   - wrappedKey: The base64-encoded wrapped per-draft key stored alongside the draft.
    ///   - deviceKeyId: Identifier of the device symmetric key the per-draft key was wrapped under.
    /// - Returns: The unsealed draft body.
    /// - Throws: `SudoEmailError.keyNotFound` if the device key does not exist on this device.
    func unsealBody(sealedData: Data, wrappedKey: String, deviceKeyId: String) throws -> Data

    /// Unseals a legacy draft body, which was sealed directly with the device symmetric key
    /// rather than a per-draft key.
    /// - Parameters:
    ///   - sealedData: The sealed (encrypted) draft body.
    ///   - deviceKeyId: Identifier of the device symmetric key the draft body was sealed under.
    /// - Returns: The unsealed draft body.
    /// - Throws: `SudoEmailError.keyNotFound` if the device key does not exist on this device.
    func unsealLegacyBody(sealedData: Data, deviceKeyId: String) throws -> Data
}
