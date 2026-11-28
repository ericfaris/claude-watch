#!/bin/bash
# Fixture-driven tests for statusline-command.sh. Run: bash test/statusline.test.sh
cd "$(dirname "$0")/.." || exit 1
SCRIPT="$PWD/statusline-command.sh"
NOW=1800000000
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0

# Never read the real services cache or spawn the real fetcher.
export CLAUDE_WATCH_CACHE_DIR="$TMP/cache" CLAUDE_WATCH_FETCHER="$TMP/no-fetcher.sh"

# render <json> [env...]: runs the script with a fixed clock, ANSI stripped
render() {
  json=$1; shift
  printf '%s' "$json" | env -u CLAUDE_AUTOCOMPACT_PCT_OVERRIDE -u CLAUDE_WATCH_CTX_WARN \
    -u REMOTE_CONTAINERS -u CLAUDE_WATCH_SERVICES -u COLUMNS CLAUDE_WATCH_NOW=$NOW "$@" bash "$SCRIPT" \
    | sed 's/\x1b\[[0-9;]*m//g'
}
render_raw() {
  printf '%s' "$1" | env -u CLAUDE_AUTOCOMPACT_PCT_OVERRIDE CLAUDE_WATCH_NOW=$NOW bash "$SCRIPT"
}

has()  { if printf '%s' "$2" | grep -qF -- "$3"; then pass=$((pass+1)); else fail=$((fail+1)); printf 'FAIL: %s\n  expected to contain: %s\n  got: %s\n' "$1" "$3" "$2"; fi; }
lacks(){ if printf '%s' "$2" | grep -qF -- "$3"; then fail=$((fail+1)); printf 'FAIL: %s\n  expected NOT to contain: %s\n  got: %s\n' "$1" "$3" "$2"; else pass=$((pass+1)); fi; }

# fixture <5h_pct> <5h_reset_offset> <7d_pct> <7d_reset_offset> <ctx_pct> [dir]
fixture() {
  cat <<EOF
{"model":{"display_name":"Claude Opus 5.5"},"workspace":{"current_dir":"${6:-$TMP/nogit}"},
 "context_window":{"used_percentage":$5,"context_window_size":200000,
   "current_usage":{"input_tokens":1000,"output_tokens":1000,"cache_read_input_tokens":50000,"cache_creation_input_tokens":0}},
 "rate_limits":{"five_hour":{"used_percentage":$1,"resets_at":$((NOW+$2))},
                "seven_day":{"used_percentage":$3,"resets_at":$((NOW+$4))}}}
EOF
}
mkdir -p "$TMP/nogit"

# --- usage comes from piped .rate_limits, with countdowns ---
out=$(render "$(fixture 12.4 7200 30 172800 20)")
has   "5h pct rounded"        "$out" "5h 12%"
has   "5h countdown"          "$out" "(2h 0m)"
has   "7d pct"                "$out" "7d 30%"
has   "7d countdown"          "$out" "(2d 0h)"
has   "ctx pct + tokens"      "$out" "ctx 20% (51k/200k)"
has   "model prefix stripped" "$out" "Opus 5.5"
lacks "no warnings when calm" "$out" "⚠"

# --- missing rate_limits (API key / Bedrock): usage hidden, ctx still shown ---
out=$(render '{"model":{"display_name":"Claude Opus 5.5"},"workspace":{"current_dir":"'"$TMP/nogit"'"},"context_window":{"used_percentage":10}}')
lacks "no 5h without rate_limits" "$out" "5h"
lacks "no 7d without rate_limits" "$out" "7d"
has   "ctx without rate_limits"   "$out" "ctx 10%"

# --- burn-rate projection (5h window = 18000s) ---
# 2.5h elapsed at 60% -> 100% in ~1h40m, before the 2.5h reset
out=$(render "$(fixture 60 9000 10 500000 20)")
has   "5h on pace to hit limit" "$out" "⚠ limit in ~1h 40m"
# 2.5h elapsed at 40% -> 100% in 3h45m, after reset: no warning
out=$(render "$(fixture 40 9000 10 500000 20)")
lacks "5h under pace"           "$out" "limit in"
# only 20m into the window: too early to project
out=$(render "$(fixture 50 16800 10 500000 20)")
lacks "5h too early to project" "$out" "limit in"
# already at 100%: nothing to project
out=$(render "$(fixture 100 3600 10 500000 20)")
lacks "5h already maxed"        "$out" "limit in"
# reset already passed: no projection
out=$(render "$(fixture 80 -60 10 500000 20)")
has   "reset passed shows now"  "$out" "(now)"
lacks "reset passed no eta"     "$out" "limit in"
# 7d window: 3.5d elapsed at 70% -> 100% in 1.5d, before the 3.5d reset
out=$(render "$(fixture 5 9000 70 302400 20)")
has   "7d on pace to hit limit" "$out" "7d 70% (3d 12h) ⚠ limit in ~1d 12h"

# --- auto-compact warning ---
out=$(render "$(fixture 5 9000 5 500000 79)")
lacks "ctx below default warn" "$out" "compact soon"
out=$(render "$(fixture 5 9000 5 500000 80)")
has   "ctx at default warn"    "$out" "ctx 80% (51k/200k) ⚠ compact soon"
out=$(render "$(fixture 5 9000 5 500000 60)" CLAUDE_WATCH_CTX_WARN=60)
has   "custom warn threshold"  "$out" "compact soon"
out=$(render "$(fixture 5 9000 5 500000 46)" CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50)
has   "honors autocompact override" "$out" "compact soon"
out=$(render "$(fixture 5 9000 5 500000 44)" CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=50)
lacks "below autocompact override"  "$out" "compact soon"

# --- burn-rate colors ---
raw=$(render_raw "$(fixture 92 9000 75 500000 20)")
has "5h red at 90%+"    "$raw" $'\033[38;2;224;108;117m5h 92%'
has "7d yellow at 70%+" "$raw" $'\033[38;2;229;192;123m7d 75%'

# --- git glyphs ---
repo="$TMP/repo"
git init -q -b main "$repo"
git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
echo a > "$repo/staged"; git -C "$repo" add staged
echo b > "$repo/untracked"
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has   "branch shown"     "$out" "main"
has   "staged glyph"     "$out" "+1"
has   "untracked glyph"  "$out" "?1"
out=$(render "$(fixture 5 9000 5 500000 20)")
lacks "no branch outside git" "$(printf "%s" "$out" | head -1)" "•"

echo c > "$repo/tracked"; git -C "$repo" add tracked
git -C "$repo" -c user.email=t@t -c user.name=t commit -q -m tracked
echo changed > "$repo/tracked"
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has "modified glyph" "$out" "~1"

# ahead/behind against an upstream
git init -q --bare "$TMP/remote.git"
git -C "$repo" remote add origin "$TMP/remote.git"
git -C "$repo" push -q -u origin main
git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m ahead1
git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m ahead2
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has   "ahead glyph"      "$out" "↑2"
lacks "no behind glyph"  "$out" "↓"
git -C "$repo" reset -q --hard HEAD~3
git -C "$repo" stash -q 2>/dev/null
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has   "behind glyph"     "$out" "↓1"

# slash in branch name, then detached HEAD shows the short sha
git -C "$repo" checkout -q -b feat/x-y
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has "branch with slash" "$out" "feat/x-y"
git -C "$repo" checkout -q --detach
sha=$(git -C "$repo" rev-parse --short=7 HEAD)
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has "detached shows sha" "$out" "• $sha"

# a hung git must not stall the statusline
mkdir -p "$TMP/slowbin"
printf '#!/bin/sh\nsleep 5\n' > "$TMP/slowbin/git"; chmod +x "$TMP/slowbin/git"
start=$(date +%s)
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")" PATH="$TMP/slowbin:$PATH" CLAUDE_WATCH_GIT_TIMEOUT=1)
elapsed=$(( $(date +%s) - start ))
if [ "$elapsed" -lt 4 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: slow git stalled render for ${elapsed}s"; fi
has "slow git still renders usage" "$out" "5h 5%"

# --- prompt cache countdown ---
cache() { fixture 5 9000 5 500000 20 | jq -c --argjson pc "$1" '. + {prompt_cache: $pc}'; }
out=$(render "$(cache '{"warm":true,"expires_at":'$((NOW+240))'}')")
has   "warm cache countdown" "$out" "| cache 4m"
raw=$(render_raw "$(cache '{"warm":true,"expires_at":'$((NOW+240))'}')")
has   "warm cache gray"      "$raw" $'\033[38;2;156;162;175mcache 4m'
raw=$(render_raw "$(cache '{"warm":true,"expires_at":'$((NOW+45))'}')")
has   "last minute yellow + seconds" "$raw" $'\033[38;2;229;192;123mcache 45s'
raw=$(render_raw "$(cache '{"warm":false,"expires_at":null}')")
has   "cold cache red"       "$raw" $'\033[38;2;224;108;117mcache cold'
out=$(render "$(cache '{"warm":true,"expires_at":'$((NOW-10))'}')")
has   "expired counts as cold" "$out" "cache cold"
out=$(render "$(fixture 5 9000 5 500000 20)")
lacks "no cache segment without data" "$out" "cache"

# --- line 3: ideogram / elevenlabs from the services cache ---
mkdir -p "$TMP/cache"
services() { printf '%s' "$1" > "$TMP/cache/services.json"; }
calm=$(fixture 5 9000 5 500000 20)
services '{"fetched_at":'$NOW',"ideogram":{"credits_left":352,"monthly_credits":2400,"resets_at":'$((NOW+561600))'},
  "elevenlabs":{"used":12345,"limit":100000,"resets_at":'$((NOW+7200))'}}'
out=$(render "$calm")
line3=$(printf '%s\n' "$out" | sed -n 3p)
has   "ideogram credits"       "$line3" "ideogram 352/2.4k cr (6d 12h)"
has   "elevenlabs chars"       "$line3" "elevenlabs 12k/100k chars (2h 0m)"
has   "services separated"     "$line3" "cr (6d 12h) • elevenlabs"
raw=$(render_raw "$calm")
has   "ideogram yellow at 85% used" "$raw" $'\033[38;2;229;192;123mideogram 352'
has   "elevenlabs gray when calm"  "$raw" $'\033[38;2;156;162;175melevenlabs 12k'
services '{"fetched_at":'$NOW',"ideogram":{"credits_left":-40,"monthly_credits":2400,"resets_at":'$((NOW+60))'},"elevenlabs":{"error":"key needs user_read"}}'
out=$(render "$calm")
has   "overdrawn ideogram"     "$out" "ideogram -40/2.4k cr"
has   "elevenlabs error shown" "$out" "elevenlabs key needs user_read"
services '{"fetched_at":'$NOW',"ideogram":{"credits_left":-1500,"monthly_credits":2400}}'
raw=$(render_raw "$calm")
has   "overdrawn caps red"     "$raw" $'\033[38;2;224;108;117mideogram -1.5k/2.4k cr'
services '{"fetched_at":'$NOW',"ideogram":{"error":"no ledger"},"elevenlabs":{"error":"no key"}}'
out=$(render "$calm")
has   "ideogram error shown"   "$out" "ideogram no ledger"
out=$(render "$calm" CLAUDE_WATCH_SERVICES=0)
lacks "services can be disabled" "$out" "ideogram"
[ "$(printf '%s\n' "$out" | wc -l)" -eq 2 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: disabled services still adds a line"; }
services 'not json'
out=$(render "$calm")
lacks "corrupt cache renders nothing" "$out" "ideogram"
has   "corrupt cache keeps line 2"    "$out" "5h 5%"

# stale or missing cache spawns the fetcher in the background, fresh doesn't
fetcher="$TMP/fetcher.sh"
printf '#!/bin/sh\nsleep 3; touch "%s/fetched"\n' "$TMP" > "$fetcher"
services '{"fetched_at":'$((NOW-301))'}'
start=$(date +%s)
render "$calm" CLAUDE_WATCH_FETCHER="$fetcher" > /dev/null
elapsed=$(( $(date +%s) - start ))
if [ "$elapsed" -lt 2 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: fetch blocked render for ${elapsed}s"; fi
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -e "$TMP/fetched" ] && break; sleep 0.5; done
if [ -e "$TMP/fetched" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: stale cache didn't run fetcher"; fi
rm -f "$TMP/fetched"
printf '#!/bin/sh\ntouch "%s/fetched"\n' "$TMP" > "$fetcher"
services '{"fetched_at":'$((NOW-10))'}'
render "$calm" CLAUDE_WATCH_FETCHER="$fetcher" > /dev/null; sleep 0.5
if [ -e "$TMP/fetched" ]; then fail=$((fail+1)); echo "FAIL: fresh cache ran fetcher"; else pass=$((pass+1)); fi
rm -f "$TMP/cache/services.json"
render "$calm" CLAUDE_WATCH_FETCHER="$fetcher" > /dev/null
for _ in 1 2 3 4 5 6; do [ -e "$TMP/fetched" ] && break; sleep 0.5; done
if [ -e "$TMP/fetched" ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: missing cache didn't run fetcher"; fi
out=$(render "$calm")
lacks "no line 3 without cache" "$out" "ideogram"

# --- robustness ---
printf 'not json' | CLAUDE_WATCH_NOW=$NOW bash "$SCRIPT" > /dev/null 2>&1
rc=$?; if [ "$rc" -eq 0 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: malformed payload exit $rc"; fi
printf '%s' "$(fixture 5 9000 5 500000 20)" | CLAUDE_WATCH_NOW=$NOW bash "$SCRIPT" > /dev/null
rc=$?; if [ "$rc" -eq 0 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: calm render exit $rc"; fi
out=$(render '{"model":{"display_name":"$(touch '"$TMP"'/pwned)"},"workspace":{"current_dir":"'"$TMP/nogit"'"}}')
if [ -e "$TMP/pwned" ]; then fail=$((fail+1)); echo "FAIL: payload executed as shell"; else pass=$((pass+1)); fi
has "payload rendered literally" "$out" '$(touch'

# --- container badge ---
out=$(render "$(fixture 5 9000 5 500000 20)" REMOTE_CONTAINERS=1)
has "container badge" "$out" "⬢ container"

# --- git cache: keyed on session_id, TTL, invalidated by cd ---
gfix() { fixture 5 9000 5 500000 20 "$1" | jq -c '. + {session_id: "sess-1"}'; }
rm -rf "$TMP/cache"; git -C "$repo" checkout -q main 2>/dev/null; git -C "$repo" checkout -q -b cachebr
out=$(render "$(gfix "$repo")")
has "git cache first render" "$out" "cachebr"
ls "$TMP/cache"/git-sess-1.sh > /dev/null 2>&1 && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: git cache file not written"; }
git -C "$repo" checkout -q -b cachebr2
out=$(render "$(gfix "$repo")")
has   "fresh cache served"      "$out" "cachebr"
lacks "fresh cache hides change" "$out" "cachebr2"
out=$(render "$(gfix "$repo")" CLAUDE_WATCH_NOW=$((NOW+6)))
has "expired cache refetches" "$out" "cachebr2"
git -C "$repo" checkout -q -b cachebr3
out=$(render "$(gfix "$TMP/nogit")")
lacks "cd invalidates cache" "$(printf '%s' "$out" | head -1)" "cachebr"
out=$(render "$(fixture 5 9000 5 500000 20 "$repo")")
has "no session_id means no cache" "$out" "cachebr3"
rm -rf "$TMP/cache"

# --- prompt cache: never-observed sessions, recache cost ---
out=$(render "$(cache '{"warm":false,"caching_observed":false}')")
lacks "unobserved cache not flagged cold" "$out" "cache"
out=$(render "$(cache '{"warm":false,"caching_observed":true,"recache_tokens_if_cold":184000}')")
has "cold shows recache cost" "$out" "cache cold, ~184k to re-read"
out=$(render "$(cache '{"warm":false,"caching_observed":true}')")
has   "cold without cost" "$out" "cache cold"
lacks "cold without cost has no estimate" "$out" "re-read"

# --- narrow terminals: drop URL, then worktree, then shorten branch ---
git -C "$repo" remote set-url origin git@github.com:someone/a-rather-long-repository-name.git
git -C "$repo" checkout -q -b feature/a-very-long-branch-name-for-width
wide=$(render "$(fixture 5 9000 5 500000 20 "$repo")" COLUMNS=200 | head -1)
has "wide keeps URL" "$wide" "https://github.com/someone/a-rather-long-repository-name"
mid=$(render "$(fixture 5 9000 5 500000 20 "$repo")" COLUMNS=70 | head -1)
lacks "narrow drops URL" "$mid" "github.com"
has   "narrow keeps branch" "$mid" "feature/a-very-long-branch-name-for-width"
tiny=$(render "$(fixture 5 9000 5 500000 20 "$repo")" COLUMNS=40 | head -1)
has "tiny truncates branch" "$tiny" "…"
if [ "$(printf '%s' "$tiny" | wc -m)" -le 36 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: tiny line too wide: $tiny"; fi
unset_cols=$(render "$(fixture 5 9000 5 500000 20 "$repo")" | head -1)
has "no COLUMNS means no truncation" "$unset_cols" "github.com"

# --- real payload (captured from Claude Code 2.1.332) ---
real=$(cat test/fixtures/payload.json)
out=$(render "$real")
has   "real: model + effort"   "$out" "Sonnet 5.5 (medium)"
has   "real: repo url"         "$(printf '%s' "$out" | head -1)" "claude-watch"
has   "real: usage"            "$out" "5h 6% (2h 0m)"
has   "real: ctx tokens match used_percentage inputs" "$out" "ctx 10% (97k/1000k)"
has   "real: cache + hit ratio" "$out" "cache 4m 95% hit"
lacks "real: calm" "$out" "⚠"
# every field the script reads must be in the fixture, so doc drift fails here
for f in .model.display_name .effort.level .workspace.current_dir .context_window.used_percentage \
         .context_window.context_window_size .context_window.current_usage .rate_limits.five_hour.resets_at \
         .prompt_cache.warm .prompt_cache.caching_observed .prompt_cache.hit_ratio .prompt_cache.recache_tokens_if_cold \
         .workspace.repo.host .fast_mode; do
  if jq -e "$f != null" test/fixtures/payload.json > /dev/null; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: fixture lacks $f"; fi
done

# --- repo / PR / worktree / fast / vim / spend / cache-miss fields ---
git -C "$repo" checkout -q -b fieldsbr
j() { printf '%s' "$real" | jq -c --arg d "$repo" '.workspace.current_dir=$d | '"$1"; }
out=$(render "$(j '.workspace.repo={host:"gitlab.com",owner:"o",name:"r"}')" | head -1)
has   "repo from payload, any host" "$out" "https://gitlab.com/o/r"
out=$(render "$(j '.pr={number:42,url:"https://github.com/o/r/pull/42",review_state:"approved"}')" | head -1)
has   "PR badge" "$out" "#42 approved"
raw=$(render_raw "$(j '.pr={number:42,url:"https://github.com/o/r/pull/42",review_state:"changes_requested"}')")
has   "PR red when changes requested" "$raw" $'\033[38;2;224;108;117m'
has   "PR is an OSC 8 link" "$raw" $'\033]8;;https://github.com/o/r/pull/42\033\\#42 changes_requested'
raw=$(CLAUDE_WATCH_LINKS=0 render_raw "$(j '.pr={number:42,url:"https://x/42"}')")
lacks "links can be disabled" "$raw" $'\033]8'
out=$(render "$(j '.worktree={name:"feat-a"}')" | head -1)
has   "worktree marker" "$out" "wt:feat-a"
out=$(render "$(j '.fast_mode=true')" | head -1)
has   "fast mode tag" "$out" "(medium) fast"
out=$(render "$(j '.vim={mode:"NORMAL"}')")
has   "vim mode" "$out" "[NORMAL]"
out=$(render "$(j '.rate_limits.spend_limit={used_percentage:41.6}')")
has   "spend limit" "$out" "7d 1% (2d 0h) • spend 42%"
has   "spend pct"   "$out" "spend 42%"
out=$(render "$(j '.prompt_cache.warm=false | .prompt_cache.last_miss_cause="ttl_expired"')")
has   "cold shows miss cause" "$out" "cache cold (ttl_expired), ~97k to re-read"
out=$(render "$(j '.pr={number:7,review_state:"pending"} | .worktree={name:"w"}')" COLUMNS=60 | head -1)
if [ "$(printf '%s' "$out" | wc -m)" -le 56 ]; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: PR+worktree line too wide: $out"; fi

# --- effort ---
out=$(render '{"model":{"display_name":"Claude Opus 5.5"},"effort":{"level":"high"},"workspace":{"current_dir":"'"$TMP/nogit"'"}}')
has "effort suffix" "$out" "Opus 5.5 (high)"

# --- regression: no reliance on the old fetch-usage.sh / OAuth cache ---
lacks "no fetch-usage.sh call" "$(cat "$SCRIPT")" "fetch-usage"
lacks "no /tmp usage cache"    "$(cat "$SCRIPT")" ".claude_usage_cache"
[ ! -e fetch-usage.sh ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: fetch-usage.sh still in repo"; }
if jq -e '.hooks' settings.json >/dev/null 2>&1; then fail=$((fail+1)); echo "FAIL: settings.json still has hooks"; else pass=$((pass+1)); fi

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
