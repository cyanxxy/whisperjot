// Copyright 2026 Google LLC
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

private func currentQueueLabel() -> String {
    String(cString: __dispatch_queue_get_label(nil))
}

// Free functions, not members: the task's operation is a `sending` closure, and
// capturing a non-Sendable XCTestCase's metatype into one defeats the
// region-based isolation checker in the Swift that ships with Xcode 26.
private func nonisolatedWork() async -> [String] {
    let before = currentQueueLabel()
    await Task.yield()
    return [before, currentQueueLabel()]
}

/// Parakeet's model load blocks a thread for minutes on a first compile; it
/// must run on its own queue, not Swift's shared pool — before and after a
/// suspension, as FluidAudio's nonisolated loaders do.
final class QueueTaskExecutorTests: XCTestCase {
    func testNonisolatedWorkRunsOnTheExecutorsQueue() async {
        let executor = QueueTaskExecutor(label: "test.queue-executor")
        let task = Task(executorPreference: executor) { await nonisolatedWork() }
        let labels = await task.value
        XCTAssertEqual(labels, ["test.queue-executor", "test.queue-executor"])
    }
}
