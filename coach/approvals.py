"""Validate and apply an exact, previously presented workout proposal."""
import hashlib
import json
import time


def approve_plan(state, db, proposal_id, writes_enabled):
    stored=state.load_proposal(proposal_id)
    if stored['status']=='applied':return stored['receipt']
    if stored['status'] not in ('presented','approved'):
        raise ValueError('This draft was not presented, was replaced, or was declined. Ask for a fresh proposal.')
    if stored['status']=='presented' and time.time()-stored['created']>48*3600:
        raise ValueError('This proposal expired. Ask Coach to refresh it.')
    if not writes_enabled:raise ValueError('Workout writes are not enabled yet.')
    p=stored['payload'];digest=p.pop('digest')
    if hashlib.sha256(json.dumps(p,sort_keys=True,allow_nan=False).encode()).hexdigest()!=digest:
        raise ValueError('Proposal integrity check failed')
    p['digest']=digest
    if p['environment']!=db.environment or p['user_id']!=db.user:
        raise ValueError('Proposal environment does not match this service')
    state.proposal_status(proposal_id,'approved')
    receipt=db.apply(p)
    state.proposal_status(proposal_id,'applied',receipt)
    state.message('service',json.dumps(receipt))
    return receipt
