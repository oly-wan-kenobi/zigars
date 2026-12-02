# Dogfooding Strategy

Zigars development should use zigars as part of the normal development loop. The
goal is practical pressure on the MCP workflows, not self-modifying server
behavior.

## Principles

- Keep zigars a deterministic MCP server. Skills may guide agents, but server
  behavior remains tools, resources, prompts, validation, and structured results.
- Use zigars MCP tools before falling back to raw shell commands when the task is
  about Zig source, MCP workflow behavior, validation, docs, profiling, or
  package distribution.
- Treat friction as product evidence. If zigars makes a zigars task awkward, refine
  the matching tool, prompt, docs, or skill.
- Keep skill refinement in the repo, but ship skills separately from the MCP
  server package.

## Development Loop

1. Start with repo instructions and the smallest applicable `.agents/` workflow.
2. Ask zigars for workspace and client state with tools such as `zigars_doctor`,
   `zigars_agent_guide` (`topic: "mcp"`), `zigars_adoption_pack`, or
   `zigars_context_pack`. `zigars_adoption_pack` is a read-only `full`-profile
   tool, so under the default `core` profile run it through `zigars_tool_call`.
3. Use zigars routing tools to choose the next action before editing Zig source or
   MCP workflow contracts.
4. Use `zigars_patch_guard` for planned edit paths when available.
5. Validate with zigars validation tools and the focused local commands required
   by the touched area.
6. Capture repeated agent friction as changes to
   `packages/@zigars/skills/skills/`.

## Skills Package

Zigars-specific skills live in `packages/@zigars/skills/` and are published as
`@zigars/skills`. This package is intentionally separate from `@zigars/mcp`.

The skills package may:

- ship skill folders for Codex, Claude Code, or other clients that support
  filesystem-style skills;
- include Claude Code plugin and Gemini CLI extension manifests that point at
  the same static skill folders and declare one `zigars` MCP server, which runs
  `npx -y @zigars/mcp@<same version> --profile core --workspace <project>`
  with the client's project-directory variable (`${CLAUDE_PROJECT_DIR}` for
  Claude Code, `${workspacePath}` for Gemini CLI), so loading the package as a
  plugin or extension starts zigars for the open project;
- include package-local helper commands for locating shipped skills;
- describe how to use zigars MCP tools effectively during development.

The skills package must not:

- change zigars' MCP server contract;
- install or edit a user's MCP client config automatically, or configure an MCP
  server outside the plugin and extension manifests a user explicitly loads;
- imply that skills are a portable MCP server feature;
- widen zigars' workspace sandbox or source-write policy.

## Skills For zigars Work

The package has no skill dedicated to developing zigars itself. Its shipped
skills, listed in [skills.md](skills.md), apply to zigars as to any Zig
project: for example `zigars-incremental-validation` for choosing checks after
an edit, `zigars-safe-refactor` for nontrivial source changes,
`zigars-evidence-contract` before claiming work is done, and
`zigars-handoff-resume` for long sessions. Keep each skill concise; detailed
mappings belong in one-level reference files under the skill.

## Validation

For skill-package changes, run:

```sh
npm --prefix packages/@zigars/skills test
npm --prefix packages/@zigars/skills run pack:dry
```

Also run the active client skill validator when it is available. For Codex
skill-authoring sessions, use the `skill-creator` validator against each changed
skill directory.

For server, docs, npm shim, or MCPB changes, use the validation commands from
the applicable `.agents/` workflow and `AGENTS.md`.
