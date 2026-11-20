// Copyright 2026 Mansour Damanpak
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

/// Where this build looks for updates, if it was built to look at all.
///
/// A release carries a feed and the key its updates are signed with
/// (`SUFeedURL` and `SUPublicEDKey`, from `macos/project.yml`). A build from
/// source carries neither, and for that build there is no updater: nothing
/// to switch on, nothing in the menu, no update host it could reach. Half a
/// configuration counts as none — Sparkle's own answer to a feed without a
/// key is an alert telling the user to contact the developer.
///
/// Key names and the HTTPS requirement are from Sparkle's documentation
/// (sparkle-project.org/documentation/customization and
/// /app-transport-security, read 2026-11-20).
public struct UpdateFeed: Equatable, Sendable {
    public let url: URL
    public let publicKey: String

    public static var current: UpdateFeed? {
        UpdateFeed(
            feedURL: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            publicKey: Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        )
    }

    public init?(feedURL: String?, publicKey: String?) {
        let key = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !key.isEmpty,
              let feed = feedURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: feed),
              url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else { return nil }
        self.url = url
        self.publicKey = key
    }
}
