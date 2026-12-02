#!/usr/bin/env bash
# UserPromptSubmit hook — evaluate if user prompt warrants LTM lookup and inject relevant context.
# Command-type hook that runs on every user prompt submission.

set -euo pipefail

PLUGIN_ROOT="${CLAUDE_PLUGIN_ROOT:-}"
HTTP_PORT_FILE="${CLAUDE_PLUGIN_DATA:-/tmp}/ltm-mcp-port.txt"

# Debug log for verifying the UserPromptSubmit hook fires and what it decides.
LOG_FILE="${CLAUDE_PLUGIN_DATA:-/tmp}/ltm_user_prompt_eval_debug.log"
log_message() {
  local msg="$1"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $msg" >> "$LOG_FILE" 2>/dev/null || true
}

# Resolve HTTP port from discovery file (written by MCP server on startup).
if [ ! -f "$HTTP_PORT_FILE" ]; then
  exit 0  # MCP server not running or hasn't started yet.
fi

HTTP_PORT=$(cat "$HTTP_PORT_FILE")
if [ -z "${HTTP_PORT:-}" ] || [ "$HTTP_PORT" -lt 1 ] 2>/dev/null; then
  exit 0  # Invalid port.
fi

# Resolve shared-secret auth token (written by MCP server on startup). Required for /api/tool.
AUTH_TOKEN_FILE="${CLAUDE_PLUGIN_DATA:-/tmp}/ltm-mcp-auth.txt"
LTM_AUTH_TOKEN=""
if [ -f "$AUTH_TOKEN_FILE" ]; then
  LTM_AUTH_TOKEN=$(cat "$AUTH_TOKEN_FILE")
fi

# --- Step 1: Read JSON input from stdin ------------------------------------------

if ! read -r json_input; then
  exit 0  # No input, nothing to evaluate.
fi

# Extract prompt field using jq (handle missing gracefully).
prompt=$(echo "$json_input" | jq -r '.prompt // empty' 2>/dev/null) || true

# Skip if prompt is empty or too short (< 5 characters).
if [ -z "${prompt:-}" ] || [ ${#prompt} -lt 5 ]; then
  log_message "No relevant context — prompt too short/empty, nothing injected"
  exit 0
fi

# --- Step 2: Build one combined query and ask LTM once ---------------------------
# A single common word can never clear the score floor (a floor calibrated so junk maxes out
# near 3). What separates a real match is how many of the prompt's terms one fact contains, and
# fn_recall_by_text scores exactly that — but only if every term arrives in the SAME call.
# One query also costs one HTTP round trip instead of one per word.

# Common stop words to remove (English).
STOP_WORDS="a an the is are was were be been being have has had do does did will would shall should may might can could i me our he him his she her they their it its that which who whom what when how"

# Extract keywords: lowercase, >4 chars, remove stop words. Cap the term count so a pasted
# stack trace can't turn into a query long enough to time the hook out.
keywords=$(echo "$prompt" | tr '[:upper:]' '[:lower:]' | grep -oE '\b[a-z]{4,}\b' | while read -r word; do
  if ! echo "$STOP_WORDS" | grep -qw "$word"; then
    echo "$word"
  fi
done | sort -u | head -12)

if [ -z "${keywords:-}" ]; then
  log_message "No relevant context — no usable keywords, nothing injected"
  exit 0
fi

# Detect current project context for LTM scoring.
# Priority: CLAUDE_PROJECT_DIR > PWD > empty (no context boost).
CURRENT_CONTEXT="${CLAUDE_PROJECT_DIR:-$(pwd)}"

# Join the terms into one OR-mode query. Newlines become spaces.
query=$(echo "$keywords" | tr '\n' ' ')

# min_score=20: a one-term match scores term_coverage (12) plus a small ts_rank tiebreak, which
# tops out under 20. A fact has to share at least two of the prompt's terms to be injected, which
# is the cutoff that separated genuine matches from single-word noise in the 2026-12-02 measurement.
result=$(curl -s --max-time 10 -X POST "http://127.0.0.1:${HTTP_PORT}/api/tool" \
  -H "Content-Type: application/json" \
  -H "X-LTM-Token: ${LTM_AUTH_TOKEN}" \
  -d "$(jq -n --arg query "$query" --arg ctx "$CURRENT_CONTEXT" \
        '{tool:"ltm_recall_by_text", params:{query:$query, deduplicate:true, current_context:$ctx, min_score:20}}')" \
  2>/dev/null) || true

results=()
if [ -n "${result:-}" ]; then
  formatted=$(echo "$result" | jq -r '.content[0].text // empty' 2>/dev/null) || true
  if [ -n "${formatted:-}" ] && ! echo "$formatted" | grep -q "No matching memories"; then
    # Superseded memories stay out of an automatic injection — they're history, not current truth.
    clean_formatted=$(echo "$formatted" | grep -v "\[superseded\]")
    if [ -n "${clean_formatted:-}" ]; then
      results+=("$clean_formatted")
    fi
  fi
fi

if [ ${#results[@]} -eq 0 ]; then
  log_message "No relevant context — no memories matched, nothing injected"
  exit 0
fi

# --- Step 3: Rank + dedup by relevance ---------------------------------------------
# Combine all result blocks. Each memory is a title line (• [status] Title) followed by a
# "Slug: <slug> | Score: N" line. Parse score+slug per unique slug, keep the best score seen,
# then emit slugs ordered by descending score and cap at top 5 memories. This replaces the old
# alphabetical sort -u (which ignored relevance) with proper relevance ranking.
ranked_slugs=$(printf '%s\n' "${results[@]}" | gawk '
  /^ *$/ { next }
  /Slug:/ && /Score:/ {
    if (match($0, /Slug: ([^ ]+) \| Score: (-?[0-9]+)/, m)) {
      slug=m[1]; score=m[2]+0
      if (!(slug in best) || score > best[slug]) { best[slug]=score; titles[slug]=title }
    }
  }
  /•/ { title=$0 }
  END { for (s in best) printf "%d\t%s\t%s\n", best[s], s, titles[s] }' | sort -t$'\t' -k1,1nr | head -5)

if [ -z "${ranked_slugs:-}" ]; then
  log_message "No relevant context — results filtered out, nothing injected"
  exit 0
fi

# Build ordered injected text: for each ranked slug, emit its title + slug/score line.
indented=""
while IFS=$'\t' read -r score slug title; do
  [ -z "${slug:-}" ] && continue
  indented="${indented}${title}
   Slug: ${slug} | Score: ${score}
"
done <<< "$ranked_slugs"

# How many distinct memories are being injected.
inject_count=$(printf '%s\n' "$ranked_slugs" | grep -c . || true)
log_message "Relevant memories found (${inject_count}) — injecting into context (top ${inject_count}/5 by relevance)"

# Record that each injected fact was genuinely relevant. This is what the recency bonus reads —
# verification_events was empty, so the bonus could never fire. Best-effort: a failure here must
# not cost the injection, which is the whole point of the hook.
while IFS=$'\t' read -r score slug title; do
  [ -z "${slug:-}" ] && continue
  curl -s --max-time 10 -X POST "http://127.0.0.1:${HTTP_PORT}/api/tool" \
    -H "Content-Type: application/json" \
    -H "X-LTM-Token: ${LTM_AUTH_TOKEN}" \
    -d "$(jq -n --arg slug "$slug" '{tool:"ltm_verify_fact", params:{slug:$slug, result_val:"confirmed"}}')" \
    >/dev/null 2>&1 || true
done <<< "$ranked_slugs"

# --- Step 4: Output JSON with additionalContext -----------------------------------
# Use jq to safely escape the text content (handles quotes, newlines, special chars).

jq -n \
  --arg hookEventName "UserPromptSubmit" \
  --arg additionalContext "🧠 **Long-term memory auto-retrieved:**

${indented}" \
'{
  hookSpecificOutput: {
    hookEventName: $hookEventName,
    additionalContext: $additionalContext
  }
}'

exit 0
