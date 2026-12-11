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

/// When the setup wizard opens by itself at launch.
///
/// Only until it has been finished once. After that a missing permission or
/// key is the menu bar's to say (`SetupGap`), with a fix one click away: a
/// lost Accessibility grant used to bring the whole wizard back from its
/// welcome screen at every launch, which the user had to click through or
/// close each time.
public enum OnboardingPolicy {
    public static func presentsAtLaunch(
        completed: Bool,
        hasTranscriptionKey: Bool,
        microphoneAuthorized: Bool,
        accessibilityTrusted: Bool
    ) -> Bool {
        guard !completed else { return false }
        return !hasTranscriptionKey || !microphoneAuthorized || !accessibilityTrusted
    }
}
