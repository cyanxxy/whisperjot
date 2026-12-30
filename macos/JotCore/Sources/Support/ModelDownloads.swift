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
import Observation

/// The model downloads the user started from Settings, held outside the pane
/// that started them.
///
/// A pane's own state dies when the user looks at another pane. Kept there, a
/// half-finished download came back as a fresh Download button with nothing
/// to say it was still running, and a second click started it again.
@MainActor
@Observable
public final class ModelDownloads {
    public static let shared = ModelDownloads()

    public enum Item: Hashable, Sendable {
        case parakeet, parakeetVocabulary, gguf, speechDetector, appleSpeech
        case tinyASR(String)
    }

    private final class Attempt: Sendable {}
    private var running: [Item: (attempt: Attempt, task: Task<Void, Never>)] = [:]
    private var fractions: [Item: Double] = [:]
    private var failures: [Item: any Error] = [:]

    public init() {}

    public func isRunning(_ item: Item) -> Bool { running[item] != nil }

    /// 0…1 once the download has reported; nil before that, and when idle.
    public func progress(_ item: Item) -> Double? { fractions[item] }

    /// Why the last download of `item` stopped, until the next one starts.
    public func failure(_ item: Item) -> (any Error)? { failures[item] }

    public func clearFailure(_ item: Item) { failures[item] = nil }

    /// Keep ownership until the writer has actually stopped using its partial.
    public func cancel(_ item: Item) { running[item]?.task.cancel() }

    /// Runs `work` unless `item` is already downloading, in which case nothing
    /// starts and nil comes back. `work` gets a progress callback it may call
    /// from any thread.
    @discardableResult
    public func start(
        _ item: Item,
        _ work: @escaping @Sendable (_ progress: @escaping @Sendable (Double) -> Void) async throws -> Void
    ) -> Task<Void, Never>? {
        guard !isRunning(item) else { return nil }
        failures[item] = nil
        let attempt = Attempt()
        let task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await work { fraction in
                    Task { @MainActor in self?.report(fraction, for: item, attempt: attempt) }
                }
            } catch {
                if !Task.isCancelled { self?.failures[item] = error }
            }
            self?.running[item] = nil
            self?.fractions[item] = nil
        }
        running[item] = (attempt, task)
        return task
    }

    /// A queued report can land after another download of the same item starts.
    private func report(_ fraction: Double, for item: Item, attempt: Attempt) {
        guard running[item]?.attempt === attempt else { return }
        fractions[item] = fraction
    }
}
