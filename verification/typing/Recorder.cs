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

using Windows.Win32.UI.Input.KeyboardAndMouse;

// Symbols only. Values are arbitrary, not Win32 declarations. No OS calls.
namespace Windows.Win32.UI.Input.KeyboardAndMouse
{
    internal enum VIRTUAL_KEY { None, VK_CONTROL, VK_SHIFT, VK_INSERT, VK_V, VK_RETURN }
    internal enum INPUT_TYPE { None, INPUT_KEYBOARD }
    [Flags]
    internal enum KEYBD_EVENT_FLAGS { KEYEVENTF_UNICODE = 1, KEYEVENTF_KEYUP = 2, KEYEVENTF_EXTENDEDKEY = 4 }
    internal struct KEYBDINPUT
    {
        public VIRTUAL_KEY wVk;
        public ushort wScan;
        public KEYBD_EVENT_FLAGS dwFlags;
        public nuint dwExtraInfo;
        internal readonly bool Up => dwFlags.HasFlag(KEYBD_EVENT_FLAGS.KEYEVENTF_KEYUP);
        internal readonly bool Unicode => dwFlags.HasFlag(KEYBD_EVENT_FLAGS.KEYEVENTF_UNICODE);
    }
    internal struct INPUT
    {
        public INPUT_TYPE type;
        public _Anonymous_e__Union Anonymous;
        internal struct _Anonymous_e__Union { public KEYBDINPUT ki; }
    }
}

namespace Windows.Win32
{
    // SendInput and KEYBDINPUT, Microsoft Learn, checked 2026-12-26.
    // The API returns a count. Only the conditional tests assume that a
    // short count means the first k events actually reached a recipient.
    internal static class Recorder
    {
        internal static Func<KEYBDINPUT[], int>? Capture { get; set; }
        internal static int Accept(ReadOnlySpan<INPUT> inputs)
        {
            var batch = new KEYBDINPUT[inputs.Length];
            for (int i = 0; i < inputs.Length; i++)
            {
                if (inputs[i].type != INPUT_TYPE.INPUT_KEYBOARD || inputs[i].Anonymous.ki.dwExtraInfo != 0x574A_0001)
                {
                    throw new InvalidOperationException("Untagged or non-keyboard event");
                }
                batch[i] = inputs[i].Anonymous.ki;
            }
            return (Capture ?? throw new InvalidOperationException("Missing event recorder"))(batch);
        }
    }
}
