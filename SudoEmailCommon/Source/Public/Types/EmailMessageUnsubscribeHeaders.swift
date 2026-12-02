//
// Copyright © 2026 Anonyome Labs, Inc. All rights reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Foundation

public struct EmailMessageUnsubscribeHeaders: Equatable, Sendable, Decodable {

    // MARK: - Properties

    /// The value of a One-Click Unsubscribe header
    public var oneClickUrl: String?

    /// The value of a Landing Page Unsubscribe header
    public var landingPageUrl: String?

    /// The value of a Mailto Unsubscribe header
    public var mailto: String?

    public init(oneClickUrl: String? = nil, landingPageUrl: String? = nil, mailto: String? = nil) {
        self.oneClickUrl = oneClickUrl
        self.landingPageUrl = landingPageUrl
        self.mailto = mailto
    }
}
