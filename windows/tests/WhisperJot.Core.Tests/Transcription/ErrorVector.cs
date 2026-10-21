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

using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

/// <summary>A macOS <c>TranscriptionError</c> as written by the vectors.</summary>
public sealed record ErrorVector(string Kind, string? Detail, string? Model)
{
    public TranscriptionErrorKind ParsedKind => Enum.Parse<TranscriptionErrorKind>(Kind, ignoreCase: true);

    public void AssertMatches(TranscriptionException actual, string context)
    {
        Assert.True(ParsedKind == actual.Kind, $"{context}: kind {actual.Kind}, expected {Kind}");
        Assert.True(Detail == actual.Detail, $"{context}: detail '{actual.Detail}', expected '{Detail}'");
        Assert.True(Model == actual.Model, $"{context}: model '{actual.Model}', expected '{Model}'");
    }
}

/// <summary>A parser's output in the vectors: the text, or the error it threw.</summary>
public sealed record ParseVector(string Body, string? Text, ErrorVector? Error)
{
    public void AssertParses(Func<byte[], string> parse)
    {
        var body = System.Text.Encoding.UTF8.GetBytes(Body);
        if (Error is null)
        {
            Assert.Equal(Text, parse(body));
            return;
        }
        var thrown = Assert.Throws<TranscriptionException>(() => parse(body));
        Error.AssertMatches(thrown, Body);
    }
}
