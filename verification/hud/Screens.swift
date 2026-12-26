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

// Apple NSScreen.visibleFrame and kCGWindowBounds reviewed 2026-12-26.
// Replace the window list, cursor and displays. Keep Foundation geometry.
@MainActor
final class Placement {
    struct Screen: Equatable {
        let frame: CGRect
        let visibleFrame: CGRect
    }
    static var screens: [Screen] = []
    static var windows: [[String: Any]]?
    static var mouse = CGPoint.zero
    static var pid: pid_t? = 40
    var panel: Placement { self }
    var frame = NSRect(x: 0, y: 0, width: 600, height: 96)
    func setFrameOrigin(_ origin: NSPoint) { frame.origin = origin }

    /* positioning */

    static func check() {
        var count = 0
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for origin in [CGPoint(x: -1920, y: 0), CGPoint(x: 1440, y: -130),
                       CGPoint(x: -125, y: 900), CGPoint(x: 60, y: -1080)] {
            let extended = CGRect(origin: origin, size: CGSize(width: 1920, height: 1080))
            for dock in [0.0, 40, 100] {
                screens = [primary, extended].map { screen in
                    Screen(frame: screen, visibleFrame: CGRect(x: screen.minX + 5, y: screen.minY + dock,
                                                               width: screen.width - 15, height: screen.height - dock - 25))
                }
                for pointer in [-1, 0, 1] {
                    mouse = pointer < 0 ? CGPoint(x: 9000, y: 9000) : CGPoint(x: screens[pointer].frame.midX, y: screens[pointer].frame.midY)
                    for target in [-1, 0, 1] {
                        for shape in 0..<4 {
                            let rect = target < 0 ? CGRect(x: 9000, y: 9000, width: 50, height: 50) : screens[target].frame
                            let box: [String: CGFloat] = ["X": rect.midX - 210, "Y": primary.maxY - rect.midY - 113,
                                                         "Width": 420, "Height": 226]
                            let actual: [String: Any] = ["pid": pid_t(40), "layer": 0, "box": box]
                            let foreign: [String: Any] = ["pid": pid_t(42), "layer": 0, "box": box]
                            let floating: [String: Any] = ["pid": pid_t(40), "layer": 1, "box": box]
                            switch shape {
                            case 0: windows = [foreign, floating, actual]
                            case 1: windows = [foreign, floating]
                            case 2: windows = nil
                            default: windows = []
                            }
                            let expected = shape == 0 && target >= 0 ? target : max(0, pointer)
                            let panel = Placement()
                            panel.repositionToActiveScreen()
                            let visible = screens[expected].visibleFrame
                            precondition(panel.frame.midX == visible.midX && panel.frame.minY == visible.minY + 16)
                            precondition(visible.contains(panel.frame))
                            count += 1
                        }
                    }
                }
            }
        }
        print("PASS Mac placement: \(count) monitor, window and pointer cases")
    }
}
