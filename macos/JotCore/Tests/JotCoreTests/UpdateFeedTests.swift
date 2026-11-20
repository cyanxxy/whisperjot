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

import XCTest
@testable import JotCore

/// Whether a build has an updater at all. The case that matters is the
/// build from source: it must come out with none, not with a broken one.
final class UpdateFeedTests: XCTestCase {
    private let key = "pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ="

    func testAReleaseWithAFeedAndAKeyHasAnUpdater() {
        let feed = UpdateFeed(feedURL: "https://example.com/appcast.xml", publicKey: key)
        XCTAssertEqual(feed?.url.absoluteString, "https://example.com/appcast.xml")
        XCTAssertEqual(feed?.publicKey, key)
    }

    /// What `$(JOT_UPDATE_FEED_URL)` expands to when nothing sets it.
    func testABuildFromSourceHasNone() {
        XCTAssertNil(UpdateFeed(feedURL: "", publicKey: ""))
        XCTAssertNil(UpdateFeed(feedURL: nil, publicKey: nil))
    }

    func testHalfAConfigurationIsNone() {
        XCTAssertNil(UpdateFeed(feedURL: "https://example.com/appcast.xml", publicKey: " "))
        XCTAssertNil(UpdateFeed(feedURL: "", publicKey: key))
    }

    /// App Transport Security would refuse it at the first check anyway.
    func testAFeedThatIsNotHTTPSIsNone() {
        XCTAssertNil(UpdateFeed(feedURL: "http://example.com/appcast.xml", publicKey: key))
        XCTAssertNil(UpdateFeed(feedURL: "appcast.xml", publicKey: key))
        XCTAssertNil(UpdateFeed(feedURL: "https://", publicKey: key))
    }

    func testTheTestRunnerItselfHasNoUpdater() {
        XCTAssertNil(UpdateFeed.current)
    }
}
