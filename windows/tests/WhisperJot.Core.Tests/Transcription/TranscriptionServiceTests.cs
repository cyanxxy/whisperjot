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

using System.Net;
using System.Text.Json.Nodes;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Time.Testing;
using WhisperJot.Core.Formatting;
using WhisperJot.Core.Session;
using WhisperJot.Core.Settings;
using WhisperJot.Core.Transcription;

namespace WhisperJot.Core.Tests.Transcription;

public sealed class TranscriptionRetryTests
{
    private static async Task<string> Run(
        TimeSpan duration, string primary, Func<string> resend, int[]? resendCalls = null, Func<string, bool>? isPlausible = null) =>
        (await TranscriptionRetry.WithSecondChanceAsync(
            duration,
            _ => Task.FromResult(new EngineTranscript(primary)),
            _ =>
            {
                if (resendCalls is not null)
                {
                    resendCalls[0]++;
                }
                return Task.FromResult(new EngineTranscript(resend()));
            },
            isPlausible ?? (_ => true),
            NullLogger.Instance,
            CancellationToken.None)).Text;

    [Theory]
    [InlineData(TranscriptionErrorKind.Offline)]
    [InlineData(TranscriptionErrorKind.Timeout)]
    [InlineData(TranscriptionErrorKind.Auth)]
    [InlineData(TranscriptionErrorKind.RateLimitedTransient)]
    [InlineData(TranscriptionErrorKind.RateLimitedDaily)]
    [InlineData(TranscriptionErrorKind.Network)]
    public async Task A_failed_resend_is_reported_as_itself_not_as_empty(TranscriptionErrorKind kind)
    {
        var error = await Assert.ThrowsAsync<TranscriptionException>(() =>
            Run(TimeSpan.FromSeconds(3), "", () => throw new TranscriptionException(kind)));

        Assert.Equal(kind, error.Kind);
    }

    [Fact]
    public async Task A_successful_empty_resend_is_an_empty_transcript()
    {
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Run(TimeSpan.FromSeconds(3), "", () => "  \n"));

        Assert.Equal(TranscriptionErrorKind.EmptyTranscript, error.Kind);
    }

    [Fact]
    public async Task A_resend_that_hears_something_wins()
    {
        Assert.Equal("hello there", await Run(TimeSpan.FromSeconds(3), "", () => "  hello there \n"));
    }

    [Fact]
    public async Task Words_the_user_cannot_have_said_are_asked_about_again_and_never_returned()
    {
        static bool IsPlausible(string text) => text != "না";

        Assert.Equal("no", await Run(TimeSpan.FromSeconds(3), "না", () => "no", isPlausible: IsPlausible));
        var error = await Assert.ThrowsAsync<TranscriptionException>(
            () => Run(TimeSpan.FromSeconds(3), "না", () => "না", isPlausible: IsPlausible));
        Assert.Equal(TranscriptionErrorKind.EmptyTranscript, error.Kind);
    }

    [Fact]
    public async Task A_non_empty_primary_never_resends()
    {
        var calls = new int[1];

        Assert.Equal("hi", await Run(TimeSpan.FromSeconds(3), " hi ", () => throw new TranscriptionException(TranscriptionErrorKind.Offline), calls));
        Assert.Equal(0, calls[0]);
    }

    [Fact]
    public async Task A_clip_too_short_for_a_word_skips_the_resend()
    {
        var calls = new int[1];

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Run(TimeSpan.FromSeconds(0.499), "", () => "x", calls));

        Assert.Equal(TranscriptionErrorKind.EmptyTranscript, error.Kind);
        Assert.Equal(0, calls[0]);
    }

    [Fact]
    public async Task Transient_failures_get_one_silent_retry_after_a_pause()
    {
        var time = new FakeTimeProvider();
        var start = time.GetUtcNow();
        var attempts = 0;

        var text = await Clock.DriveAsync(
            TranscriptionRetry.WithSilentRetryAsync(
                _ => ++attempts == 1 ? throw new TranscriptionException(TranscriptionErrorKind.Network) : Task.FromResult(new EngineTranscript("ok")),
                "test", time, NullLogger.Instance, CancellationToken.None),
            time);

        Assert.Equal(("ok", 2), (text.Text, attempts));
        Assert.True(time.GetUtcNow() - start >= TranscriptionRetry.SilentRetryDelay);
    }

    [Fact]
    public async Task Permanent_failures_are_not_retried()
    {
        var attempts = 0;

        await Assert.ThrowsAsync<TranscriptionException>(() => TranscriptionRetry.WithSilentRetryAsync(
            _ =>
            {
                attempts++;
                throw new TranscriptionException(TranscriptionErrorKind.Auth);
            },
            "test", TimeProvider.System, NullLogger.Instance, CancellationToken.None));

        Assert.Equal(1, attempts);
    }
}

public sealed class GeminiTranscriptionServiceTests : IDisposable
{
    private const string Completed = """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"cooper netties rocks"}]}]}""";

    private readonly RecordingHandler _handler = new();
    private readonly FakeTimeProvider _time = new();
    private readonly FakePolicySource _policy = new();
    private readonly FakeDictionary _dictionary = new();

    public void Dispose() => _handler.Dispose();

    private GeminiTranscriptionService Service()
    {
        var client = new GeminiClient(new HttpClient(_handler), () => "k", _time);
        return new GeminiTranscriptionService(
            client, new GeminiCleanupPass(client, _dictionary, _policy, _time), _policy, _dictionary, new FakeEncoder(), _time);
    }

    private Task<TranscriptionResult> Transcribe(DictationContext? context = null) =>
        Clock.DriveAsync(Service().TranscribeAsync("unused.pcm", TimeSpan.FromSeconds(3), context ?? DictationContext.Empty, CancellationToken.None), _time);

    private static string? CleanupText(RecordedRequest request) =>
        JsonNode.Parse(request.Body)?["contents"]?[0]?["parts"]?[0]?["text"]?.GetValue<string>();

    [Fact]
    public async Task Without_the_tone_pass_the_dictionary_still_applies()
    {
        _dictionary.Rules.Add(new ReplacementRule("cooper netties", "Kubernetes"));
        _handler.Respond(HttpStatusCode.OK, Completed);

        var result = await Transcribe();

        Assert.Equal(new TranscriptionResult("cooper netties rocks", "Kubernetes rocks", "gemini-transcribe-1/smart"), result);
    }

    [Fact]
    public async Task Vocabulary_and_screen_terms_ride_along_without_a_language()
    {
        _dictionary.Vocabulary.Add("Kubernetes");
        _handler.Respond(HttpStatusCode.OK, Completed);

        await Transcribe(new DictationContext(ScreenTerms: ["Spanner"]));

        var config = JsonNode.Parse(_handler.Requests[0].Body)?["generation_config"]?["transcription_config"];
        Assert.Equal("""{"mode":"smart","custom_vocabulary":["Kubernetes","Spanner"]}""", config?.ToJsonString());
    }

    /// <summary>Smart mode cannot be told a language; the second question can, and is asked word for word.</summary>
    [Fact]
    public async Task An_answer_in_a_foreign_alphabet_is_asked_again_with_the_languages()
    {
        _policy.Current = _policy.Current with { Languages = new SpokenLanguages(["en", "fa"]) };
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"না"}]}]}""")
            .Respond(HttpStatusCode.OK, """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"No."}]}]}""");

        var result = await Transcribe();

        Assert.Equal(new TranscriptionResult("No.", "No.", "gemini-transcribe-1/verbatim"), result);
        Assert.Equal(
            ["""{"mode":"smart"}""", """{"language_codes":["en-US","fa-IR"]}"""],
            _handler.Requests.Select(r => JsonNode.Parse(r.Body)?["generation_config"]?["transcription_config"]?.ToJsonString()));
    }

    [Fact]
    public async Task An_answer_to_a_retry_the_user_asked_for_is_kept_in_any_alphabet()
    {
        _policy.Current = _policy.Current with { Languages = new SpokenLanguages(["en"]) };
        _handler.Respond(HttpStatusCode.OK, """{"status":"completed","steps":[{"type":"model_output","content":[{"type":"text","text":"না"}]}]}""");

        Assert.Equal("না", (await Transcribe(new DictationContext { WasAskedForAgain = true })).RawTranscript);
    }

    [Fact]
    public async Task A_language_the_service_refuses_never_costs_the_dictation()
    {
        _policy.Current = _policy.Current with { Mode = TranscriptionMode.Verbatim, Languages = new SpokenLanguages(["fa"]) };
        _handler
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Unsupported language code"}}""")
            .Respond(HttpStatusCode.OK, Completed);

        Assert.Equal("cooper netties rocks", (await Transcribe()).RawTranscript);
        Assert.DoesNotContain("language", _handler.Requests[1].BodyText, StringComparison.Ordinal);
    }

    [Fact]
    public async Task A_decode_that_was_cut_short_is_marked()
    {
        _handler
            .Respond(HttpStatusCode.OK, """{"status":"requires_continuation","continuation_token":"t","steps":[{"type":"model_output","content":[{"type":"text","text":"the first half"}]}]}""")
            .Respond(HttpStatusCode.OK, """{"status":"failed","errors":[{"code":"invalid_request","message":"Bad continuation."}]}""");

        Assert.True((await Transcribe()).IsPartial);
    }

    [Fact]
    public async Task A_vocabulary_that_breaks_the_request_fails_open_and_is_suppressed_until_it_changes()
    {
        _dictionary.Vocabulary.Add("weird<entry>");
        _handler
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Invalid custom_vocabulary"}}""")
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, Completed);
        var service = Service();

        Task<TranscriptionResult> Once() => Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), DictationContext.Empty, CancellationToken.None), _time);

        Assert.Equal("cooper netties rocks", (await Once()).RawTranscript);
        await Once();
        _dictionary.Vocabulary.Add("Edited");
        await Once();

        var sent = _handler.Requests.Select(r => JsonNode.Parse(r.Body)?["generation_config"]?["transcription_config"]?["custom_vocabulary"]?.AsArray().Count ?? 0).ToList();
        Assert.Equal([1, 0, 0, 2], sent);
    }

    [Fact]
    public async Task A_bad_screen_term_retries_dictionary_only_and_never_suppresses_the_dictionary()
    {
        _dictionary.Vocabulary.Add("Kubernetes");
        _handler
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Invalid custom_vocabulary"}}""")
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, Completed);
        var service = Service();

        await Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["bad<token>"]), CancellationToken.None), _time);
        await Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["Spanner"]), CancellationToken.None), _time);

        var sent = _handler.Requests.Select(r =>
            JsonNode.Parse(r.Body)?["generation_config"]?["transcription_config"]?["custom_vocabulary"]?
                .AsArray().Select(n => n!.GetValue<string>()).ToList() ?? []).ToList();
        Assert.Equal([["Kubernetes", "bad<token>"], ["Kubernetes"], ["Kubernetes", "Spanner"]], sent);
    }

    [Fact]
    public async Task A_bad_screen_term_with_an_empty_dictionary_never_suppresses_future_screen_terms()
    {
        _handler
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Invalid custom_vocabulary"}}""")
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, Completed);
        var service = Service();

        await Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["bad<token>"]), CancellationToken.None), _time);
        await Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["Spanner"]), CancellationToken.None), _time);

        var sent = _handler.Requests.Select(r =>
            JsonNode.Parse(r.Body)?["generation_config"]?["transcription_config"]?["custom_vocabulary"]?
                .AsArray().Select(n => n!.GetValue<string>()).ToList() ?? []).ToList();
        Assert.Equal([["bad<token>"], [], ["Spanner"]], sent);
    }

    [Fact]
    public async Task A_bad_dictionary_term_with_screen_terms_tries_dictionary_only_then_empty_and_suppresses()
    {
        _dictionary.Vocabulary.Add("weird<entry>");
        _handler
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Invalid custom_vocabulary"}}""")
            .Respond(HttpStatusCode.BadRequest, """{"error":{"message":"Invalid custom_vocabulary"}}""")
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, Completed);
        var service = Service();

        await Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["Spanner"]), CancellationToken.None), _time);
        await Clock.DriveAsync(
            service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["Other"]), CancellationToken.None), _time);

        var sent = _handler.Requests.Select(r =>
            JsonNode.Parse(r.Body)?["generation_config"]?["transcription_config"]?["custom_vocabulary"]?
                .AsArray().Select(n => n!.GetValue<string>()).ToList() ?? []).ToList();
        Assert.Equal([["weird<entry>", "Spanner"], ["weird<entry>"], [], []], sent);
    }

    [Theory]
    [InlineData("payload_too_large")]
    [InlineData("unsupported_media_type")]
    [InlineData("unimplemented")]
    public async Task Media_refused_inside_an_interaction_stops_all_hint_retries(string code)
    {
        _policy.Current = _policy.Current with { Mode = TranscriptionMode.Verbatim, Languages = new SpokenLanguages(["en"]) };
        _dictionary.Vocabulary.Add("Kubernetes");
        _handler.Respond(HttpStatusCode.OK,
            $$"""{"status":"failed","errors":[{"code":"api_error"},{"code":"urn:{{code}}","message":"SENTINEL"}]}""");

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Transcribe(new DictationContext(ScreenTerms: ["Spanner"])));

        Assert.True(AudioLimits.IsLimit(error));
        Assert.DoesNotContain("SENTINEL", error.Detail, StringComparison.Ordinal);
        Assert.Single(_handler.Requests);
    }

    [Fact]
    public async Task An_accepted_cleanup_is_inserted_with_the_dictionary_on_top()
    {
        _policy.Current = _policy.Current with { CleanupPass = true };
        _dictionary.Rules.Add(new ReplacementRule("cooper netties", "Kubernetes"));
        _handler
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"CLEAN: Cooper netties rocks."}]}}]}""");

        var result = await Transcribe(new DictationContext(TargetProcessName: "outlook"));

        Assert.Equal("Kubernetes rocks.", result.CleanedTranscript);
        Assert.Equal("gemini-transcribe-1/smart+gemini-3.5-flash-lite", result.ModelId);
        Assert.Contains("Tone: professional email.", CleanupText(_handler.Requests[1]), StringComparison.Ordinal);
    }

    [Fact]
    public async Task The_tone_pass_spells_screen_terms_the_way_the_transcription_did()
    {
        _policy.Current = _policy.Current with { CleanupPass = true };
        _handler
            .Respond(HttpStatusCode.OK, Completed)
            .Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Cooper netties rocks."}]}}]}""");

        await Transcribe(new DictationContext(ScreenTerms: ["Spanner"]));

        Assert.Contains("Spanner", CleanupText(_handler.Requests[1]), StringComparison.Ordinal);
    }

    [Fact]
    public async Task Three_gate_trips_in_a_day_turn_the_tone_pass_off()
    {
        _policy.Current = _policy.Current with { CleanupPass = true };
        for (var i = 0; i < 3; i++)
        {
            _handler
                .Respond(HttpStatusCode.OK, Completed)
                .Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Sure! Here is a poem about clusters and the sea."}]}}]}""");
        }
        var service = Service();
        var results = new List<TranscriptionResult>();
        for (var i = 0; i < 3; i++)
        {
            results.Add(await Clock.DriveAsync(
                service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), DictationContext.Empty, CancellationToken.None), _time));
        }

        Assert.All(results, r => Assert.Equal("cooper netties rocks", r.CleanedTranscript));
        Assert.Equal(1, _policy.DisableCount);
        Assert.False(_policy.Current.CleanupPass);
    }

    [Fact]
    public async Task A_cleanup_that_times_out_costs_nothing_but_the_polish()
    {
        _policy.Current = _policy.Current with { CleanupPass = true };
        _handler.Respond(HttpStatusCode.OK, Completed).Hang();

        var result = await Transcribe();

        Assert.Equal("cooper netties rocks", result.CleanedTranscript);
    }
}

public sealed class EngineTranscriptionServiceTests : IDisposable
{
    private readonly FakeTimeProvider _time = new();
    private readonly FakePolicySource _policy = new();
    private readonly FakeDictionary _dictionary = new();
    private readonly RecordingHandler _gemini = new();

    public void Dispose() => _gemini.Dispose();

    private EngineTranscriptionService Service(FakeEngine engine, bool hasGeminiKey = true)
    {
        var client = new GeminiClient(new HttpClient(_gemini), () => "k", _time);
        return new EngineTranscriptionService(
            engine, new FakeEncoder(), new GeminiCleanupPass(client, _dictionary, _policy, _time), _policy, _dictionary, () => hasGeminiKey, _time);
    }

    private Task<TranscriptionResult> Transcribe(EngineTranscriptionService service) =>
        Clock.DriveAsync(service.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext(ScreenTerms: ["Spanner"]), CancellationToken.None), _time);

    [Fact]
    public async Task A_400_with_keywords_is_retried_once_without_them()
    {
        _dictionary.Vocabulary.Add("Kubernetes");
        var engine = new FakeEngine().Fail(TranscriptionErrorKind.BadRequest, "bad keyword").Answer("hello");

        var result = await Transcribe(Service(engine));

        Assert.Equal("hello", result.RawTranscript);
        Assert.Equal(2, engine.KeywordsSeen.Count);
        Assert.Equal(["Kubernetes", "Spanner"], engine.KeywordsSeen[0]);
        Assert.Empty(engine.KeywordsSeen[1]);
    }

    [Fact]
    public async Task A_recording_past_the_services_limit_is_not_sent_again_without_keywords()
    {
        _dictionary.Vocabulary.Add("Kubernetes");
        var limit = Assert.Throws<TranscriptionException>(
            () => AudioLimits.CheckDuration(TimeSpan.FromMinutes(11), TranscriptionProvider.Meta));
        var engine = new FakeEngine().Fail(TranscriptionErrorKind.BadRequest, limit.Detail).Answer("never asked");

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Transcribe(Service(engine)));

        Assert.Equal(limit.Detail, error.Detail);
        Assert.Single(engine.KeywordsSeen);
    }

    [Fact]
    public async Task Silence_from_an_engine_that_answers_the_same_twice_is_not_asked_again()
    {
        var onDevice = new FakeEngine { AnswersTheSameTwice = true }.Answer("");
        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Transcribe(Service(onDevice)));
        Assert.Equal(TranscriptionErrorKind.EmptyTranscript, error.Kind);
        Assert.Single(onDevice.KeywordsSeen);

        // A cloud engine is asked once more: its empty answer can be a fluke.
        var cloud = new FakeEngine().Answer("").Answer("hello");
        Assert.Equal("hello", (await Transcribe(Service(cloud))).RawTranscript);
    }

    [Fact]
    public async Task A_failure_from_an_engine_that_answers_the_same_twice_is_not_retried()
    {
        var onDevice = new FakeEngine { AnswersTheSameTwice = true }.Fail(TranscriptionErrorKind.LocalModel).Answer("never asked");

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => Transcribe(Service(onDevice)));

        Assert.Equal(TranscriptionErrorKind.LocalModel, error.Kind);
        Assert.Single(onDevice.KeywordsSeen);
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task A_transcript_the_model_did_not_finish_stays_marked(bool stopsEarly)
    {
        var engine = new FakeEngine { StopsEarly = stopsEarly }.Answer("hello");

        Assert.Equal(stopsEarly, (await Transcribe(Service(engine))).IsPartial);
    }

    [Fact]
    public async Task A_network_blip_is_retried_silently_once()
    {
        var engine = new FakeEngine().Fail(TranscriptionErrorKind.Network).Answer("hello");

        Assert.Equal("hello", (await Transcribe(Service(engine))).RawTranscript);
        Assert.Equal(2, engine.KeywordsSeen.Count);
    }

    [Fact]
    public async Task The_tone_pass_needs_both_the_setting_and_a_gemini_key()
    {
        _policy.Current = _policy.Current with { CleanupPass = true };
        _dictionary.Rules.Add(new ReplacementRule("helo", "hello"));

        var withoutKey = await Transcribe(Service(new FakeEngine().Answer("helo world"), hasGeminiKey: false));
        _gemini.Respond(HttpStatusCode.OK, """{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Helo world."}]}}]}""");
        var withKey = await Transcribe(Service(new FakeEngine().Answer("helo world")));

        Assert.Equal(new TranscriptionResult("helo world", "hello world", "fake-model"), withoutKey);
        Assert.Equal(new TranscriptionResult("helo world", "Hello world.", "fake-model+gemini-3.5-flash-lite"), withKey);
        Assert.Single(_gemini.Requests);
    }

    [Fact]
    public async Task The_router_refuses_a_missing_cloud_service()
    {
        var gemini = Service(new FakeEngine().Answer("from gemini"));
        var openAI = Service(new FakeEngine().Answer("from openai"));

        var router = new RoutingTranscriptionService(
            gemini, new Dictionary<TranscriptionProvider, ITranscriptionService> { [TranscriptionProvider.OpenAI] = openAI });

        var error = await Assert.ThrowsAsync<TranscriptionException>(() => router.TranscribeAsync(
            "x.pcm", TimeSpan.FromSeconds(3), new DictationContext { Provider = TranscriptionProvider.Xai }, CancellationToken.None));
        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        var routed = await Clock.DriveAsync(router.TranscribeAsync(
            "x.pcm", TimeSpan.FromSeconds(3), new DictationContext { Provider = TranscriptionProvider.OpenAI }, CancellationToken.None), _time);
        Assert.Equal("from openai", routed.RawTranscript);
    }

    [Fact]
    public async Task An_on_device_service_missing_from_the_build_never_falls_back_to_the_cloud()
    {
        var engine = new FakeEngine();
        var router = new RoutingTranscriptionService(
            Service(engine), new Dictionary<TranscriptionProvider, ITranscriptionService>());

        var error = await Assert.ThrowsAsync<TranscriptionException>(
            () => router.TranscribeAsync("x.pcm", TimeSpan.FromSeconds(3), new DictationContext { Provider = TranscriptionProvider.Parakeet }, CancellationToken.None));

        Assert.Equal(TranscriptionErrorKind.ModelUnavailable, error.Kind);
        Assert.Empty(engine.KeywordsSeen); // Gemini was never asked
    }

    [Fact]
    public void The_router_lists_what_is_wired_gemini_first()
    {
        var gemini = Service(new FakeEngine().Answer("g"));
        var router = new RoutingTranscriptionService(
            gemini,
            new Dictionary<TranscriptionProvider, ITranscriptionService>
            {
                [TranscriptionProvider.OpenAI] = Service(new FakeEngine().Answer("o")),
                [TranscriptionProvider.Microsoft] = Service(new FakeEngine().Answer("m")),
            });

        Assert.Equal([TranscriptionProvider.Gemini, TranscriptionProvider.Microsoft, TranscriptionProvider.OpenAI], router.Providers);
    }
}
