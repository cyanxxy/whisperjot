// Copyright 2026 Google LLC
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

using System.Buffers;
using System.Globalization;
using System.Text;
using System.Text.Json;

namespace WhisperJot.Core.Transcription;

/// <summary>
/// A multipart/form-data body, built by hand so field order is exactly the
/// order of the calls: some services ignore fields that come after the file.
/// </summary>
public sealed class Multipart
{
    private readonly ArrayBufferWriter<byte> _body = new();

    /// <summary>The part boundary.</summary>
    public string Boundary { get; } = "boundary-" + Guid.NewGuid().ToString("N", CultureInfo.InvariantCulture);

    /// <summary>The Content-Type header value for the body.</summary>
    public string ContentType => $"multipart/form-data; boundary={Boundary}";

    /// <summary>Appends a text field.</summary>
    public void Field(string name, string value, string? contentType = null)
    {
        Line($"--{Boundary}");
        Line($"Content-Disposition: form-data; name=\"{name}\"");
        if (contentType is not null)
        {
            Line($"Content-Type: {contentType}");
        }
        Line(string.Empty);
        Line(value);
    }

    /// <summary>Appends a file part.</summary>
    public void File(string name, string fileName, string contentType, ReadOnlySpan<byte> data)
    {
        Line($"--{Boundary}");
        Line($"Content-Disposition: form-data; name=\"{name}\"; filename=\"{fileName}\"");
        Line($"Content-Type: {contentType}");
        Line(string.Empty);
        _body.Write(data);
        Line(string.Empty);
    }

    /// <summary>The finished body, closing boundary included.</summary>
    public byte[] Finished()
    {
        var closing = Encoding.UTF8.GetBytes($"--{Boundary}--\r\n");
        var output = new byte[_body.WrittenCount + closing.Length];
        _body.WrittenSpan.CopyTo(output);
        closing.CopyTo(output.AsSpan(_body.WrittenCount));
        return output;
    }

    /// <summary>
    /// The human-readable message from the error bodies these APIs send:
    /// <c>{"error":{"message"}}</c>, <c>{"error":"…"}</c>, <c>{"message"}</c>,
    /// <c>{"detail":{"message"}}</c> or <c>{"detail":"…"}</c>.
    /// </summary>
    public static string? ErrorMessage(ReadOnlySpan<byte> body)
    {
        try
        {
            var reader = new Utf8JsonReader(body);
            if (!JsonDocument.TryParseValue(ref reader, out var document))
            {
                return null;
            }
            using (document)
            {
                var root = document.RootElement;
                if (root.ValueKind != JsonValueKind.Object)
                {
                    return null;
                }
                foreach (var key in new[] { "error", "detail" })
                {
                    if (!root.TryGetProperty(key, out var value))
                    {
                        continue;
                    }
                    if (value.ValueKind == JsonValueKind.Object
                        && value.TryGetProperty("message", out var message)
                        && message.ValueKind == JsonValueKind.String)
                    {
                        return message.GetString();
                    }
                    if (value.ValueKind == JsonValueKind.String)
                    {
                        return value.GetString();
                    }
                }
                return root.TryGetProperty("message", out var top) && top.ValueKind == JsonValueKind.String
                    ? top.GetString()
                    : null;
            }
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private void Line(string text) => _body.Write(Encoding.UTF8.GetBytes(text + "\r\n"));
}
