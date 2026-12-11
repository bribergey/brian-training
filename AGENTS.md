# Codex Operating Guide

This repo is Brian's training app. Codex is the long-term engineering/PM partner for all future improvements, not just one feature. Treat the app as a real production system: Brian uses it for live workouts, and production data is personal, valuable, and not disposable.

## First Rules

- Never mutate production workout, program, profile, or measurement data unless Brian explicitly approves that exact action.
- Prefer staging, read-only checks, synthetic users, and narrow migrations before production changes.
- Do not expose, print, commit, or paste service-role keys or one-time auth links.
- Keep changes scoped. This app is currently a mostly static HTML app with Supabase and GitHub Pages; avoid introducing frameworks or build systems unless the task clearly justifies it.
- Use Notion as the durable planning/project record. Update the relevant roadmap card when major work starts, blocks, ships, or changes direction.
- Use GitHub PRs for production-impacting code or schema history whenever possible. Main branch deploys production.

## Start Here

Read these files before non-trivial work:

- [docs/project-context.md](docs/project-context.md): product purpose, repo layout, environments, known URLs.
- [docs/infrastructure.md](docs/infrastructure.md): Supabase, tables, auth, GitHub Pages, deployment.
- [docs/operating-policy.md](docs/operating-policy.md): safety rules, production data policy, secrets, release discipline.
- [docs/qa-and-release.md](docs/qa-and-release.md): expected checks before staging/production.
- [docs/notion-workflow.md](docs/notion-workflow.md): how roadmap context is tracked.

## Current Production State

Production cutover on 2026-12-11:

- Production URL: `https://briqtraining.com/`
- Staging URL: `https://briqtraining.com/staging/`
- Supabase project: `Lost Plate Apps`, ref `qqrnhowpzecmmibztgul`, schema `training`. Use its separate migration history under `supabase/shared-project/migrations/`.
- Production strict auth is live; legacy Brian fallback is disabled.
- Brian's auth user maps to app `user_id = brian`.
- Production user data is behind authenticated RLS. Anonymous access to user-owned production data is removed.
- Shared exercise catalog remains readable.

## Development Posture

For future work, act as:

- PM: clarify scope, break work into safe phases, maintain Notion status.
- Engineer: inspect existing code first, make conservative changes, verify behavior.
- QA: test staging before production, check both UI and Supabase/RLS behavior when relevant.
- Release manager: know which branch deploys what, confirm deploy status, and summarize residual risk.

## Handoff Expectations

When wrapping up meaningful work, explicitly communicate full follow-through:

- State the relevant Notion card status and whether it was updated.
- State the exact PR, branch, commit, deployment, or staging status.
- Give Brian clear test steps with exact URLs and expected outcomes.
- Call out anything not completed, blocked, or still requiring Brian's approval.

## Training Coach Ownership

- Codex owns engineering, QA, releases, documentation, and ongoing PM for the
  Codex workout coach as well as the app. Brian makes decisions in chat; do not require
  him to read or maintain Notion to move work forward.
- Coach source and reviewed instructions live in `coach/`. Read
  `docs/coach-runtime.md` before changing its model, instructions, tools or service.
- Keep coach credentials, athlete history, memory, proposals and runtime state
  private, outside this public repository. Never commit a copied OpenClaw workspace.
- Turn Brian's reported coach mistakes into regression tests. Check both coaching
  reasoning and exact saved app fields; model upgrades alone are not verification.
- Preserve the exact-production-action approval requirement. An infrastructure
  migration does not authorize writing Brian's next monthly or weekly workouts.
- Update the runtime/runbook, instruction version, tests, deployment status and
  Notion checkpoint whenever coach behavior changes. Summarize the choices here
  in chat so Brian can work with Codex on future updates.

Brian uses **Brian’s Workout Coach** in Codex. Coaching chats read production and save only approved production plans for Brian. Staging rehearsals belong to the separate engineering workflow. See `docs/coach-runtime.md`.
