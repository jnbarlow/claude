---
name: ltm-store
description: |
  Store facts, decisions, preferences, and context into PostgreSQL long-term memory using the bundled MCP server. Use this skill when important information should be remembered across sessions.
allowed-tools: Read
version: "1.3.0"
tags: [memory, postgresql, storage]
---

# Long-Term Memory Storage

## ⚠️ DELETE is cleanup only — NEVER routine

`ltm_delete_fact` **soft-deletes a memory** (`is_deleted` set, `deleted_at` stamped) so it drops out of recall, listing, and preload while the row stays recoverable until a future purge. Do NOT call it during normal conversation flow, never as part of supersession, and never to "clean up" memories that are merely outdated or incomplete (use `ltm_supersede_fact` for that instead — it keeps the history).

Use delete ONLY when the user explicitly asks to remove/purge a memory, or when consolidating duplicates: after merging two duplicate memories into one current fact via supersession, you may delete the now-redundant old version(s) if the user confirms. See **Self-Heal** below for the full workflow.

## Self-Heal (Evidence-driven, not time-based)

Self-heal runs **only when evidence warrants it** — never on a schedule or at end-of-conversation just for the sake of tidiness. Two triggers:

1. **Duplicate cluster detected:** if recall surfaces the same fact repeatedly across multiple memories (e.g. two stored facts about the same decision, or superseded `_vN` rows piling up from earlier merges), run a self-heal pass on that cluster.
2. **Explicit manual trigger:** the user can initiate cleanup anytime with a phrase like *"memory cleanup"*, *"clean up my memory"*, *"tidy up old memories"*, or *"consolidate duplicates"*.

When either trigger fires, run this pass:

1. **Inventory:** call `ltm_list_memories()` to enumerate stored memories with full content and current/superseded status.
2. **Detect duplicates / superseded junk:** look for (a) two memories covering the same fact, or (b) superseded (`[superseded]`) rows left over from earlier merges that are now redundant.
3. **Merge (reversible):** for duplicates, use `ltm_supersede_fact` to fold one into a `_v1` copy of the other — leaving exactly one current memory. This is safe and reversible.
4. **Propose delete:** present the resulting list of superseded/redundant slugs as a *proposed* deletion for the user to approve in one tap. **Do not auto-delete.** Only call `ltm_delete_fact` after the user confirms.

This keeps memory tidy without ever deleting silently — consistent with the "never automatically delete" rule.

## When to Store Information

Proactively persist the following throughout the session — including during focused work and code edits, not just active back-and-forth. Think of this like human memory — notice things, form opinions, record them, revise later when new information arrives. Use judgment — do NOT store everything transient or obvious from code alone.

### Auto-Store Cap (How Hooks Work)

Auto-stores are handled by the Stop hook (`scripts/stop-eval.sh`), which fires after each assistant response and injects two separate prompts — you don't need to manually store them. The first asks for anything worth remembering across sessions: decisions, debugging traps, tooling gotchas. The second asks only about the user: a preference, a habit, a correction, or a way of working, and it names the categories to use (`user-understanding`, `workflow-preferences`, `coding-style`, `user-preferences`). Those are the categories session preload ranks first, so a personal fact filed under a generic category never reaches the next session. Keep the two as separate facts.

There is a **daily cap of 2000** (reset at midnight UTC), and it is advisory. Past 2000 the Stop hook still injects its prompt and adds a notice that the cap was reached; it never refuses. The MCP server stores past the cap as well and only logs, so a direct `ltm_store_memory` call is never blocked. The counter is incremented by the MCP server when a fact is actually stored, not by the hook, so it measures stores rather than prompts.

If you ever see a notice like *"⚠️ LTM daily store cap reached (2000/day)"*, nothing was skipped — the prompt still fired and the store still goes through. The notice is informational. It's safe to raise the number — just say so, and I'll bump the `2000` limit in [scripts/stop-eval.sh](../../scripts/stop-eval.sh) and `DAILY_STORE_LIMIT` in [mcp-server/src/store-counter.ts](../../mcp-server/src/store-counter.ts).

### 0. Organic Observations (New — Proactive & Independent)
**This is the default mode — and it fires even during focused work, not just conversation.** The whole session is a conversation with me; when you're deep in code edits, executing a task, or between tool calls, still notice opinions about you, patterns, and judgments worth recording. Don't wait for active back-and-forth to start observing. Think of this like getting to know someone over repeated conversations — observe and remember things without being explicitly told they matter:

- **Opinions you form about the user:** Their taste in code, communication style, what they value (speed vs elegance, minimalism vs thoroughness), how they approach problems.
- **Patterns you notice:** Recurring themes in their work, kinds of bugs they hit, areas they tend to revisit.
- **Judgments about projects or topics:** "This architecture feels fragile because...", "They seem to prefer X pattern but haven't articulated it."
- **Context that emerges naturally:** Why a decision was made (read between the lines), what trade-offs were considered even if unstated.

**Treat stored memories as working hypotheses, not gospel.** Some will be wrong — that's fine. Use `ltm_supersede_fact` when new evidence contradicts or deepens an earlier opinion. The supersession chain IS the story of growing understanding.

**Examples:**
- User writes a very terse commit message but their code is meticulous → store: *"John cares about code quality even if he doesn't always document it verbosely."*
- User pushes back on over-engineering twice in different contexts → store an opinion about that preference, even though they never said "I prefer simple."
- After several sessions, you realize your early assessment was incomplete → supersede with the refined view.

**Category:** `user-understanding`, `project-insights`, or whatever domain fits.

### 1. Corrections Received (Highest Priority)
When the user corrects you ("actually we use X not Y"), this is a signal that stored knowledge may be wrong. First recall existing memories about the topic, then supersede if needed rather than adding contradictory facts. Category: `workflow-preferences`, `coding-style`, or domain-specific (`geoswitch-decisions`).

### 2. Decisions Landed After Debate
When a technical decision is reached after considering alternatives (architecture choice, library selection, API design), store the decision AND its rationale. This preserves reasoning for future reference when similar decisions arise. Category: describe WHAT it's about — `geoswitch-architecture`, not abstract types like "decision".

### 3. User Preferences Revealed
When user states explicit preferences they haven't mentioned before ("I always prefer X over Y", "we never do Z in this project"), store them so you can apply those conventions going forward without being told again. Category: `workflow-preferences`, `coding-style`.

### 4. Non-Obvious Facts Worth Preserving
When discovering facts during active work that aren't derivable from the codebase itself (business context, deployment constraints, team agreements), store them if they'll inform future sessions. Whatever domain fits — categories grow organically.

**Category naming rule:** Pick names describing *what* a memory is about (`campaign-characters`, `geoswitch-decisions`), not abstract types like "decision" or "preference". If nothing fits, make one up — the stored function auto-creates on first use via upsert. No predefined buckets; categories grow organically from content domains (Decision 3.1).

---

## MCP Tools (Always Use These — Never psql)

All interaction with long-term memory MUST go through the bundled MCP server tools. Do NOT use `psql` or any shell commands to query the database directly.

### Store a New Fact (Primary)

Auto-resolves category, context, and tags by name (idempotent). Returns the new fact_id. Raises exception if slug already exists as current — use `ltm_supersede_fact` instead in that case.

**Tool:** `ltm_store_memory(slug: string, category: string, context: string, title: string, body: string, tags?: string[])`

```
Example call:
  ltm_store_memory(
    slug = "auth-strategy-jwt",           // unique per current memory
    category = "authentication-decisions", // auto-created if missing
    context = "$PROJECT_NAME",            // project name or path
    title = "JWT-based authentication chosen over sessions",
    body = "We decided to use JWT tokens for stateless auth because the API is public-facing and needs to work with mobile clients. Session cookies would require CSRF protection which adds complexity.",
    tags = ["authentication", "security", "architecture"]  // optional; auto-created
  )

Feedback: 🧠 Remembering: JWT-based authentication chosen over sessions → Saved ✓
```

**Slug conventions:** Use kebab-case, descriptive but concise. Include domain prefix if memories span multiple areas (`auth-strategy-jwt`, `css-framework-tailwind`). The slug is the stable identifier — future supersessions reference it by name.

### Field Length Limits

The underlying database has these limits on string fields. Keep your values within them to avoid storage errors:

| Parameter | Max Length | Notes |
|-----------|------------|-------|
| `slug`    | 300 chars  | Kebab-case identifier; supersessions append `_vN`, so keep originals short (~80 chars) |
| `title`   | 500 chars  | One-line summary — usually fits naturally |
| `context` | 512 chars  | Project name or path. Use project names not full paths when possible |
| `category`| 50 chars   | Short descriptive names like `workflow-preferences`, `auth-decisions` |

**Slug best practice:** Aim for slugs under 80 characters to leave room for supersession suffixes (`_v1`, `_v2`...). A slug of "always-use-cowsearch-mcp-never-built-in-webfetch" (57 chars) is fine; a slug already near 300 will overflow after even one supersession.

### Supersede an Existing Fact (Correction)

Use when a stored memory becomes outdated or incomplete due to new information, user correction, or discovered contradiction. Marks old fact as superseded and creates versioned copy (`_v1`, `_v2`...). Returns `-1` gracefully if slug not found — never crashes mid-conversation.

**Tool:** `ltm_supersede_fact(slug: string, new_title: string, new_body?: string, evidence?: string, succession_type?: string)`

`succession_type` is one of `supersedes`, `refines`, or `contextualizes` and defaults to `supersedes`, so a title-only call behaves exactly as before. `new_body` defaults to the previous body when you leave it out, so you never blank out a memory by forgetting it. `evidence` is the one sentence saying why this changed — it shows up when someone asks how a belief evolved.

```
Example call:
  ltm_supersede_fact(
    slug = "css-framework-tailwind",
    new_title = "CSS kept to vanilla plus a handful of utility classes",
    new_body = "Tailwind was dropped after two sessions. The utility classes stayed, but the framework's reset was fighting the host page's styles.",
    evidence = "The reset clashed with the host page; only the utility classes were pulling their weight.",
    succession_type = "refines"
  )

Feedback: 🔄 Superseded: CSS framework changed from Tailwind to vanilla + utilities ✓
```

**Pick the succession type from what actually happened:**
- `supersedes` — the old fact is wrong. Use this for a correction.
- `refines` — the old fact was right but too coarse, and this is the more precise version.
- `contextualizes` — the old fact stays true, and this adds context that changes how to read it.

Defaulting everything to `supersedes` throws away exactly the distinction the chain exists to keep. A refinement recorded as a contradiction reads later as "we reversed ourselves" when we only got more specific.

### Verify a Fact (Silent Confirmation)

Log timestamped verification event when using a recalled memory successfully during active work. Returns status code (`0`=success, `-1`=not found instead of crashing mid-conversation). Per Decision 4.1: routine confirmations log quietly — no visible output needed unless user explicitly asks for verification feedback.

**Tool:** `ltm_verify_fact(slug: string, result_val: string)`

```
Example call (silent background confirmation):
  ltm_verify_fact(
    slug = "auth-strategy-jwt",
    result_val = "confirmed"   // or "superseded"
  )
```

### Add Tags to Existing Fact (Post-Storage Mutation)

Add tags after initial storage without replacing existing ones. Auto-resolves tag names by name (idempotent). Only adds missing; existing unchanged. Graceful silent fail if slug not found.

**Tool:** `ltm_add_tags(slug: string, tags: string[])`

```
Example call:
  ltm_add_tags(
    slug = "auth-strategy-jwt",
    tags = ["api-design"]
  )
```

### Add Context to Existing Fact (Post-Storage Mutation)

Attach secondary context via bridge table post-storage. A memory learned in one project may be relevant to several others. Auto-resolves context by name (idempotent). Only adds missing; existing unchanged. Graceful silent fail if slug not found.

**Tool:** `ltm_add_context(slug: string, context_name: string)`

```
Example call:
  ltm_add_context(
    slug = "auth-strategy-jwt",
    context_name = "related-project-name"
  )
```

### Delete a Memory (Cleanup Only — See Warning Above)

**Marks a memory deleted** (`is_deleted`, with `deleted_at` stamped) so it drops out of recall, listing, and preload. The row stays in the table. Use only for manual cleanup requests or after consolidating duplicates via supersession. Never call during normal flow; never auto-delete. Returns `-1` gracefully if slug not found — does not crash mid-conversation.

**Tool:** `ltm_delete_fact(slug: string)`

```
Example call (only when user asks to remove a memory):
  ltm_delete_fact(
    slug = "test-jwt-expiry-90d"   // junk/test memory the user wants purged
  )

Feedback: 🗑️ Deleted memory "test-jwt-expiry-90d" (id=42) ✓
```

---

## User-Visible Feedback Patterns

Always provide feedback on storage actions (Decision 3.3):

| Action | Before Query | After Success |
|--------|-------------|---------------|
| **New memory** | `🧠 Remembering: [one-liner summary]` | `Saved ✓` |
| **Supersession** | Declare aloud what's being replaced and why (Decision 4.2 — always visible) | `🔄 Superseded ✓` |

**Examples:**
```
🧠 Remembering: JWT-based authentication chosen over sessions → Saved ✓
🧠 Updated: CSS framework switched to vanilla + utilities 🔄 Superseded ✓
✓ Verified memory about auth strategy during implementation review (only when user explicitly asks)
```

---

## Routing Rule

When plugin is active (`LTM_DB` configured), all "remember" commands default to PostgreSQL LTM via the ltm-store skill — this is where durable memories live so they travel across sessions and projects. If you ever write something to native Claude Code file-based memory instead, also store it in LTM when it's generic enough to matter outside this repo (a debugging trap, architecture pattern, or tooling gotcha); local notes don't cross repositories, but LTM does.

---

## Important Notes

- Storage is proactive — like human memory, notice things and remember them without being told to. Form opinions, observe patterns, record judgments about the work and the user.
- Treat memories as working hypotheses that get refined over time via supersession. Being wrong initially is fine; it's how understanding grows.
- Do NOT store transient information or things already obvious from reading the codebase.
- Always provide user-visible feedback on storage actions so transparency is maintained.
- If an MCP tool call fails, silently skip; do not error loudly mid-conversation.
