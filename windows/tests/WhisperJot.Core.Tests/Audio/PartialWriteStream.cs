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

namespace WhisperJot.Core.Tests.Audio;

internal sealed class PartialWriteStream(string path, int cut, bool refuseRollback = false)
    : FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.Read, bufferSize: 0)
{
    internal int Calls { get; private set; }

    public override void Write(ReadOnlySpan<byte> buffer)
    {
        if (++Calls == 2)
        {
            base.Write(buffer[..cut]);
            throw new IOException("Partial append");
        }
        base.Write(buffer);
    }

    public override void SetLength(long value)
    {
        if (refuseRollback)
        {
            throw new IOException("Rollback refused");
        }
        base.SetLength(value);
    }
}
