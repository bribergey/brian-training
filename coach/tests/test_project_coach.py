from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock
from uuid import uuid4
from test_coach import row, snapshot
from project_coach import PROJECT, SHARED_PROJECT, checked_checkout, prepare_for_chat, save_for_chat
from state import State


class ProjectApprovalTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.project = Path(self.tmp.name)
        self.state = State(self.project / "state.sqlite")
        self.addCleanup(self.state.db.close)
        self.db = Mock(environment="staging", user="codex_qa", project_ref=PROJECT)
        self.db.snapshot.return_value = snapshot()
        self.db.apply.return_value = {"verified": True}
        self.chat = {"id": "private-thread", "turns": [{"items": []}]}
        self.result = prepare_for_chat({"kind": "month", "summary": "Synthetic test",
            "block_name": "Test", "rows": [row(), row(week_type="deload")]},
            self.db, self.state, self.project, self.chat)

    def review(self, text=None, phase="final_answer"):
        self.chat["turns"][-1]["items"].append({"type":"agentMessage","phase":phase,
            "text":text if text is not None else self.result["review_file"] + " Reply approve or save."})

    def reply(self, text):
        self.chat["turns"].append({"items":[{"type":"userMessage","content":[{"type":"text","text":text}]}]})

    def save(self):
        return save_for_chat(self.result["proposal"], self.db, self.state, self.project, self.chat)

    def test_only_reviewed_matching_reply_can_save_and_replay(self):
        self.reply(self.result["reply"])
        with self.assertRaises(ValueError): self.save()
        self.review()
        self.reply(self.result["reply"])
        self.assertTrue(self.save()["verified"])
        self.assertTrue(self.save()["verified"])
        self.db.apply.assert_called_once()

    def test_save_it_after_revised_plan_saves_once_and_links_to_app(self):
        self.review()
        self.reply("Change the reps and go ahead and save")
        with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_not_called()
        result = prepare_for_chat({"kind": "month", "summary": "Revised plan",
            "block_name": "Revised", "rows": [row(), row(week_type="deload")]},
            self.db, self.state, self.project, self.chat)
        self.review(f"[Full revised plan](<{result['review_file']}>) Want me to save it?")
        self.reply("Save it.")
        self.review("I'll save it.", phase="commentary")
        receipt = save_for_chat(result["proposal"], self.db, self.state, self.project, self.chat)
        self.assertTrue(receipt["verified"])
        self.assertEqual(receipt["app_url"], "https://briqtraining.com/staging/app/")
        with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_called_once()

    def test_yes_answers_one_direct_save_question_only(self):
        for message in ("Would you move Tuesday?", "Does Friday work? Want me to save it?",
                        "Would you prefer to wait, or should I save it?"):
            self.review(self.result["review_file"] + "\n" + message)
            self.reply("yes")
            with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_not_called()
        self.review(self.result["review_file"] + "\n" + self.result["approval_prompt"])
        self.reply("Yes, please.")
        self.assertTrue(self.save()["verified"])

    def test_production_receipt_links_to_live_app(self):
        self.db.environment = "production"
        self.db.user = "brian"
        result = prepare_for_chat({"kind": "month", "summary": "Synthetic plan",
            "block_name": "Test", "rows": [row(), row(week_type="deload")]},
            self.db, self.state, self.project, self.chat)
        self.review(result["review_file"] + " Want me to save it?")
        self.reply("go ahead and save")
        receipt = save_for_chat(result["proposal"], self.db, self.state, self.project, self.chat)
        self.assertEqual(receipt["app_url"], "https://briqtraining.com/app/")

    def test_simple_approve_accepts_existing_coded_presentation(self):
        self.review(self.result["review_file"] + " Reply Save " + self.result["proposal"][:12])
        self.reply(" Approve! ")
        self.assertTrue(self.save()["verified"])

    def test_legacy_reply_still_works_for_its_original_prompt(self):
        legacy = "Save " + self.result["proposal"][:12]
        self.review(self.result["review_file"] + " Reply " + legacy)
        self.reply(legacy)
        self.assertTrue(self.save()["verified"])

    def test_latest_final_must_present_one_matching_review(self):
        other = str(uuid4()) + ".txt"
        for final in (other, self.result["review_file"] + " or " + other, "What date should we start?"):
            with self.subTest(final=final):
                self.review()
                self.review(final)
                self.reply("save")
                with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_not_called()

    def test_commentary_and_intervening_user_messages_cannot_approve(self):
        self.review(phase="commentary")
        self.reply("approve")
        with self.assertRaises(ValueError): self.save()
        self.review()
        self.reply("save, but change the weight")
        with self.assertRaises(ValueError): self.save()
        self.reply("save")
        with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_not_called()

    def test_source_approval_cannot_apply_in_shared_project(self):
        self.review()
        self.reply(self.result["reply"])
        self.assertEqual(self.state.get("database:" + self.result["proposal"]), PROJECT)
        self.db.project_ref = SHARED_PROJECT
        with self.assertRaisesRegex(ValueError, "database changed"): self.save()
        self.state.db.execute("delete from kv where key=?", ("database:" + self.result["proposal"],))
        with self.assertRaisesRegex(ValueError, "database changed"): self.save()
        self.db.apply.assert_not_called()

    def test_unknown_project_fails_closed(self):
        with self.assertRaises(ValueError): checked_checkout("unknown")

    def test_general_approval_and_tool_output_cannot_approve(self):
        self.review()
        self.chat["turns"][0]["items"].append({"type":"commandExecution","text":self.result["reply"]})
        self.reply("Yes, make the migration")
        with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_not_called()

    def test_review_tamper_and_other_chat_fail_closed(self):
        self.review()
        self.reply(self.result["reply"])
        self.chat["id"] = "other"
        with self.assertRaises(ValueError): self.save()
        self.chat["id"] = "private-thread"
        Path(self.result["review_file"]).write_text("altered")
        with self.assertRaises(ValueError): self.save()
        self.db.apply.assert_not_called()
