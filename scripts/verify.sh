#!/bin/bash
# Check finite models, symbolic obligations and both implementations.
# Run on a Mac with the project toolchains, Python 3.9+ and uv or Z3Py.
set -eu
cd "$(dirname "$0")/.."
unset JOT_WRITE_VECTORS JOT_E2E JOT_E2E_CAF JOT_EXIT_MODE JOT_EXIT_FRAMES JOT_EXIT_ROOT JOT_EXIT_CLOSE JOT_EXIT_COUNT
dotnet="$(command -v dotnet || true)"
if [[ -z "$dotnet" ]]; then dotnet="$HOME/.dotnet/dotnet"; fi
if [[ ! -x "$dotnet" ]]; then echo "Missing .NET 10 SDK" >&2; exit 1; fi

# Keep going after a violation so an independent failure is still visible.
result=0
python3 verification/test_check.py || result=1
python3 verification/check.py || result=1
python3 verification/startup/probe.py || result=1
python3 -m verification.preferences.mac || result=1
python3 -m verification.preferences.windows || result=1
python3 -m verification.preferences.check || result=1
python3 verification/ownership/mac.py || result=1
python3 verification/ownership/windows.py || result=1
python3 verification/capture/check.py || result=1
python3 verification/watchdog/check.py || result=1
python3 verification/watchdog/pool.py || result=1
python3 -m verification.turn.check || result=1
python3 verification/capture/probe.py || result=1
python3 -m verification.reopen.probe || result=1
python3 verification/reopen/check.py || result=1
python3 verification/headless/check.py || result=1
python3 verification/headless/probe.py || result=1
JOT_SLEEP_RULE="$(python3 verification/sleep/mac.py)" || result=1
export JOT_SLEEP_RULE
python3 verification/sleep/check.py || result=1
python3 verification/sleep/windows.py || result=1
JOT_HISTORY_RULES="$(python3 verification/history/mac.py)" || result=1
export JOT_HISTORY_RULES
python3 verification/history/windows.py || result=1
python3 verification/playback/model.py || result=1
python3 -m verification.playback.mac || result=1
python3 verification/deletion/writer.py || result=1
python3 verification/reconciliation/check.py || result=1
JOT_FIX_DISPLAY="$(python3 verification/deletion/mac.py)" || result=1
JOT_EDIT_CASES="$(python3 verification/deletion/cases.py)" || result=1
export JOT_FIX_DISPLAY JOT_EDIT_CASES
JOT_REINDEX_CASES="$(python3 verification/reconciliation/cases.py)" || result=1
export JOT_REINDEX_CASES
JOT_PASTE_COMMANDS="$(python3 verification/repaste/mac.py)" || result=1
JOT_PASTE_CASES="$(python3 verification/repaste/cases.py)" || result=1
JOT_SEARCH_CASES="$(python3 verification/repaste/cases.py search)" || result=1
export JOT_PASTE_COMMANDS JOT_PASTE_CASES JOT_SEARCH_CASES
JOT_PILL_CASES="$(python3 verification/presentation/mac.py)" || result=1
export JOT_PILL_CASES
python3 verification/presentation/check.py || result=1
python3 verification/presentation/windows.py || result=1
python3 verification/hud/controls.py || result=1
python3 -m verification.hud.check_lean || result=1
python3 -m verification.session.check_lean || result=1
python3 -m verification.hud.mac || result=1
python3 -m verification.dictation.editor || result=1
python3 -m verification.hud.windows || result=1
python3 verification/typing/windows.py || result=1
python3 verification/screen/mac.py || result=1
JOT_SCREEN_CASES="$(python3 verification/screen/cases.py)" || result=1
export JOT_SCREEN_CASES
python3 verification/downloads/check.py || result=1
python3 verification/runtime/check.py || result=1
python3 verification/runtime/mac.py || result=1
python3 verification/runtime/windows.py || result=1
if python3 -c 'import z3, sys; sys.exit(z3.get_version_string() != "4.16.0")' 2>/dev/null; then
    prover=(python3)
elif command -v uv >/dev/null; then
    prover=(uv run --no-project --python "$(command -v python3)" --with z3-solver==4.16.0.0 python)
else
    echo "Missing proof tool. Install uv or z3-solver==4.16.0.0 in the active Python environment." >&2
    prover=(false)
    result=1
fi
"${prover[@]}" verification/audio/prove.py || result=1
"${prover[@]}" -m verification.capture.induction || result=1
"${prover[@]}" -m verification.speech.prove || result=1
"${prover[@]}" -m verification.history.prove || result=1
"${prover[@]}" -m verification.typing.prove || result=1
"${prover[@]}" -m verification.text.prove || result=1
"${prover[@]}" -m verification.downloads.prove || result=1
"${prover[@]}" -m verification.encoding.prove || result=1
"${prover[@]}" -m verification.continuation.prove || result=1
"${prover[@]}" -m verification.hints.prove || result=1
"${prover[@]}" -m verification.transcription.authorization || result=1
"${prover[@]}" -m verification.screen.prove || result=1
"${prover[@]}" -m verification.portability.prove || result=1
"${prover[@]}" -m verification.deletion.prove || result=1
"${prover[@]}" -m verification.ownership.prove || result=1
"${prover[@]}" -m verification.models.prove || result=1
"${prover[@]}" -m verification.repaste.prove || result=1
"${prover[@]}" -m verification.evidence.prove || result=1
"${prover[@]}" -m verification.durability.prove || result=1
"${prover[@]}" -m verification.mixing.prove || result=1
"${prover[@]}" -m verification.watchdog.prove || result=1
"${prover[@]}" -m verification.reopen.prove || result=1
"${prover[@]}" -m verification.hud.prove || result=1
"${prover[@]}" -m verification.preferences.prove || result=1
"${prover[@]}" -m verification.reconciliation.prove || result=1
"${prover[@]}" -m verification.playback.prove || result=1
python3 -m verification.replies.check || result=1
"${prover[@]}" -m verification.replies.prove || result=1
python3 -m verification.timing.check || result=1
python3 -m verification.timing.mac || result=1
"${prover[@]}" -m verification.timing.prove || result=1
JOT_SPEECH_CASES="$(python3 verification/speech/cases.py)" || result=1
export JOT_SPEECH_CASES
JOT_CLIP_CASES="$(python3 verification/audio/cases.py)" || result=1
export JOT_CLIP_CASES
JOT_CLIPBOARD_CASES="$(python3 verification/clipboard.py)" || result=1
JOT_LEARNING_CASES="$(python3 verification/learning.py)" || result=1
JOT_NOTICE_CASES="$(python3 verification/learning.py notices)" || result=1
export JOT_CLIPBOARD_CASES JOT_LEARNING_CASES JOT_NOTICE_CASES
# Large trace sets travel in temporary files rather than the environment.
traces="$(mktemp -d "${TMPDIR:-/tmp}/jot-traces.XXXXXX")"
trap 'rm -rf "$traces"' EXIT
export JOT_DICTATION_PROOFS="$traces/dictation.json"
python3 -m verification.dictation.check_lean "$JOT_DICTATION_PROOFS" || result=1
export JOT_RELIABILITY_PROOFS="$traces/reliability.json"
python3 -m verification.reliability.check_lean "$JOT_RELIABILITY_PROOFS" || result=1
export JOT_LIFECYCLE_CASES="$traces/lifecycle"
python3 -m verification.lifecycle.check_lean "$JOT_LIFECYCLE_CASES" || result=1
export JOT_SELECTION_CASES="$traces/selection.json"
python3 -m verification.selection.check_lean "$JOT_SELECTION_CASES" || result=1
# Export on Windows first. The Swift suite imports those files and writes
# its own, which the final Windows suite imports in the other direction.
export JOT_CSV_DIR="$traces"
export JOT_VENDOR_CASES="$traces/vendors"
python3 verification/replies/cases.py "$JOT_VENDOR_CASES" || result=1
python3 verification/portability/cases.py generate "$JOT_CSV_DIR" || result=1
(
    cd windows
    "$dotnet" test --project tests/WhisperJot.Core.Tests --explicit on \
        --filter-class '*DictionaryExportTests' --minimum-expected-tests 1
) || result=1
export JOT_EVIDENCE_CASES="$traces/evidence.json"
python3 verification/evidence/cases.py > "$JOT_EVIDENCE_CASES" || result=1
export JOT_MODEL_CASES="$traces/models"
python3 verification/models/cases.py "$JOT_MODEL_CASES" || result=1
python3 verification/models/windows.py "$JOT_MODEL_CASES" || result=1
export JOT_HOTKEY_CASES="$traces/keys"
export JOT_DOWNLOAD_CASES="$traces/pieces"
export JOT_INTERACTION_CASES="$traces/interactions"
export JOT_HINT_CASES="$traces/hints"
python3 verification/hints/cases.py > "$JOT_HINT_CASES" || result=1
python3 verification/continuation/cases.py > "$JOT_INTERACTION_CASES" || result=1
python3 verification/downloads/cases.py > "$JOT_DOWNLOAD_CASES" || result=1
python3 verification/hotkeys.py > "$JOT_HOTKEY_CASES" || result=1
# The exit workers use the compiled test bundle directly. Build first so
# a stale binary cannot stand in for the current capture implementation.
if env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.bareRepository GIT_CONFIG_VALUE_0=all \
    swift build --build-tests --package-path macos/JotCore; then
    python3 verification/watchdog/decoding.py --source || result=1
    python3 -m verification.replies.mac || result=1
    python3 -m verification.durability.processes mac || result=1
    python3 -m verification.durability.delivery || result=1
else
    result=1
fi
python3 -m verification.durability.processes windows || result=1
swift_filter='VerificationTests|SharedVector|WaitingRecordingsTests|LiveFinishTests|LiveTranscriptionSessionTests|LiveFallbackTests|ParakeetLiveTests|PCMSinkTests'
swift_filter+='|InsertionCoordinatorTests|PasteInserterTests|PasteAwaitingReadTests|SystemPasteboardPromiseTests|PasteRaceTests'
swift_filter+='|EditLearnerTests|EditLearningCoordinatorTests|DictionaryLearningTests|DictionaryCasingTests|AXReadBackTests'
swift_filter+='|HotkeyProcessorTests|HotkeyRouterTests|HotkeySessionSyncTests'
swift_filter+='|MenuBarStatusTests|OnboardingPolicyTests|AccessibilityTrustTests|UpdateFeedTests|FormattingSettingsMigrationTests|SettingsLiveUpdateTests'
swift_filter+='|GGUFEngineTests|RetryQueueTests|RecoveryScannerTests|HistoryReconciliationTests|HistoryStoreTests'
swift_filter+='|SpeechGateTests|NoiseFloorEstimatorTests|AudioLevelCurveTests|DictationCoordinatorTests'
swift_filter+='|TranscriptDiffTests|LocalTranscriptHygieneTests|ReplacementEngineTests|CleanupEvalTests'
swift_filter+='|GGUFDownloaderTests|GGUFHeaderTests|ModelDownloadsTests'
swift_filter+='|AudioLimitsTests|MetaTranscriptionTests|TranscriptionEngineTests|InteractionContinuationTests|TranscriptionConfigTests'
swift_filter+='|GeminiVocabularyFallbackTests|EmptyTranscriptSecondChanceTests|SpokenLanguagesTests|ScreenVocabularyTests'
swift_filter+='|MicrophoneCheckTests|AudioInputDevicesTests'
swift_filter+='|ServiceSelectionTests|ServiceMonitorTests|CredentialSaveTests|TranscriptionTargetTests'
swift_filter+='|LocalTurn|OpeningAudioTests|ParakeetCoverageTests|EndToEndDictationTests'
swift_filter+='|TimeoutPolicyTests|AudioMeteringTests|CaptureLifecycleTests|WarmGraphCheckTests|FirstBufferWatchdogTests'
python3 verification/hotkeys.py --mac > "$traces/mac-keys" || result=1
JOT_HOTKEY_CASES="$traces/mac-keys" JOT_VERIFY=1 ./macos/scripts/test.sh --filter "$swift_filter" || result=1
(
    cd windows
    "$dotnet" test --project tests/WhisperJot.Core.Tests --explicit on \
        --filter-class '*VerificationTests' '*DictationStateMachineTests' '*HistoryVectorTests' '*DestinationTests' \
        '*TranscriptionVectorTests' '*WaitingRecordingsTests' '*FlacEncoderTests' '*PcmFileWriterTests' \
        '*ClipboardPasterTests' '*RestoreRaceTests' '*EditLearningCoordinatorTests' '*LearningVectorTests' \
        '*LearnedNoticeTests' '*DictionaryStoreTests' '*HotkeyProcessorTests' '*HotkeyRouterTests' \
        '*HotkeyKeyboardTests' '*HotkeySessionSyncTests' '*SettingsStoreTests' '*LongClipTests' \
        '*LocalModelEngineTests' '*RetryQueueTests' '*RecoveryScannerTests' '*HistoryReconciliationTests' '*HistoryStoreTests' \
        '*SpeechGateTests' '*NoiseFloorEstimatorTests' '*AudioLevelCurveTests' '*DictationCoordinatorTests' \
        '*TranscriptionRetryTests' '*SpokenLanguagesTests' '*DataFolderLockTests' '*LocalModelChoiceTests' \
        '*RowSyncTests' '*HistoryRowPresenterTests' '*DictionaryPresenterTests' \
        '*SpringTests' '*MeterMotionTests' '*PillPresenterTests' '*TrayStatusTests' '*BackgroundNoticesTests' '*EarconCuesTests' \
        '*InsertionCoordinatorTests' '*ValidationGateTests' '*ReplacementEngineTests' '*CleanupEvalTests' \
        '*PromptV1Tests' '*EngineTranscriptionServiceTests' '*GgufDownloaderTests' '*ModelDownloadsTests' '*ImportedModelsTests' \
        '*GpuGuardTests' '*GpuHealthTests' '*VulkanLayersTests' '*AudioLimitsTests' '*VendorEngineTests' '*EngineHttpTests' \
        '*GeminiClientTests' '*GeminiTranscriptionServiceTests' --minimum-expected-tests 1000
) || result=1
python3 verification/portability/cases.py check "$JOT_CSV_DIR" || result=1
exit "$result"
