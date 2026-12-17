//
// Copyright © 2026 Anonyome Labs, Inc. All rights reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import Foundation
import SudoApiClient
import SudoLogging
import SudoUser

/** Content encoding values for email message data. */
let CRYPTO_CONTENT_ENCODING: String = "sudoplatform-crypto"
let BINARY_DATA_CONTENT_ENCODING: String = "sudoplatform-binary-data"
let COMPRESSION_CONTENT_ENCODING: String = "sudoplatform-compression"

/// Data implementation of the core `EmailMessageRepository`.
///
/// Allows access and manipulation of email service via AppSync GraphQL and AWSS3.
class DefaultEmailMessageRepository: EmailMessageRepository {

    // MARK: - Supplementary

    enum Defaults {
        /// The name of the metadata field for S3 object crypto key id
        static let keyIdMetadataName = "key-id"

        /// The name of the metadata field for S3 object crypto algorithm
        static let algorithmMetadataName = "algorithm"

        /// The name of the metadata field for a draft's wrapped per-draft key. Only present on
        /// drafts sealed with a per-draft key; absent on legacy drafts sealed directly with the
        /// device key.
        static let wrappedKeyMetadataName = "wrapped-key"
    }

    // MARK: - Properties

    private let sendContentType = "binary/octet-stream"

    private let draftContentType = "application/octet-stream"

    /// Api client for peforming operations against the email service.
    let sudoApiClient: SudoApiClient

    /// Identifier of the bucket used for permanent storage of email messages.
    let emailBucket: String

    /// Identifier of the transient bucket.
    let transientBucket: String

    /// String of region.
    let region: String

    /// User client used to access the identity id.
    let userClient: SudoUserClient

    /// Used to log diagnostic and error information.
    let logger: SudoLogging.Logger

    /// Utility class to unseal email messages.
    let unsealer: EmailMessageUnsealerService

    /// Cryptographic key worker for this device
    let deviceKeyWorker: DeviceKeyWorker

    /// Service used to wrap/unwrap per-draft keys and unseal draft bodies.
    let draftSealingService: DraftSealingService

    /// S3 client for uploading email messages to the user's S3 transient bucket.
    let s3Worker: AWSS3Worker

    /// Email Crypto Service used to send email messages with E2E encryption.
    let emailCryptoService: EmailCryptoService

    /// RFC 822 Message Processor used to handle the encoding and parsing of the email message content.
    let rfc822MessageDataProcessor: Rfc822MessageDataProcessor

    /// Cache for sealed email message bodies.
    let emailMessageBodyCache: EmailMessageBodyCache

    /// Transformer for converting EncryptionStatus to GraphQL EmailMessageEncryptionStatus
    let encryptionStatusTransformer = EmailMessageEncryptionStatusGQLTransformer()

    // MARK: - Lifecycle

    /// Initialize an instance of `DefaultEmailMessageRepository`.
    init(
        unsealer: EmailMessageUnsealerService,
        sudoApiClient: SudoApiClient,
        emailBucket: String,
        transientBucket: String,
        region: String,
        userClient: SudoUserClient,
        s3Worker: AWSS3Worker,
        emailCryptoService: EmailCryptoService,
        rfc822MessageDataProcessor: Rfc822MessageDataProcessor,
        deviceKeyWorker: DeviceKeyWorker,
        emailMessageBodyCache: EmailMessageBodyCache,
        draftSealingService: DraftSealingService? = nil,
        logger: SudoLogging.Logger = .emailSDKLogger
    ) {
        self.unsealer = unsealer
        self.sudoApiClient = sudoApiClient
        self.emailBucket = emailBucket
        self.transientBucket = transientBucket
        self.region = region
        self.userClient = userClient
        self.s3Worker = s3Worker
        self.emailCryptoService = emailCryptoService
        self.rfc822MessageDataProcessor = rfc822MessageDataProcessor
        self.deviceKeyWorker = deviceKeyWorker
        self.emailMessageBodyCache = emailMessageBodyCache
        self.draftSealingService = draftSealingService ?? DefaultDraftSealingService(deviceKeyWorker: deviceKeyWorker, logger: logger)
        self.logger = logger
    }

    // MARK: - Helper Methods

    /// Builds an S3 email object by uploading data and creating the GraphQL input
    /// - Parameters:
    ///   - data: The RFC822 email data to upload
    ///   - senderId: The identifier of the sender (email address ID or alias ID)
    /// - Returns: S3EmailObjectInput for GraphQL mutations
    private func buildS3EmailObject(data: Data, senderId: String) async throws -> GraphQL.S3EmailObjectInput {
        guard let keyPrefix = await getS3KeyForSenderId(senderId: senderId) else {
            throw SudoEmailError.notSignedIn
        }

        // Upload message data
        let id = UUID().uuidString
        let key = "\(keyPrefix)/\(id)"
        try await s3Worker.upload(
            data: data,
            contentType: sendContentType,
            bucket: transientBucket,
            key: key,
            metadata: nil
        )

        return GraphQL.S3EmailObjectInput(
            bucket: transientBucket,
            key: key,
            region: region
        )
    }

    // MARK: - SealedEmailMessageRepository

    /// Sends an out-of-network email message.
    func sendEmailMessage(withRFC822Data data: Data, emailAccountId: String) async throws -> SendEmailMessageResult {
        let s3EmailObjectInput = try await buildS3EmailObject(data: data, senderId: emailAccountId)

        // Perform `SendEmailMessage` mutation (out-of-network)
        let input = GraphQL.SendEmailMessageInput(
            emailAddressId: emailAccountId,
            message: s3EmailObjectInput
        )
        let mutation = GraphQL.SendEmailMessageMutation(input: input)
        let result = try await perform(mutation)
        return SendEmailMessageResult(id: result.sendEmailMessageV2.id, createdAt: Date(millisecondsSince1970: result.sendEmailMessageV2.createdAtEpochMs))
    }

    /// Sends an in-network email message with E2E encryption.
    /// For replying/forwarding messages, `replyingMessageId` and/or `forwardingMessageId` must be provided as an argument
    func sendEmailMessage(
        withRFC822Data data: Data,
        emailAccountId: String,
        emailMessageHeader: InternetMessageFormatHeader,
        hasAttachments: Bool,
        replyingMessageId: String? = nil,
        forwardingMessageId: String? = nil
    ) async throws -> SendEmailMessageResult {
        let s3EmailObjectInput = try await buildS3EmailObject(data: data, senderId: emailAccountId)

        var rfc822HeaderInput = GraphQL.Rfc822HeaderInput(
            bcc: emailMessageHeader.bcc.map(\.description),
            cc: emailMessageHeader.cc.map(\.description),
            from: emailMessageHeader.from.description,
            hasAttachments: hasAttachments,
            replyTo: emailMessageHeader.replyTo.map(\.description),
            subject: emailMessageHeader.subject,
            to: emailMessageHeader.to.map(\.description)
        )
        // Reply/forward message ids needs to be explicitly added to the RFC822 header for E2E sending
        if let replyingMessageId = replyingMessageId {
            rfc822HeaderInput.inReplyTo = replyingMessageId
        }
        if let forwardingMessageId = forwardingMessageId {
            rfc822HeaderInput.references = [forwardingMessageId]
        }

        // Perform `SendEncryptedEmailMessage` mutation (in-network)
        let input = GraphQL.SendEncryptedEmailMessageInput(
            emailAddressId: emailAccountId,
            message: s3EmailObjectInput,
            rfc822Header: rfc822HeaderInput
        )
        let mutation = GraphQL.SendEncryptedEmailMessageMutation(input: input)
        let result = try await perform(mutation)

        return SendEmailMessageResult(
            id: result.sendEncryptedEmailMessage.id,
            createdAt: Date(millisecondsSince1970: result.sendEncryptedEmailMessage.createdAtEpochMs)
        )
    }

    /// Sends an email message from an aliased email address
    /// For replying/forwarding messages, `replyingMessageId` and/or `forwardingMessageId` must be provided as an argument
    func sendEmailMessageFromAlias(
        withRFC822Data data: Data,
        emailAliasId: String,
        emailMessageHeader: InternetMessageFormatHeader,
        hasAttachments: Bool,
        encryptionStatus: EncryptionStatus,
        replyingMessageId: String? = nil,
        forwardingMessageId: String? = nil
    ) async throws -> SendEmailMessageResult {
        let s3EmailObjectInput = try await buildS3EmailObject(data: data, senderId: emailAliasId)

        var rfc822HeaderInput = GraphQL.Rfc822HeaderInput(
            bcc: emailMessageHeader.bcc.map(\.description),
            cc: emailMessageHeader.cc.map(\.description),
            from: emailMessageHeader.from.description,
            hasAttachments: hasAttachments,
            replyTo: emailMessageHeader.replyTo.map(\.description),
            subject: emailMessageHeader.subject,
            to: emailMessageHeader.to.map(\.description)
        )
        // Reply/forward message ids needs to be explicitly added to the RFC822 header for E2E sending
        if let replyingMessageId = replyingMessageId {
            rfc822HeaderInput.inReplyTo = replyingMessageId
        }
        if let forwardingMessageId = forwardingMessageId {
            rfc822HeaderInput.references = [forwardingMessageId]
        }

        let input = GraphQL.SendMaskedEmailMessageInput(
            emailMaskId: emailAliasId,
            encryptionStatus: encryptionStatusTransformer.transform(encryptionStatus),
            message: s3EmailObjectInput,
            rfc822Header: rfc822HeaderInput
        )
        let mutation = GraphQL.SendMaskedEmailMessageMutation(input: input)
        let result = try await perform(mutation)

        return SendEmailMessageResult(
            id: result.sendMaskedEmailMessage.id,
            createdAt: Date(millisecondsSince1970: result.sendMaskedEmailMessage.createdAtEpochMs)
        )
    }

    func deleteEmailMessages(withIds ids: [String]) async throws -> [String] {
        let input = GraphQL.DeleteEmailMessagesInput(messageIds: ids)
        let mutation = GraphQL.DeleteEmailMessagesMutation(input: input)
        let result = try await perform(mutation)
        return result.deleteEmailMessages
    }

    func updateEmailMessages(
        withInput input: UpdateEmailMessagesInput
    ) async throws -> BatchOperationResult<UpdatedEmailMessageSuccess, EmailMessageOperationFailureResult> {
        let transformer = UpdateEmailMessagesValuesGQLTransformer()
        let input = GraphQL.UpdateEmailMessagesInput(
            messageIds: input.ids,
            values: transformer.transform(input.values)
        )
        let mutation = GraphQL.UpdateEmailMessagesMutation(input: input)
        let result = try await perform(mutation)
        return try BatchOperationResult<UpdatedEmailMessageSuccess, EmailMessageOperationFailureResult>(
            status: UpdateEmailMessagesStatusApiTransformer().transform(result.updateEmailMessagesV2.getUpdateEmailMessagesStatus()),
            successItems: result.updateEmailMessagesV2.successMessages?.map {
                UpdatedEmailMessageSuccess(
                    id: $0.id,
                    createdAt: Date(millisecondsSince1970: $0.createdAtEpochMs),
                    updatedAt: Date(millisecondsSince1970: $0.updatedAtEpochMs)
                )
            },
            failureItems: result.updateEmailMessagesV2.failedMessages?.map {
                EmailMessageOperationFailureResult(id: $0.id, errorType: $0.errorType)
            }
        )
    }

    func saveDraft(
        rfc822Data: Data,
        senderEmailAddressId: String,
        id: String?,
        emailAliasId: String?
    ) async throws -> DraftEmailMessageMetadataEntity {
        let (metadata, _) = try await sealAndUploadDraft(
            rfc822Data: rfc822Data,
            senderEmailAddressId: senderEmailAddressId,
            id: id,
            emailAliasId: emailAliasId
        )
        return metadata
    }

    /// Seals `rfc822Data` under a per-draft key and uploads it, returning both the draft's
    /// metadata and the (unwrapped) per-draft key it was sealed with, so callers that need the
    /// key - such as `scheduleSendDraftMessage`'s legacy-upgrade path - don't have to re-fetch
    /// and re-unwrap it from S3 immediately after uploading it.
    private func sealAndUploadDraft(
        rfc822Data: Data,
        senderEmailAddressId: String,
        id: String?,
        emailAliasId: String?
    ) async throws -> (metadata: DraftEmailMessageMetadataEntity, perDraftKey: Data) {
        guard let symmetricKeyId = try deviceKeyWorker.getCurrentSymmetricKeyId() else {
            throw SudoEmailError.keyNotFound
        }
        guard var s3KeyPrefix = await getS3KeyForSenderId(senderId: senderEmailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        s3KeyPrefix = "\(s3KeyPrefix)/draft"
        s3KeyPrefix = addEmailMaskIdToS3KeyPrefix(prefix: s3KeyPrefix, emailAliasId: emailAliasId)
        let draftId = id ?? UUID().uuidString
        let s3Key = "\(s3KeyPrefix)/\(draftId)"

        let perDraftKey = try await getOrCreatePerDraftKey(existingS3Key: id != nil ? s3Key : nil, deviceKeyId: symmetricKeyId)
        let wrappedKey = try draftSealingService.wrapPerDraftKey(perDraftKey, deviceKeyId: symmetricKeyId)
        // The S3 object body is base64 text of the ciphertext (not raw ciphertext bytes), matching
        // what `getDraft`'s unseal path and the backend's `unsealWithSymmetricKeyData` (used when
        // scheduling a send) both expect.
        let encryptedRfc822Data = try deviceKeyWorker.encryptWithSymmetricKey(perDraftKey, data: rfc822Data, initVector: nil)
        guard let sealedRfc822Data = encryptedRfc822Data.base64EncodedString().data(using: .utf8) else {
            throw SudoEmailError.decodingError
        }
        let encryptionMetadata: [String: String] = [
            Defaults.keyIdMetadataName: symmetricKeyId,
            Defaults.algorithmMetadataName: DefaultDeviceKeyWorker.Defaults.symmetricAlgorithm,
            Defaults.wrappedKeyMetadataName: wrappedKey
        ]
        try await s3Worker.upload(
            data: sealedRfc822Data,
            contentType: draftContentType,
            bucket: emailBucket,
            key: s3Key,
            metadata: encryptionMetadata
        )
        let draftMetadata = try await s3Worker.list(bucket: emailBucket, key: s3Key, limit: nil, nextToken: nil)

        guard let updatedAt = draftMetadata.objects.first?.lastModified else {
            throw SudoEmailError.internalError("updatedAt not set for draft.")
        }

        let metadata = DraftEmailMessageMetadataEntity(
            id: draftId,
            emailAddressId: senderEmailAddressId,
            updatedAt: updatedAt,
            emailAliasId: emailAliasId
        )
        return (metadata, perDraftKey)
    }

    /// Returns the per-draft key to seal a draft with: the existing one (unwrapped), if `existingS3Key`
    /// points at a draft that was already sealed with a per-draft key, otherwise a freshly generated one.
    ///
    /// Reusing the existing key when updating a draft ensures editing a draft doesn't invalidate a
    /// pending scheduled send, which would otherwise have the old (now-discarded) per-draft key.
    private func getOrCreatePerDraftKey(existingS3Key: String?, deviceKeyId: String) async throws -> Data {
        if let existingS3Key {
            var existing: S3ObjectEntity?
            do {
                existing = try await s3Worker.getObject(bucket: emailBucket, key: existingS3Key)
            } catch AWSS3WorkerError.noSuchKey {
                existing = nil
            }
            if let wrappedKey = existing?.metadata?[Defaults.wrappedKeyMetadataName] {
                let existingDeviceKeyId = existing?.metadata?[Defaults.keyIdMetadataName] ?? deviceKeyId
                return try draftSealingService.unwrapPerDraftKey(wrappedKey, deviceKeyId: existingDeviceKeyId)
            }
        }
        return try deviceKeyWorker.createRandomData(DefaultDeviceKeyWorker.Defaults.aesKeySize / 8)
    }

    func deleteDraft(
        id: String,
        emailAddressId: String,
        emailAliasId: String?
    ) async throws -> String {
        guard var s3KeyPrefix = await getS3KeyForSenderId(senderId: emailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        s3KeyPrefix = "\(s3KeyPrefix)/draft"
        s3KeyPrefix = addEmailMaskIdToS3KeyPrefix(prefix: s3KeyPrefix, emailAliasId: emailAliasId)
        let s3Key = "\(s3KeyPrefix)/\(id)"
        return try await s3Worker.deleteObject(bucket: emailBucket, key: s3Key)
    }

    func scheduleSendDraftMessage(
        withInput input: ScheduleSendDraftMessageInput
    ) async throws -> ScheduledDraftMessageEntity {
        guard var s3KeyPrefix = await getS3KeyForSenderId(senderId: input.emailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        s3KeyPrefix = "\(s3KeyPrefix)/draft"
        s3KeyPrefix = addEmailMaskIdToS3KeyPrefix(prefix: s3KeyPrefix, emailAliasId: input.emailAliasId)
        let s3Key = "\(s3KeyPrefix)/\(input.id)"
        var downloaded: S3ObjectEntity
        do {
            downloaded = try await s3Worker.getObject(bucket: emailBucket, key: s3Key)
        } catch {
            switch error {
            case AWSS3WorkerError.noSuchKey:
                logger.error("Could not draft message")
                throw SudoEmailError.emailMessageNotFound
            default:
                throw error
            }
        }
        guard let keyId = downloaded.metadata?[Defaults.keyIdMetadataName] else {
            throw SudoEmailError.decodingError
        }
        guard (downloaded.metadata?[Defaults.algorithmMetadataName]) != nil else {
            throw SudoEmailError.decodingError
        }

        let perDraftKey: Data
        if let wrappedKey = downloaded.metadata?[Defaults.wrappedKeyMetadataName] {
            perDraftKey = try draftSealingService.unwrapPerDraftKey(wrappedKey, deviceKeyId: keyId)
        } else {
            // Legacy draft, sealed directly with the device key and never upgraded to a per-draft
            // key. Upgrade it now: unseal with the device key, then reseal under a new per-draft
            // key via saveDraft, so only the per-draft key - never the device key - is sent below.
            perDraftKey = try await upgradeLegacyDraftToPerDraftKey(
                sealedData: downloaded.body,
                deviceKeyId: keyId,
                input: input
            )
        }
        let encodedPerDraftKey = perDraftKey.base64EncodedString()

        let scheduleSendDraftMessageInput = GraphQL.ScheduleSendDraftMessageInput(
            draftMessageKey: s3Key,
            emailAddressId: input.emailAddressId,
            emailMaskId: input.emailAliasId.map { Optional($0) },
            sendAtEpochMs: input.sendAt.millisecondsSince1970,
            symmetricKey: encodedPerDraftKey
        )
        let mutation = GraphQL.ScheduleSendDraftMessageMutation(input: scheduleSendDraftMessageInput)
        let result = try await perform(mutation)
        return try ScheduledDraftMessageEntityTransformer().transform(result.scheduleSendDraftMessage)
    }

    /// Upgrades a legacy draft (sealed directly with the device key, no per-draft key) in place:
    /// unseals it with the device key, then re-saves it via `saveDraft` so it is sealed under a
    /// freshly generated per-draft key. Returns the new per-draft key.
    private func upgradeLegacyDraftToPerDraftKey(
        sealedData: Data,
        deviceKeyId: String,
        input: ScheduleSendDraftMessageInput
    ) async throws -> Data {
        let unsealedData = try draftSealingService.unsealLegacyBody(sealedData: sealedData, deviceKeyId: deviceKeyId)
        let (_, perDraftKey) = try await sealAndUploadDraft(
            rfc822Data: unsealedData,
            senderEmailAddressId: input.emailAddressId,
            id: input.id,
            emailAliasId: input.emailAliasId
        )
        return perDraftKey
    }

    func cancelScheduledDraftMessage(
        withInput input: CancelScheduledDraftMessageInput
    ) async throws -> String {
        guard var s3KeyPrefix = await getS3KeyForSenderId(senderId: input.emailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        s3KeyPrefix = "\(s3KeyPrefix)/draft"
        s3KeyPrefix = addEmailMaskIdToS3KeyPrefix(prefix: s3KeyPrefix, emailAliasId: input.emailAliasId)
        let s3Key = "\(s3KeyPrefix)/\(input.id)"

        let cancelScheduledDraftMessageInput = GraphQL.CancelScheduledDraftMessageInput(
            draftMessageKey: s3Key,
            emailAddressId: input.emailAddressId,
            emailMaskId: input.emailAliasId.map { Optional($0) }
        )

        let mutation = GraphQL.CancelScheduledDraftMessageMutation(input: cancelScheduledDraftMessageInput)
        let result = try await perform(mutation)
        guard let id = result.cancelScheduledDraftMessage.suffixAfter(separator: "/") else {
            throw SudoEmailError.internalError("Unable to parse draft message id")
        }
        return id
    }

    func listScheduledDraftMessagesForEmailAddressId(
        withInput input: ListScheduledDraftMessagesForEmailAddressIdInput
    ) async throws -> ListOutputEntity<ScheduledDraftMessageEntity> {
        let listInput = try GraphQL.ListScheduledDraftMessagesForEmailAddressIdInput(
            emailAddressId: input.emailAddressId,
            filter:
            ScheduledDraftMessageFilterGraphQLTransformer().transform(input.filter),
            limit: input.limit,
            nextToken: input.nextToken
        )

        let query = GraphQL.ListScheduledDraftMessagesForEmailAddressIdQuery(
            input: listInput
        )
        let result = try await fetch(query)
        let transformer = ScheduledDraftMessageEntityTransformer()
        let transformedResults = try result.listScheduledDraftMessagesForEmailAddressId.items.map(transformer.transform(_:))
        return ListOutputEntity(
            items: transformedResults,
            nextToken: result.listScheduledDraftMessagesForEmailAddressId.nextToken
        )
    }

    func fetchEmailMessageById(_ id: String) async throws -> SealedEmailMessageEntity? {
        return try await getEmailMessageQuery(id: id)
    }

    func listEmailMessages(
        withInput input: ListEmailMessagesInput
    ) async throws -> ListOutputEntity<SealedEmailMessageEntity> {
        let graphQLInput = GraphQL.ListEmailMessagesInput(
            includeDeletedMessages: input.includeDeletedMessages,
            limit: input.limit,
            nextToken: input.nextToken,
            sortOrder: input.sortOrder?.toGraphQL(),
            specifiedDateRange: input.dateRange?.toGraphQL()
        )
        let query = GraphQL.ListEmailMessagesQuery(input: graphQLInput)
        let result = try await fetch(query)
        let sealedEmailMessages = result.listEmailMessages.items
        let transformer = SealedEmailMessageEntityTransformer()
        let sealedEmailMessageEntities = try sealedEmailMessages.map(transformer.transform(_:))
        return ListOutputEntity(
            items: sealedEmailMessageEntities,
            nextToken: result.listEmailMessages.nextToken
        )
    }

    func listEmailMessagesForEmailAddressId(
        withInput input: ListEmailMessagesForEmailAddressInput
    ) async throws -> ListOutputEntity<SealedEmailMessageEntity> {
        let graphQLInput = GraphQL.ListEmailMessagesForEmailAddressIdInput(
            emailAddressId: input.emailAddressId,
            includeDeletedMessages: input.includeDeletedMessages,
            limit: input.limit,
            nextToken: input.nextToken,
            sortOrder: input.sortOrder?.toGraphQL(),
            specifiedDateRange: input.dateRange?.toGraphQL()
        )
        let query = GraphQL.ListEmailMessagesForEmailAddressIdQuery(input: graphQLInput)
        let result = try await fetch(query)
        let sealedEmailMessages = result.listEmailMessagesForEmailAddressId.items
        let transformer = SealedEmailMessageEntityTransformer()
        let sealedEmailMessageEntities = try sealedEmailMessages.map(transformer.transform(_:))
        return ListOutputEntity(
            items: sealedEmailMessageEntities,
            nextToken: result.listEmailMessagesForEmailAddressId.nextToken
        )
    }

    func listEmailMessagesForEmailFolderId(
        withInput input: ListEmailMessagesForEmailFolderIdInput
    ) async throws -> ListOutputEntity<SealedEmailMessageEntity> {
        var graphQLFilter: GraphQL.EmailMessageFilterInput?
        if let filter = input.filter {
            let filterEntityTransformer = EmailMessageFilterEntityTransformer()
            let filterEntity = filterEntityTransformer.transform(filter)
            let filterGQLTransformer = EmailMessageFilterInputGQLTransformer()
            graphQLFilter = filterGQLTransformer.transform(filterEntity)
        }
        let graphQLInput = GraphQL.ListEmailMessagesForEmailFolderIdInput(
            filter: graphQLFilter,
            folderId: input.emailFolderId,
            includeDeletedMessages: input.includeDeletedMessages,
            limit: input.limit,
            nextToken: input.nextToken,
            sortOrder: input.sortOrder?.toGraphQL(),
            specifiedDateRange: input.dateRange?.toGraphQL()
        )
        let query = GraphQL.ListEmailMessagesForEmailFolderIdQuery(input: graphQLInput)
        let result = try await fetch(query)
        let sealedEmailMessages = result.listEmailMessagesForEmailFolderId.items
        let transformer = SealedEmailMessageEntityTransformer()
        let sealedEmailMessageEntities = try sealedEmailMessages.map(transformer.transform(_:))
        return ListOutputEntity(
            items: sealedEmailMessageEntities,
            nextToken: result.listEmailMessagesForEmailFolderId.nextToken
        )
    }

    func getEmailMessageWithBody(messageId: String, emailAddressId: String) async throws -> EmailMessageWithBody? {
        guard let emailMessage = try await fetchEmailMessageById(messageId),
              emailMessage.emailAddressId == emailAddressId else {
            return nil
        }

        // Check cache first
        let cacheSizeLimit = await emailMessageBodyCache.getCacheSizeLimit()
        let sealedData: Data
        let contentEncoding: String?

        if cacheSizeLimit > 0, let cacheResult = await emailMessageBodyCache.get(messageId: messageId) {
            sealedData = cacheResult.sealedBlob
            contentEncoding = cacheResult.contentEncoding
        } else {
            // Cache miss — fetch from S3
            do {
                let rfc822Object = try await s3Worker.getObject(bucket: emailMessage.rfc822DataAttributes.bucket, key: emailMessage.rfc822DataAttributes.key)
                sealedData = rfc822Object.body
                contentEncoding = rfc822Object.contentEncoding
            } catch {
                logger.error("Failed to fetch email message RFC822 data: \(error.localizedDescription)")
                throw error
            }

            // Populate cache
            if cacheSizeLimit > 0 {
                await emailMessageBodyCache.put(entry: CacheItem(
                    messageId: messageId,
                    sudoId: emailMessage.sudoId,
                    emailAddressId: emailMessage.emailAddressId,
                    sealedBlob: sealedData,
                    contentEncoding: contentEncoding
                ))
            }
        }

        do {
            let contentEncodingValues = (contentEncoding?
                .split(separator: ",") ?? ["\(CRYPTO_CONTENT_ENCODING)", "\(BINARY_DATA_CONTENT_ENCODING)"])
                .reversed()
            var decodedData = sealedData
            do {
                for encodingValue in contentEncodingValues {
                    switch encodingValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    case COMPRESSION_CONTENT_ENCODING:
                        let base64Decoded = Data(base64Encoded: decodedData)
                        decodedData = try (base64Decoded?.gunzipped())!
                    case CRYPTO_CONTENT_ENCODING:
                        decodedData = try unsealer.unsealEmailMessageRFC822Data(
                            decodedData,
                            withKeyId: emailMessage.keyId,
                            algorithm: emailMessage.algorithm
                        )
                    case BINARY_DATA_CONTENT_ENCODING:
                        break
                    default:
                        throw SudoEmailError.decodingError
                    }
                }
            }

            guard let internetMessageData = String(data: decodedData, encoding: .utf8) else {
                throw SudoEmailError.decodingError
            }
            var parsedMessage = try rfc822MessageDataProcessor.decodeInternetMessageData(input: internetMessageData)

            if emailMessage.encryptionStatus == EncryptionStatus.ENCRYPTED {
                let emailMessageUtil = EmailMessageUtil(
                    emailAccountRepository: nil,
                    emailDomainRepository: nil,
                    emailCryptoService: emailCryptoService,
                    rfc822MessageDataProcessor: rfc822MessageDataProcessor,
                    logger: logger
                )
                parsedMessage = try emailMessageUtil.decryptInNetworkMessage(parsedMessage: parsedMessage)
            }

            return EmailMessageWithBody(
                id: messageId,
                body: parsedMessage.body ?? "",
                isHtml: true,
                attachments: parsedMessage.attachments ?? [],
                inlineAttachments: parsedMessage.inlineAttachments ?? []
            )
        } catch {
            throw SudoEmailError.internalError("Failed to retrieve message with body: \(error.localizedDescription)")
        }
    }

    func getDraft(withInput input: GetDraftEmailMessageInput) async throws -> DraftEmailMessage? {
        guard var s3KeyPrefix = await getS3KeyForSenderId(senderId: input.emailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        s3KeyPrefix = "\(s3KeyPrefix)/draft"
        s3KeyPrefix = addEmailMaskIdToS3KeyPrefix(prefix: s3KeyPrefix, emailAliasId: input.emailAliasId)
        let s3Key = "\(s3KeyPrefix)/\(input.id)"

        var downloaded: S3ObjectEntity
        do {
            downloaded = try await s3Worker.getObject(bucket: emailBucket, key: s3Key)
        } catch {
            switch error {
            case AWSS3WorkerError.noSuchKey:
                logger.debug("Could not find S3 key")
                return nil
            default:
                throw error
            }
        }

        let updatedAt = downloaded.lastModified
        let sealedData = downloaded.body
        guard let keyId = downloaded.metadata?[Defaults.keyIdMetadataName] else {
            throw SudoEmailError.decodingError
        }
        guard (downloaded.metadata?[Defaults.algorithmMetadataName]) != nil else {
            throw SudoEmailError.decodingError
        }

        let unsealedData: Data
        if let wrappedKey = downloaded.metadata?[Defaults.wrappedKeyMetadataName] {
            unsealedData = try draftSealingService.unsealBody(sealedData: sealedData, wrappedKey: wrappedKey, deviceKeyId: keyId)
        } else {
            unsealedData = try draftSealingService.unsealLegacyBody(sealedData: sealedData, deviceKeyId: keyId)
        }
        guard let unsealedString = String(data: unsealedData, encoding: .utf8) else {
            throw SudoEmailError.decodingError
        }

        var parsedMessage = try rfc822MessageDataProcessor.decodeInternetMessageData(input: unsealedString)

        let secureBodyAttachment = parsedMessage.attachments?.first(where: {
            let contentId = $0.contentId ?? ""
            return contentId.contains(SecureEmailAttachmentType.BODY.contentId()) ||
                contentId.contains(SecureEmailAttachmentType.LEGACY_BODY_CONTENT_ID)
        })

        if secureBodyAttachment != nil {
            let emailMessageUtil = EmailMessageUtil(
                emailAccountRepository: nil,
                emailDomainRepository: nil,
                emailCryptoService: emailCryptoService,
                rfc822MessageDataProcessor: rfc822MessageDataProcessor,
                logger: logger
            )
            parsedMessage = try emailMessageUtil.decryptInNetworkMessage(parsedMessage: parsedMessage)
            let rfc822Data = try rfc822MessageDataProcessor.encodeToInternetMessageData(message: parsedMessage)
            return DraftEmailMessage(
                id: input.id,
                emailAddressId: input.emailAddressId,
                updatedAt: updatedAt,
                rfc822Data: rfc822Data,
                emailAliasId: input.emailAliasId
            )
        } else {
            return DraftEmailMessage(
                id: input.id,
                emailAddressId: input.emailAddressId,
                updatedAt: updatedAt,
                rfc822Data: Data(unsealedString.utf8),
                emailAliasId: input.emailAliasId
            )
        }
    }

    func draftExists(id: String, emailAddressId: String, emailAliasId: String?) async throws -> Bool {
        guard var s3KeyPrefix = await getS3KeyForSenderId(senderId: emailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        s3KeyPrefix = "\(s3KeyPrefix)/draft"
        s3KeyPrefix = addEmailMaskIdToS3KeyPrefix(prefix: s3KeyPrefix, emailAliasId: emailAliasId)
        let s3Key = "\(s3KeyPrefix)/\(id)"
        do {
            return try await s3Worker.objectExists(bucket: emailBucket, key: s3Key)
        } catch {
            throw SudoEmailError.internalError(error.localizedDescription)
        }
    }

    func listDraftsMetadataForEmailAddressId(
        emailAddressId: String,
        limit: Int?,
        nextToken: String?
    ) async throws -> ListOutputEntity<DraftEmailMessageMetadataEntity> {
        guard let s3KeyPrefix = await getS3KeyForSenderId(senderId: emailAddressId) else {
            throw SudoEmailError.internalError("Unable to find identity id")
        }
        let s3Key = "\(s3KeyPrefix)/draft/"
        do {
            let result = try await s3Worker.list(bucket: emailBucket, key: s3Key, limit: limit, nextToken: nextToken)
            let transformer = DraftEmailMetadataEntityTransformer()
            let metadata = try result.objects.map { r in
                return try transformer.transform(awsS3Object: r, s3KeyPrefix: s3Key, emailAddressId: emailAddressId)
            }
            return ListOutputEntity(items: metadata, nextToken: result.nextToken)
        } catch {
            throw SudoEmailError.internalError(error.localizedDescription)
        }
    }

    // MARK: - Helpers

    func getEmailMessageQuery(id: String) async throws -> SealedEmailMessageEntity? {
        let query = GraphQL.GetEmailMessageQuery(id: id)
        let result = try await fetch(query)
        do {
            let transformer = SealedEmailMessageEntityTransformer()
            guard let emailMessage = result.getEmailMessage else {
                return nil
            }
            return try transformer.transform(emailMessage)
        } catch {
            logger.error("GetEmailAddressQuery result transformation failed with \(error)")
            throw error
        }
    }

    /// Generate an S3 key to use when sending an email message to the transient bucket.
    func getS3KeyForSenderId(senderId: String) async -> String? {
        guard let identityId = try? await userClient.getIdentityId(), !identityId.isEmpty else {
            logger.warning("Failed to get identity id")
            return nil
        }
        return "\(identityId)/email/\(senderId)"
    }

    /// Get the key to access items in the email S3 bucket.
    /// - Returns: S3 key identifier if the user is signed in, otherwise `nil`.
    func getS3KeyForEmailMessageId(_ id: String, emailAddressId: String, publicKeyId: String) async -> String? {
        guard let keyPrefix = await getS3KeyForSenderId(senderId: emailAddressId) else {
            return nil
        }
        return "\(keyPrefix)/\(id)-\(publicKeyId)"
    }

    func addEmailMaskIdToS3KeyPrefix(prefix: String, emailAliasId: String?) -> String {
        guard let emailAliasId = emailAliasId else {
            return prefix
        }
        return "\(prefix)/mask/\(emailAliasId)"
    }
}
