"""Read only the current Codex chat through the local desktop app-server."""
import json
import os
from pathlib import Path
import queue
import subprocess
import threading
import time
import uuid

BINARY = Path("/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex")


def current_chat(project):
    thread_id = str(uuid.UUID(os.environ.get("CODEX_THREAD_ID", "")))
    process = subprocess.Popen(
        [str(BINARY), "app-server", "--stdio"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, text=True, bufsize=1,
    )
    messages = queue.Queue()

    def read():
        try:
            for line in process.stdout:
                messages.put(json.loads(line))
        finally:
            messages.put(None)

    def request(serial, method, params):
        process.stdin.write(json.dumps({"id": serial, "method": method, "params": params}) + "\n")
        process.stdin.flush()
        deadline = time.monotonic() + 25
        while time.monotonic() < deadline:
            try:
                msg = messages.get(timeout=max(0.01, deadline - time.monotonic()))
            except queue.Empty:
                break
            if msg is None:
                break
            if msg.get("id") == serial and "method" not in msg:
                if "error" in msg:
                    break
                return msg["result"]
        raise ValueError("Codex could not verify the current chat.")

    threading.Thread(target=read, daemon=True).start()
    try:
        request(1, "initialize", {"clientInfo": {"name": "briq_project_coach", "version": "1"}})
        thread = request(2, "thread/read", {"threadId": thread_id, "includeTurns": True})["thread"]
        if (thread["id"] != thread_id or thread.get("source") != "vscode"
                or Path(thread["cwd"]).resolve() != project.resolve()):
            raise ValueError("Open the private Workout Coach project in Codex to review this plan.")
        return thread
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
