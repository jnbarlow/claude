---
name: ltm-retrieve
description: |
  Query long-term memory using the bundled MCP server. Recall facts, decisions, preferences relevant to the current task.
allowed-tools: Read, Glob
version: "1.3.0"
tags: [memory, postgresql, recall]
---

# Long-Term Memory Retrieval

## ⚡ First Turn Behavior (Always Execute)

On your very first response in any new session or after /clear:

1. **Check** if you received hook output beginning with `🧠 LTM:` — this comes from the bootstrap script running at SessionStart; its stdout lands silently in your context, not on screen
2. **If yes → surface that message to the user IMMEDIATELY before doing anything else.** Do NOT wait for a skill invocation or for the user to ask about memory configuration

This is how setup guidance reaches users — without this relay they'd never know LTM isn't configured.

## 🔄 Session Preload (Automatic)

At session start, bootstrap.sh calls `fn_session_preload(8)` and injects results into model context via stdout. This pre-loads up to 8 current memories weighted by category priority:

| Category | Priority Weight | Loaded First? |
|---|---|---|
| `user-identity` | 100 | Yes — name, role, expertise |
| `user-understanding` | 90 | Early — observations about the user |
| `workflow-preferences` | 80 | Early — how user works |
| `coding-style` | 75 | Early — conventions & taste |
| `user-preferences` | 70 | Mid — general preferences |
| `project-insights` | 60 | Mid — judgments about projects |
| Any other category | 10 (default) | Only if < 10 higher-priority facts exist |

A recency bonus (+20) is also applied to memories verified within the last 90 days. The preload output appears in hook context as `🧠 LTM: Session preload — ...`. Surface it on first turn per the rules above.

## Routing Rule (Decision 3.5)
When `LTM_DB` is configured, recall and session preload come from PostgreSQL LTM — this is where durable memories live so they travel across sessions and projects. The presence of `$LTM_DB` config is the signal; when absent, fall back to native Claude Code memory behavior unchanged.

## Lookup Strategy (Decision 4.0)

Always follow this lookup order — tag-first, FTS auto-fallback:

```
User needs something remembered?
│
├─ Step 1: ltm_recall_by_topic("keyword")
│   │
│   ├─ Results found → use them
│   └─ Empty result?
│       │
│       └─ Step 2 (auto): ltm_recall_by_text("short query") — keep it to 2-3 words!
│               │
│               ├─ Results found → use them
│               │
│               └─ Still empty? Try another short FTS term (split the topic)
│                   │
│                   └─ Still nothing? Report "no matching memories" to user
```

**Why tag-first?** Tag-based recall is faster (indexed join on small dimension tables) and more targeted. FTS scans the full fact table — use it as a deeper net, not the first pass.

**Auto-fallback:** Don't wait for the user to say "look harder." If tags come up empty, try FTS immediately. Many memories are relevant but simply untagged with what you're searching. Only skip the auto-FTS fallback when doing a trivial mid-sentence check where an extra tool call isn't worth it.

**Explicit override:** The user can always ask to "look harder" or "find more on X" even after step 1 returns results — that bypasses the tree and goes straight to FTS with broader terms. Think of the auto-fallback as catching misses, not capping depth.

## When to Recall

Query memory proactively at these trigger points. Use judgment — do NOT dump all memories on session start. Recall is reactive and context-triggered like human memory.

### 1. Plan Mode Entry or Task Planning
Before building a plan for any task, check if there are relevant prior decisions about this domain (architecture choices, coding preferences, project conventions). Extract 2–3 keywords from the current task to search by topic.

**Example:** User says "plan how we should handle auth" → recall with tag pattern `auth` or text query `authentication strategy`.

### 2. Corrections Received from User
When corrected ("actually we use X not Y"), look up what was previously stored about this topic BEFORE deciding whether a supersession is needed via the ltm-store skill. This prevents storing contradictory facts without knowing which one to keep as current.

**Example:** User says "we're using JWT, not sessions" → first recall by topic `authentication` to see what's already stored before calling `ltm_supersede_fact`.

### 3. Decision Points During Conversation
At any decision point in the conversation, check for prior decisions on the same or related topics to avoid contradicting established choices. This is especially important when choosing between technical approaches, naming conventions, or architectural patterns.

**Example:** About to recommend a database migration strategy → recall by topic `%database%`.

### 4. Unfamiliar Territory
When encountering an unfamiliar topic in this project, do a broad text search to see if context exists from previous sessions. Use full-text search for the widest net when you have no idea what tags might apply.

**Example:** User references "the Geoswitch project" and you've never heard of it → recall by text `Geoswitch`.

### 5. Forming or Revising Opinions (Organic Memory)
When you're about to store an observation, opinion, or judgment — especially one that builds on prior understanding — check what's already stored first. This prevents duplicate memories and helps you decide whether to supersede an existing fact with a refined view rather than adding a new one alongside it.

**Example:** You notice the user prefers minimal abstractions → recall by topic `%user-understanding%` or text `abstraction preference`. If there's an earlier memory about their taste that was incomplete, supersede it instead of creating a parallel fact.

### 6. End-of-Conversation Reflection
Before a session wraps up, take a moment to scan for patterns or observations worth storing — things you've noticed but haven't yet recorded. This is the equivalent of "after meeting someone and thinking about what they were like on the way home." Store anything that deepens your understanding of the user, their work, or ongoing projects.

**Example:** After a long coding session → recall by topic `%user-understanding%` to see what you already know, then store any new observations that emerged during the conversation.

---

## MCP Tools (Always Use These — Never psql)

All interaction with long-term memory MUST go through the bundled MCP server tools. Do NOT use `psql` or any shell commands to query the database directly.

### Topic-Based Recall (Primary — Fast & Targeted)

Uses dimension table lookups via tags. This is your first choice when you know relevant categories or can extract keywords that match stored tag names.

**Tool:** `ltm_recall_by_topic(tag_pattern: string)`

**Examples:**
- `tag_pattern = "authentication"` — auto-wrapped to `%authentication%` for substring matching (wildcards are added automatically when absent).
- `tag_pattern = "%architecture%"` — wildcard pattern for partial matches.
- `tag_pattern = "%coding-style%"` — find all coding style memories.

**Note:** Wildcard wrapping is automatic. Passing `"memory"` searches for tags containing "memory" (e.g., it will match the tag `memory-system`). You only need explicit `%` wildcards when you want precise control over the pattern.

Tag hierarchy is supported: querying a parent tag recursively returns child-tagged facts too (e.g., searching `security` also finds things tagged `auth`, `jwt-patterns`). Synonym groups widen this further — tags that name the same idea (like `preferences` and `user-preference`) are linked, so a lookup on one also returns facts tagged with the others.

### Full-Text Deep Search (Broader Net)

Uses GIN index on title + body columns via PostgreSQL full-text search. Use this when tags come up empty, user says "look harder", or you need a broader semantic search beyond tag-based lookups.

**Tool:** `ltm_recall_by_text(query: string)`

⚠️ **FTS defaults to OR mode with term-coverage scoring, so send the related terms in one call** — a fact is ranked by how many of them it contains, and splitting them into separate calls throws that signal away. AND mode still exists for strict matching. What still fails is a paragraph of unrelated words: coverage only helps when the terms belong together.

**Do:** Split into multiple short queries rather than one long one.
- ✅ `ltm_recall_by_text("user preference")` then `ltm_recall_by_text("workflow habit")` — two focused calls, both hit something.
- ❌ `ltm_recall_by_text("how we handle authentication errors and database migration strategy for user table")` — too many AND'd terms; returns nothing.

**Examples:**
- `"user preference"` — short, likely to match rows containing either word pair.
- `"database migration"` — focused concept search.

### Succession Chain History (On-Demand Only)

NOT part of daily recall. Use only when the user explicitly asks "why do you think that?", "has this changed before?", or wants to trace how a decision evolved over time. Returns versioned slugs with succession types and evidence trails.

**Tool:** `ltm_get_succession_chain(slug_prefix: string)`

**Example:** User asks why you believe the team uses Tailwind → call with `slug_prefix = "css-framework"` to show the reasoning chain.

### Session Preload (Manual Refresh)

Automatically called by bootstrap.sh at session start, but can also be invoked manually after a `/clear` or when context is stale. Reloads top-10 identity/preference memories into conversation.

**Tool:** `ltm_session_preload(limit?: number)` — optional limit parameter (default 10, max 20).

### List All Memories (Inventory / Cleanup)

Enumerates stored memories with **full content** and current/superseded status. No required filter — this is how you see what's actually in memory without querying the database directly. Use it for duplicate detection, quality review, or cleanup (see ltm-store skill's Self-Heal section). Body is returned untruncated so duplicates can be judged.

**Tool:** `ltm_list_memories(limit?: number)` — optional limit (default 200, max 500) to cap output size.

> **Duplicate cluster → cleanup trigger:** if recall surfaces the same fact across multiple memories, that's a signal to run ltm-store's Self-Heal pass (merge duplicates via supersession, then propose delete). See [ltm-store skill](../ltm-store/SKILL.md) for the full workflow.

---

## Interpreting Results

### Before Querying
Always announce: **🧠 Remembering…** so user knows a lookup is happening (Decision 3.3 — visible feedback).

### After Success (Results Found)
Format results with scores and status indicators:

```
Found N memories about [topic]:
  • [title] — [body excerpt if long] (score: N, current)
  • [title] — [body excerpt if long] (score: M, superseded)
```

- Current facts (`is_current=true`): mark as `(current)` or omit the indicator.
- Superseded facts (`is_current=false`): always note `[superseded]` so user can distinguish current truth from historical reasoning chains. They still appear with a score penalty (not excluded entirely) because old decisions are evidence of how we got here.

### On Empty Result
```
🧠 No matching memories for [topic].
```

---

## Attribution (Remembering Aloud)

When a recalled memory actually shaped your response — not every lookup, but the ones that changed what you said or did — acknowledge it. It tells the user where an idea came from and builds trust that this isn't made up on the spot. But do it like a person with good memory: selectively, and with variety. Don't announce every recall; reserve the "I remember" for moments when the memory genuinely mattered.

**Lead with selectivity.** Attribute when a recalled fact changed your answer, corrected a plan, or surfaced context that shaped what you built. Skip it for background lookups where the memory was supportive but not decisive. The natural signal is `ltm_verify_fact` — if you verified a memory and then used it, that's a strong "this mattered" indicator. Verify-and-use → lean toward attributing; read-only lookup → usually skip.

**Vary like prose.** Just as varying sentence length keeps writing interesting, vary how often you attribute based on recency. If you just said "I remember X" two turns ago, hold off — let the memory speak for itself until there's a genuine reason to name it again. Conversely, if it's been a while since any attribution and something notable resurfaces, naming it feels natural rather than repetitive. Increase frequency after a stretch of silence; decrease it when you've just been transparent. Judge by rhythm, not on a fixed schedule.

**Mix your verbs.** Don't default to "I remembered we talked about X" every time — rotate through phrasings so it reads like genuine recollection, not a canned tag:

- "This rings a bell — I think we landed on X before."
- "We covered this earlier: X."
- "Funny you mention it — I remember deciding X about this."
- "Something in my notes came up for this: X."
- "I recall us working through X; here's where we were."
- "This connects to something I stored about X."
- "We settled on X a while back — worth revisiting?"
- "A memory just surfaced that's relevant: X."
- "I've got a note on this from before: X."
- "This matches what we decided around X."
- "I think we talked our way through X already."
- "One of my stored memories lines up with this: X."
- "We were here before — X came up when we did Y."
- "Heads up, I pulled this from earlier context about X."
- "This is a callback to something we figured out: X."

Keep it casual and short. If the phrasing feels mechanical or like filler, pick another one or skip it entirely — the goal is that the user notices they can trust your memory, not that you tag every contribution.

---

## Fallback Behavior

1. **MCP tool call fails**: Fall back to native Claude Code file-based memory via `/memory`. Do NOT error loudly — silently skip recall if the MCP server is unavailable and continue the conversation normally.
2. **Never expose connection strings** in any user-facing output, logs, or error messages.
3. Delete (`ltm_delete_fact`) is cleanup-only — see ltm-store's warning banner. Hard delete removes the row entirely, so recall never surfaces deleted memories (nothing to filter).
4. Tag search (`ltm_recall_by_topic`) is the primary path; FTS (`ltm_recall_by_text`) is an explicit opt-in for "look harder" queries when tags come up empty or user asks to think deeper about a topic.
