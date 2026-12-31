#!/bin/bash
# Mac-only proofs and implementation replays. Keep Swift test hosts serial.
set -euo pipefail
cd "$(dirname "$0")/.."
unset JOT_WRITE_VECTORS JOT_E2E JOT_E2E_CAF JOT_VERIFY
traces="$(mktemp -d "${TMPDIR:-/tmp}/jot-dictation.XXXXXX")"
trap 'rm -rf "$traces"' EXIT
export JOT_DICTATION_PROOFS="$traces/cases.json"
python3 -m verification.session.check_lean
python3 -m verification.hud.check_lean
python3 -m verification.dictation.check_lean "$JOT_DICTATION_PROOFS"
export JOT_RELIABILITY_PROOFS="$traces/reliability.json"
python3 -m verification.reliability.check_lean "$JOT_RELIABILITY_PROOFS"
export JOT_LIFECYCLE_CASES="$traces/lifecycle"
python3 -m verification.lifecycle.check_lean "$JOT_LIFECYCLE_CASES"
export JOT_SELECTION_CASES="$traces/selection.json"
python3 -m verification.selection.check_lean "$JOT_SELECTION_CASES"
python3 -m verification.turn.check
python3 -m verification.hud.mac
python3 -m verification.dictation.editor
python3 -m verification.timing.mac
python3 verification/startup/probe.py
python3 verification/ownership/mac.py
python3 -m verification.playback.mac
python3 verification/screen/mac.py
python3 verification/runtime/mac.py
python3 verification/watchdog/check.py
python3 verification/watchdog/pool.py
suites='DictationProofVerificationTests|SharedVector|LiveFallbackTests|MenuBarStatusTests'
suites+='|DictionaryCasingTests|DictionaryLearningTests|ReplacementEngineTests|DictationCoordinatorTests'
suites+='|testCaptureHandoffForEveryStateTriple|SpeechDecisionVerificationTests|EmptyTranscriptSecondChanceTests'
suites+='|ReliabilityProofVerificationTests|DestinationVerificationTests|CoordinatorVerificationTests'
suites+='|ReconciliationVerificationTests|DeletionVerificationTests|RetryQueueTests|RecoveryScannerTests'
suites+='|WaitingRecordingsTests|InsertionCoordinatorTests|PresentationVerificationTests|LearningVerificationTests'
suites+='|testRingConservesBytesAndDrainsInOrder|testLiveTranscriptRequiresTheEntireRecording'
suites+='|testSecureInputAtEachInsertionCheckpoint'
suites+='|LifecycleVerificationTests|TimingVerificationTests|ContinuationVerificationTests|InteractionContinuationTests'
suites+='|HintVerificationTests|GeminiVocabularyFallbackTests|GeminiErrorMappingTests|AudioLimitsTests'
suites+='|HotkeyVerificationTests|HotkeyProcessorTests|HotkeyRouterTests|HotkeySessionSyncTests|SleepVerificationTests'
suites+='|ClipboardVerificationTests|PasteRaceTests|PasteInserterTests|PasteAwaitingReadTests|LiveTranscriptionSessionTests'
suites+='|LiveVerificationTests|LiveFinishTests|ScreenVerificationTests|ScreenVocabularyTests'
suites+='|HistoryActionVerificationTests|RepasteVerificationTests|StartupVerificationTests|FormattingSettingsMigrationTests'
suites+='|OnboardingPolicyTests|AccessibilityTrustTests'
suites+='|TranscriptionTargetTests|ProviderContractVerificationTests|OpenRouterPolicyTests|GeminiBatchContractTests'
suites+='|TinyASREngineTests|TinyASRInstallerTests'
suites+='|ModelIdentityVerificationTests|DownloadVerificationTests|DownloadOwnershipVerificationTests'
suites+='|MicrophoneCheckTests|AudioInputDevicesTests'
suites+='|ServiceSelectionTests|ServiceMonitorTests|CredentialSaveTests|HistoryProtectionVerificationTests'
suites+='|SetupStartupVerificationTests|LocalTurn|OpeningAudioTests|ParakeetCoverageTests'
suites+='|ParakeetOfflineVerificationTests|EndToEndDictationTests|SpeechGateTests'
suites+='|WatchdogVerificationTests|CaptureVerificationTests|TranscriptVerificationTests|EncodingVerificationTests|EvidenceVerificationTests'
export JOT_HISTORY_RULES JOT_PASTE_COMMANDS JOT_PASTE_CASES JOT_SEARCH_CASES JOT_SCREEN_CASES
JOT_HISTORY_RULES="$(python3 verification/history/mac.py)"
JOT_PASTE_COMMANDS="$(python3 verification/repaste/mac.py)"
JOT_PASTE_CASES="$(python3 verification/repaste/cases.py)"
JOT_SEARCH_CASES="$(python3 verification/repaste/cases.py search)"
JOT_SCREEN_CASES="$(python3 verification/screen/cases.py)"
export JOT_DOWNLOAD_CASES="$traces/pieces"
export JOT_EVIDENCE_CASES="$traces/evidence.json"
python3 verification/downloads/cases.py > "$JOT_DOWNLOAD_CASES"
python3 verification/evidence/cases.py > "$JOT_EVIDENCE_CASES"
export JOT_INTERACTION_CASES="$traces/interactions"
export JOT_HINT_CASES="$traces/hints"
export JOT_HOTKEY_CASES="$traces/keys"
python3 verification/continuation/cases.py > "$JOT_INTERACTION_CASES"
python3 verification/hints/cases.py > "$JOT_HINT_CASES"
python3 verification/hotkeys.py --mac > "$JOT_HOTKEY_CASES"
export JOT_CLIPBOARD_CASES JOT_SLEEP_RULE
JOT_CLIPBOARD_CASES="$(python3 verification/clipboard.py)"
JOT_SLEEP_RULE="$(python3 verification/sleep/mac.py)"
export JOT_EDIT_CASES JOT_REINDEX_CASES JOT_FIX_DISPLAY JOT_PILL_CASES JOT_LEARNING_CASES JOT_NOTICE_CASES
JOT_EDIT_CASES="$(python3 verification/deletion/cases.py)"
JOT_REINDEX_CASES="$(python3 verification/reconciliation/cases.py)"
JOT_FIX_DISPLAY="$(python3 verification/deletion/mac.py)"
JOT_PILL_CASES="$(python3 verification/presentation/mac.py)"
JOT_LEARNING_CASES="$(python3 verification/learning.py)"
JOT_NOTICE_CASES="$(python3 verification/learning.py notices)"
export JOT_SPEECH_CASES
JOT_SPEECH_CASES="$(python3 verification/speech/cases.py)"
JOT_VERIFY=1 ./macos/scripts/test.sh --filter "$suites"
python3 verification/watchdog/decoding.py --source
