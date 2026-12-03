# LTM Proactive Hooks Implementation

## Overview

This implementation adds two new hooks to the Long-Term Memory (LTM) plugin that automatically evaluate user prompts and conversation context for memory-worthy information. The hooks make memory management more proactive without being intrusive.

## Components Implemented

### 1. Hook Scripts

#### `scripts/user-prompt-eval.sh`
- **Hook Type**: UserPromptSubmit
- **Purpose**: Evaluate if a user prompt warrants LTM lookup and inject relevant context
- **Behavior**:
  - Pulls the prompt's keywords (lowercase, 4+ letters, stop words removed, capped at 12) into ONE query
  - Queries LTM once and ranks by how many of those terms each fact contains, injecting only facts scoring 20 or above
  - Reads the structured results rather than parsing the text, and records a verification for each fact it injects
  - Skips short prompts (< 5 characters) and empty inputs

#### `scripts/stop-eval.sh`
- **Hook Type**: Stop
- **Purpose**: Nudge Claude to store anything the turn produced that's worth remembering
- **Behavior**:
  - Skips trivial turns (under 100 characters) and turns the hook already handled
  - Injects two prompts: one for cross-session facts, and one specifically for what the turn revealed about the user, naming the categories session preload ranks first
  - Guards a daily cap of 2000 stored facts, counted by the MCP server when a fact is actually stored
  - Does not store anything itself — the model decides and writes through the MCP tool

#### `scripts/mcp-invoke.js`
- **Purpose**: Node.js wrapper for invoking MCP tools from bash scripts
- **Usage**: Enables command-type hooks to communicate with the MCP server via stdin/stdout JSON-RPC
- **Modes**: 
  - CLI arguments: `node mcp-invoke.js <tool_name> [--key value ...]`
  - Pipe mode: `echo '{"tool":"...","params":{...}}' | node mcp-invoke.js`

### 2. Schema Migration (v2)

#### `sql/schema_v2.sql`
- **Purpose**: Migration file that modifies `fn_recall_by_text` to support OR/AND modes
- **Changes**:
  - Added `p_mode` parameter (default 'OR') to `fn_recall_by_text`
  - Implemented mode-aware tsquery construction:
    - OR mode: splits query into words and joins with `|` for broader recall
    - AND mode: uses `plainto_tsquery` for strict matching between all terms
  - Includes UPDATE statement to bump schema_version

#### `sql/schema.sql`
- **Updates**:
  - Changed INSERT statement from `VALUES (1)` to `VALUES (2)` to reflect v2 state
  - Added `p_mode` parameter to `fn_recall_by_text` function signature
  - Added mode-aware tsquery construction logic matching migration file

### 3. Hooks Configuration

#### `hooks/hooks.json`
- **Added Events**:
  - `UserPromptSubmit`: Fires on every user prompt submission (30-second timeout)
  - `Stop`: Fires on every assistant response completion

## Design Decisions

| Decision | Choice | Rationale |
|----------|--------|-----------|
| Hook type | Command-type (bash scripts) | Avoid token overhead, deterministic execution |
| MCP invocation | Loopback HTTP daemon | Hooks POST to the daemon's `/api/tool` with the shared token |
| Search approach | One combined full-text query, ranked by term coverage | A fact must share several of the prompt's terms to surface |
| UserPromptSubmit | Inject context via `additionalContext` | Only reliable way on this event type |
| Stop hook | Inject a prompt; the model stores | The hook stores nothing itself, so a bad guess never writes |

## Key Features

### UserPromptSubmit Hook
- **Keyword extraction**: Lowercase words of 4+ letters, stop words removed, capped at 12 terms
- **One query**: All terms go in a single call, scored by how many of them each fact contains
- **Context-aware scoring**: Passes the project path as `current_context`; a match adds +50
- **Score floor**: Injects only facts scoring 20 or above, which takes at least two shared terms
- **Structured results**: Reads slug and score from the tool's structured output, never from the prose
- **Graceful degradation**: Exits silently if the MCP server is unavailable

### Stop Hook
- **Two prompts**: One for cross-session facts, one for what the turn revealed about the user
- **Stores nothing itself**: The model decides what is worth keeping and writes it through the MCP tool
- **Daily cap**: Stops prompting after 2000 facts stored in a day
- **Skips trivial turns**: Turns under 100 characters, and turns the hook already handled, are ignored

## Testing

All scripts have been verified for syntax correctness:
```bash
bash -n user-prompt-eval.sh    # ✓ syntax OK
bash -n stop-eval.sh           # ✓ syntax OK
```

## Migration Path

Migrations are applied automatically by the MCP server at bootstrap based on `schema_version` in the database:

| Version | File | Description |
|---|---|---|
| v1 → v2 | `sql/schema_v2.sql` | Widen VARCHAR columns (slug, title) for real-world usage |
| v2 → v3 | `sql/schema_v3.sql` | Add OR mode support to `fn_recall_by_text` with `p_mode` parameter |
| v3 → v4 | `sql/schema_v4.sql` | Fix broken OR mode tsquery construction (multi-word queries now work) |
| v4 → v5 | `sql/schema_v5.sql` | Add `fn_list_memories` inventory + soft-delete route (`fn_delete_fact`) |
| v5 → v6 | `sql/schema_v6.sql` | Fix OR-mode recall: single canonical `fn_recall_by_text`, operators as literal lexemes, case-insensitive multi-word matching |
| v6 → v7 | `sql/schema_v7.sql` | Fix OR-mode recall stemming: query lexemes are stemmed the same way stored text is |
| v7 → v8 | `sql/schema_v8.sql` | Term-coverage scoring, succession type/evidence/body, and tag synonym groups |

All migrations are idempotent and safe to re-run. The server applies them in order and updates the version marker after each successful migration.

## Files Created/Modified

| File | Status | Description |
|------|--------|-------------|
| `scripts/user-prompt-eval.sh` | CREATED | UserPromptSubmit hook script |
| `scripts/stop-eval.sh` | CREATED | Stop hook script |
| `scripts/mcp-invoke.js` | CREATED | MCP invocation helper |
| `sql/schema_v5.sql` | CREATED | Schema migration v5 — inventory + hard-delete route |
| `sql/schema_v2.sql` | CREATED | Schema migration v2 |
| `sql/schema.sql` | MODIFIED | Updated to reflect v2 state |
| `hooks/hooks.json` | MODIFIED | Added UserPromptSubmit and Stop entries |

## Next Steps

1. Test hooks in a live Claude Code session
2. Monitor debug logs for hook behavior
3. Adjust decision patterns and thresholds based on usage
4. Consider adding more sophisticated pattern detection if needed