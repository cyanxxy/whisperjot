"""Negative controls. Mutate the relation in memory, never the shared fixtures."""

import unittest

import clipboard
import hotkeys
import learning
import live
import settings
from check import Violation, drains, explore, failures, handoff, history, load, reconnect, require, sessions


class Counterexamples(unittest.TestCase):
    def test_settings_publication_and_file_replacement_are_independently_guarded(self):
        with self.assertRaisesRegex(Violation, "lost a published change"):
            settings.verify(explore, require, compare=False)
        with self.assertRaisesRegex(Violation, "rolled back the file"):
            settings.verify(explore, require, latest=False)

    def test_hotkey_ownership_and_timing(self):
        for mutation, reason in [
            ({"swallow_repeat": False}, "echo changed ownership"),
            ({"stale_end": True}, "stale effect"),
            ({"immediate_lock": True}, "early modifier chord locked"),
        ]:
            with self.subTest(reason=reason), self.assertRaisesRegex(Violation, reason):
                hotkeys.check(require, **mutation)

    def test_old_hotkey_counterexamples(self):
        with self.assertRaisesRegex(Violation, "expired tap"):
            hotkeys.timer(explore, require, check_expiry=False)
        with self.assertRaisesRegex(Violation, "Space repeat"):
            hotkeys.combo(explore, require, check_repeat=False)
        with self.assertRaisesRegex(Violation, "repeat escaped"):
            hotkeys.resync(require, preserve=False)

    def test_new_entry_remains_new_when_a_later_fix_updates_it(self):
        with self.assertRaisesRegex(Violation, "lost addition"):
            learning.notice_laws(require, preserve_add=False)

    def test_evidence_expiry_and_decline_are_independent(self):
        with self.assertRaisesRegex(ValueError, "XNX used the wrong spelling threshold"):
            learning.evidence(expire_on_boundary=True)
        with self.assertRaisesRegex(ValueError, "XD left pending evidence"):
            learning.evidence(forget_pending=False)

    def test_clipboard_restoration_requires_the_original_snapshot_and_current_ownership(self):
        for mac in (True, False):
            with self.subTest(mac=mac), self.assertRaisesRegex(ValueError, "AAR restored"):
                clipboard.serial(mac, carry=False)
            with self.subTest(mac=mac), self.assertRaisesRegex(ValueError, "AYR restored"):
                clipboard.serial(mac, check_owner=False)
        with self.assertRaisesRegex(ValueError, "AFR restored"):
            clipboard.serial(False, keep_on_refusal=False)

    def test_end_cannot_bypass_the_send_loop(self):
        with self.assertRaisesRegex(Violation, "end overtakes audio"):
            live.sender(explore, require, jump_queue=True)

    def test_receiver_needs_a_complete_ordered_turn(self):
        for mutation in ("trust_preview", "trust_early", "skip_flush"):
            with self.subTest(mutation=mutation), self.assertRaisesRegex(Violation, "promotion before"):
                live.receiver(explore, require, **{mutation: True})

    def test_unordered_input_transcription_can_promote_a_prefix(self):
        with self.assertRaisesRegex(Violation, "final 1 .*completion .*promote .*before the last final"):
            live.receiver(explore, require, ordered=False)

    def test_live_requires_both_audio_guards(self):
        for guard in ("check_bytes", "check_drop"):
            with self.subTest(guard=guard), self.assertRaisesRegex(Violation, "unsafe"):
                live.promotion(require, **{guard: False})

    def test_cross_session_witnesses(self):
        for guard, harm in [
            ("guard_stop", "accepted A's stop result for B"),
            ("guard_cleanup", "old teardown detached active B"),
            ("read_latest", "lost B's correction"),
            ("honor_delete", "resurrected deleted B"),
            ("defer_upload", "started transcription during shutdown"),
        ]:
            with self.subTest(guard=guard), self.assertRaisesRegex(Violation, harm):
                handoff(load("state-machine"), **{guard: False})

    def test_reconnect_query_before_history_write(self):
        with self.assertRaisesRegex(Violation, "query History .*stranded recording"):
            reconnect(catch_up=False)

    def test_trigger_arrives_during_gate_release(self):
        with self.assertRaisesRegex(Violation, "worker finds busy gate .*stranded recording"):
            reconnect(recheck=False)

    def test_session_accepts_a_late_completion_after_cancel(self):
        table = load("state-machine")
        table["transitions"].append({"from": "cancelled", "on": "transcriptReady", "to": "inserting"})
        with self.assertRaisesRegex(Violation, "hotkeyBegin → (abortAccidental|cancel) → cancelled .*transcriptReady"):
            sessions(table)

    def test_partial_words_lose_their_recording(self):
        rows = load("retention")
        row = next(r for r in rows["cases"] if r["isPartial"] and r["audioRetentionDays"] == -1)
        row["finishPurges"] = True
        with self.assertRaisesRegex(Violation, "finishPurges"):
            history(load("recovery"), rows)

    def test_recovery_spends_a_second_upload(self):
        table = load("recovery")
        row = next(r for r in table["triage"] if r["disposition"] == "manualRetry")
        row["disposition"] = "autoTranscribe"
        with self.assertRaisesRegex(Violation, "autoTranscribe"):
            history(table, load("retention"))

    def test_lost_signal(self):
        table = load("drain-triggers")
        table["drains"][-1]["expect"].pop()
        with self.assertRaisesRegex(Violation, "lost or reordered trigger"):
            drains(table)

    def test_permanent_failure_becomes_transient(self):
        retry = load("retry-disposition")
        row = next(r for r in retry["cases"] if r["error"]["kind"] == "badRequest")
        row["expect"]["disposition"] = "transient"
        with self.assertRaisesRegex(Violation, "badRequest"):
            failures(load("failure-mapping"), retry, load("drain-triggers"))


if __name__ == "__main__":
    unittest.main()
