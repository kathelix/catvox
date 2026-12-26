# ADR-0033: Keep AI Instructions in One Size-Limited File

- Status: Accepted
- Date: 2026-12-26
- Owners: Kathelix / CatVox
- Related ADRs: ADR-0023 (Adopt Hybrid Agent Review Loop), ADR-0028 (Extract
  ai-loop to a Standalone Repository)

## Context

`AGENTS.md` had grown to 133 KB, because every PR's retrospective added its
lessons to it as full stories. `CLAUDE.md`, `.codex/AGENTS.md` and
`.antigravityrules` each added rules for one tool, so agents worked from
different texts. No file said what an architect, a project manager, an
implementer or a reviewer may do.

The tools also load these files differently. This was tested on 2026-12-26 with
Codex CLI 0.174.0 and read in the Claude Code documentation:

- Codex loads at most 32 KiB of project instructions by default and drops the
  rest without a warning. Raising the limit takes a setting on each machine, or
  a project config file that counts only once the folder is trusted.
- Codex doesn't load `.codex/AGENTS.md` when it starts at the repository root.
- Both tools follow a symlink to another file.

## Decision

- `AI_INSTRUCTIONS.md` holds the shared rules. `CLAUDE.md` and `AGENTS.md` are
  symlinks to it. The instructions support Claude Code and Codex only.
- It defines four roles: Architect, Project Manager, Implementer and Reviewer.
  Either tool can take any role, and a session keeps one role until Ivan
  changes it.
- The detail lives in topic files under `docs/ai-instructions/`, which agents
  open when they need them.
- `AI_INSTRUCTIONS.md` stays under 32 KiB. Together with the topic files it
  stays under 128 KiB. `scripts/check-ai-instructions.mjs` enforces both limits
  in CI.
- A retrospective adds a rule of one or two sentences that links to its topic
  file. The full story stays in the PR.

## Consequences

- Every Codex setup loads all the shared rules, and each session starts with far
  less text.
- Agents must open a topic file to see its detail. The short rules in the core
  file have to be enough to tell them when.
- Reaching a limit means merging or deleting rules before adding one. Raising a
  limit is Ivan's decision.
- `.antigravityrules` is removed. `.codex/AGENTS.md` stays as a pointer, because
  `tools/ai-loop` stops when the file is missing.
- A Windows checkout needs symlink support in Git.
