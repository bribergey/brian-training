"""Reviewed plans and authenticated Codex chat approvals for the private coach."""
import argparse
from datetime import datetime
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import uuid
from zoneinfo import ZoneInfo

from data import Database, PROJECT
from planning import calendar, prepare, render_proposal
from project_chat import current_chat
from state import State
from approvals import approve_plan

PROJECT_FOLDER = Path.home() / "Projects/Brian Workout Coach"
LINKED_CHECKOUT = Path.home() / "Projects/Brian Training"
PRIVATE_RUNTIME = Path.home() / ".local/share/briq-project-coach"


SHARED_PROJECT = "qqrnhowpzecmmibztgul"
PROJECT_CHECKOUTS = {PROJECT: LINKED_CHECKOUT, SHARED_PROJECT: PRIVATE_RUNTIME / "shared-db"}


def active_project_ref():
    return (PRIVATE_RUNTIME / "active-project").read_text().strip()


def checked_checkout(project_ref):
    checkout = PROJECT_CHECKOUTS.get(project_ref)
    if checkout is None or (checkout / "supabase/.temp/project-ref").read_text().strip() != project_ref:
        raise ValueError("The linked database does not match the configured training project.")
    return checkout


class LinkedDatabase(Database):
    def __init__(self, environment, project_ref=None):
        super().__init__(None, environment)
        self.project_ref = active_project_ref() if project_ref is None else project_ref

    def query(self, sql, readonly=True):
        checkout = checked_checkout(self.project_ref)
        with tempfile.NamedTemporaryFile(mode="w", suffix=".sql") as statement:
            statement.write(sql)
            statement.flush()
            result = subprocess.run(
                ["supabase", "db", "query", "--linked", "-o", "json", "--file", statement.name],
                cwd=checkout, capture_output=True, timeout=120,
            )
        if result.returncode:
            for reason in ("STALE_PROPOSAL", "ALREADY_LOGGED", "DUPLICATE_SESSION", "VERIFY_FAILED"):
                if reason.encode() in result.stderr + result.stdout:
                    raise ValueError(reason + ": refresh the plan before saving.")
            raise ValueError("Database response unavailable. Retry the same proposal to verify its receipt.")
        return json.loads(result.stdout)["rows"]


def review_text(plan):
    archive = ""
    if plan["kind"] == "month":
        archive = f"\nSaving archives the current rows of month {plan['previous_month']} for this athlete.\n"
    return (render_proposal(plan) + "\n" + archive + "\nExact app fields\n\n"
            + json.dumps(plan["rows"], ensure_ascii=False, sort_keys=True, indent=2) + "\n")


def review_file(project, proposal_id):
    return project / "private" / "reviews" / (str(uuid.UUID(proposal_id)) + ".txt")


REVIEW_FILENAME = re.compile(r"\b[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\.txt\b", re.IGNORECASE)
SAVE_QUESTION = re.compile(
    r"(?:^|[.!)]\s+)(?:do you want me to|want me to|should i|would you like me to) "
    r"save (?:it|this(?: plan| week| workout)?)\?", re.IGNORECASE | re.MULTILINE,
)
APPROVAL_REPLIES = {
    "approve", "approve it", "save", "save it", "yes, save it",
    "go ahead and save", "go ahead and save it",
}


def authorized_reply(thread, plan, path):
    """Bind the latest user reply to the single review in the preceding Coach final."""
    presentation = ""
    authorized = False
    for turn in thread["turns"]:
        for item in turn["items"]:
            if item["type"] == "agentMessage" and item.get("phase") in (None, "final_answer"):
                presentation = item.get("text", "")
            elif item["type"] == "userMessage":
                parts = item["content"]
                reply = ""
                if len(parts) == 1 and parts[0]["type"] == "text":
                    reply = parts[0].get("text", "").strip().casefold().rstrip(".!")
                reviews = set(REVIEW_FILENAME.findall(presentation))
                # Previously presented reviews may still have the old coded prompt.
                legacy_reply = "save " + plan["id"][:12]
                direct_yes = (reply in {"yes", "yes please", "yes, please"}
                              and presentation.count("?") == 1
                              and SAVE_QUESTION.search(presentation) is not None)
                authorized = reviews == {path.name} and (
                    reply in APPROVAL_REPLIES or direct_yes or
                    (reply == legacy_reply and legacy_reply in presentation.casefold())
                )
                presentation = ""
    return authorized


def prepare_for_chat(args, db, state, project, thread):
    plan = prepare(db.snapshot(), args, db.user, db.environment, datetime.now(ZoneInfo("Asia/Shanghai")).date())
    path = review_file(project, plan["id"])
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.open("x") as review:
        review.write(review_text(plan))
    state.proposal(plan)
    state.set("database:" + plan["id"], db.project_ref)
    state.set("chat:" + plan["id"], thread["id"])
    state.proposal_status(plan["id"], "presented")
    return {"proposal": plan["id"], "review_file": str(path), "reply": "Save",
            "approval_prompt": "Want me to save it?",
            "environment": db.environment, "rows": len(plan["rows"])}


def save_for_chat(proposal_id, db, state, project, thread):
    path = review_file(project, proposal_id)
    plan = state.load_proposal(proposal_id)["payload"]
    # Proposals created before project binding all belong to the dedicated database.
    if state.get("database:" + proposal_id, PROJECT) != db.project_ref:
        raise ValueError("The training database changed. Prepare a fresh plan on the current database.")
    if state.get("chat:" + proposal_id) != thread["id"]:
        raise ValueError("This proposal belongs to another chat.")
    if path.read_text() != review_text(plan):
        raise ValueError("Review content changed. Prepare and present a fresh proposal.")
    if not authorized_reply(thread, plan, path):
        raise ValueError("Present the exact review file and wait for Brian's matching reply in this chat.")
    receipt = approve_plan(state, db, proposal_id, writes_enabled=True)
    app_path = "app/" if db.environment == "production" else "staging/app/"
    return {**receipt, "app_url": "https://briqtraining.com/" + app_path}


def main():
    parser = argparse.ArgumentParser()
    subs = parser.add_subparsers(dest="action", required=True)
    subs.add_parser("prepare").add_argument("input", type=Path)
    subs.add_parser("save").add_argument("proposal_id")
    subs.add_parser("history")
    subs.add_parser("calendar").add_argument("start_date")
    args = parser.parse_args()
    os.umask(0o077)
    project = PROJECT_FOLDER
    if Path.cwd().resolve() != project.resolve():
        raise ValueError("Run the coach from its private project.")
    PRIVATE_RUNTIME.mkdir(mode=0o700, parents=True, exist_ok=True)
    state_file = PRIVATE_RUNTIME / "proposals.sqlite"
    with (PRIVATE_RUNTIME / "project.lock").open("a") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        state = State(state_file)
        db = LinkedDatabase("production")
        if args.action == "calendar":
            result = calendar(db.snapshot()["data"], args.start_date)
        elif args.action == "history":
            rows = state.db.execute("select payload from proposals where status='applied' order by created,rowid")
            evidence = {}
            for (payload,) in rows:
                evidence.update(json.loads(payload).get("coaching_evidence", {}))
            result = {"applied_row_evidence": evidence}
        else:
            thread = current_chat(project)
            if args.action == "prepare":
                result = prepare_for_chat(json.loads(args.input.read_text()), db, state, project, thread)
            else:
                result = save_for_chat(args.proposal_id, db, state, project, thread)
        print(json.dumps(result, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as error:
        sys.exit(str(error) if type(error) is ValueError else "Coach action could not be verified.")
