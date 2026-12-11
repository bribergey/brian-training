from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock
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

    def review(self):
        self.chat["turns"][-1]["items"].append({"type":"agentMessage","phase":"final_answer",
            "text":self.result["review_file"] + " • " + self.result["reply"]})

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
