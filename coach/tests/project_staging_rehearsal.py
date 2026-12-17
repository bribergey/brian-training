"""Exercise the Codex presentation/approval/save path against the reserved staging athlete."""
import argparse
import json
from datetime import date,timedelta
from pathlib import Path
import tempfile
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from data import literal
from planning import template_contract
from project_coach import SHARED_PROJECT, LinkedDatabase, prepare_for_chat, save_for_chat
from state import State


def rehearse(project_ref=None):
    db=LinkedDatabase("staging", project_ref)
    original=db.snapshot()
    live=LinkedDatabase("production", project_ref)
    brian=live.snapshot()["fingerprint"]
    today=date.today()
    last=max(date.fromisoformat(r['scheduled_date']) for r in original["data"]["program"] if r.get("scheduled_date"))
    start=max(today,last)+timedelta(days=7)
    contract={"scheme":"straight","reps":"5","effort":"Synthetic effort","progression":"QA only",
              "fallback":"QA only","rationale":"Synthetic staging test."}
    initial=[r for r in original["data"]["monthly_program"] if r["status"]=="current"]
    if not initial: raise ValueError("Staging fixture has no current month")
    days=sorted({r["day"] for r in initial if r["week_type"]=="normal"})
    props=[]
    with tempfile.TemporaryDirectory() as tmp:
        project=Path(tmp)
        state=State(project/"state.sqlite")
        chat={"id":"synthetic-acceptance-test","turns":[{"items":[]}]}
        def present(args):
            result=prepare_for_chat(args,db,state,project,chat)
            plan=state.load_proposal(result["proposal"])["payload"]
            props.append(plan)
            chat["turns"].append({"items":[{"type":"agentMessage","phase":"final_answer",
                "text":result["review_file"]+" • Reply approve or save."}]})
            reply = {"month": "save", "week": "approve", "adjustment": "Save it."}[plan["kind"]]
            chat["turns"].append({"items":[{"type":"userMessage","content":[{"type":"text","text":reply}]}]})
            return plan
        def save(plan):
            receipt=save_for_chat(plan["id"],db,state,project,chat)
            assert receipt["verified"] and receipt["row_count"]==len(plan["rows"])
            assert receipt["app_url"] == "https://briqtraining.com/staging/app/"
            assert save_for_chat(plan["id"],db,state,project,chat)==receipt
        try:
            rows=[]
            for week_type in ("normal","deload"):
                for day in days:
                    rows.append({"week_type":week_type,"day":day,"order_index":0,"exercise":"Barbell bench press",
                        "session_label":"QA Chest","superset_group":None,"sets":1,"reps":"5","weight":25,
                        "rest":"2:00","suggested_sets":[{"set":1,"reps":"5","weight":25,"rest":"2:00"}],
                        "contract":contract.copy()})
            month=present({"kind":"month","block_name":"Codex staging rehearsal","summary":"Synthetic QA","rows":rows})
            save(month)
            normal=[r for r in month["rows"] if r["week_type"]=="normal"]
            rows=[{**r,"reps":"5","rest":"2:00","suggested_sets":template_contract(r)["suggested_sets"],
                   "scheme":"straight","coach_notes":"Synthetic staging exercise only.","evidence":"No direct prior evidence; QA fixture."} for r in normal]
            week=present({"kind":"week","start_date":start.isoformat(),"summary":"Synthetic QA week","rows":rows})
            save(week)
            row={**week["rows"][0],"suggested_sets":[{"set":1,"reps":"5","weight":30,"rest":"2:00"}],"weight":30,
                 "scheme":"straight","evidence":"No direct prior evidence; QA fixture.","change_reason":"Synthetic adjustment"}
            adjustment=present({"kind":"adjustment","summary":"Synthetic QA adjustment","rows":[row]})
            save(adjustment)
        finally:
            month_ids=[r["id"] for p in props if p["kind"]=="month" for r in p["rows"]]
            week_ids=[r["id"] for p in props if p["kind"]=="week" for r in p["rows"]]
            cleanup=[]
            for table,ids in (("monthly_program_staging",month_ids),("program_staging",week_ids)):
                if ids: cleanup.append("delete from training."+table+" where user_id='codex_qa' and id in ("+
                                       ",".join(literal(i)+"::uuid" for i in ids)+");")
            if month_ids:
                cleanup.append("update training.monthly_program_staging set status='current' where user_id='codex_qa' and status='archived' and id in ("+
                               ",".join(literal(r["id"])+"::uuid" for r in initial)+");")
            if cleanup: db.query("begin; "+" ".join(cleanup)+" commit; select true as restored;",readonly=False)
        assert original["fingerprint"]==db.snapshot()["fingerprint"]
        assert brian==live.snapshot()["fingerprint"]
        print("Month, week and adjustment saved and read back. Three receipt replays passed. QA fixture restored and Brian fingerprint unchanged.")


if __name__=="__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--shared", action="store_true", help="Test only the QA athlete on Lost Plate Apps")
    rehearse(SHARED_PROJECT if parser.parse_args().shared else None)
