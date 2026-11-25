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

using WhisperJot.Core.Insertion;

namespace WhisperJot.Core.Tests.Insertion;

public sealed class ShellSurfaceTests
{
    [Theory]
    [InlineData("explorer", "Progman", null, true)]
    [InlineData("explorer", "WorkerW", "SysListView32", true)]
    [InlineData("explorer", "Shell_TrayWnd", null, true)]
    [InlineData("explorer", "Shell_SecondaryTrayWnd", null, true)]
    [InlineData("explorer", "TopLevelWindowForOverflowXamlIsland", "Windows.UI.Input.InputSite.WindowClass", true)]
    [InlineData("explorer", "Progman", "Edit", false)] // renaming a desktop icon
    [InlineData("explorer", "WorkerW", "RichEdit20W", false)]
    [InlineData("explorer", "CabinetWClass", null, false)] // a folder window
    [InlineData("chrome", "WorkerW", null, false)] // another program's window of the same class
    [InlineData(null, "Progman", null, false)]
    public void Only_the_desktop_and_taskbars_take_no_text(string? process, string windowClass, string? focusClass, bool takesNone) =>
        Assert.Equal(takesNone, ShellSurface.TakesNoText(process, windowClass, focusClass));
}
