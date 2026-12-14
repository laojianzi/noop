#!/usr/bin/env bash
# End-to-end: sandbox data mirror synced to an offline fake of the Worker files API
# (HUB_SYNC_FAKE = the real cloud/src/files.ts over a local SQLite file), fake agent CLIs, run ticks.
set -euo pipefail
trap 'echo "FAIL: e2e.sh line $LINENO: $BASH_COMMAND" >&2' ERR
SRC=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export NOOP_HOME="$W" HUB_DATA="$W/data" HUB_HOST=pc HUB_SYNC_FAKE="$W/worker.sqlite"
cd "$SRC"; hub() { bun "$SRC/src/cli.ts" "$@"; }
hub init --primary >/dev/null
cd "$W/data"
cat > "$W/fake-agent" <<'F'
#!/usr/bin/env bash
p=$(cat)
if grep -q "You are the owner.s JUDGE" <<<"$p"; then echo '```json
{"verdict":"hold","answer":"A","reason":"new taste call"}
```'; exit; fi
if grep -q "You place tasks for an AI agent fleet" <<<"$p"; then
  echo '```json'; grep -oE '^- T-[0-9]+' <<<"$p" | sed 's/^- //' | awk 'BEGIN{printf "{"} {printf "%s\"%s\": {\"requires\": \"\", \"cli\": \"claude\", \"difficulty\": \"normal\"}", (NR>1?",":""), $0} END{print "}"}'; echo '```'; exit
fi
if grep -q "Decision D-" <<<"$p"; then echo '```json
{"status":"done","summary":"followed owner decision"}
```'
elif grep -q "^# Task T-[0-9]*: SPLIT" <<<"$p" && ! grep -q "Results from delegated subtasks" <<<"$p"; then echo '```json
{"status":"delegated","summary":"split in two","followups":[{"title":"part one","agent":"reviewer"},{"title":"part two","agent":"rust-maintainer"}]}
```'
elif grep -q "^# Task T-[0-9]*: part" <<<"$p"; then echo '```json
{"status":"done","summary":"part finished"}
```'
elif grep -q "^# Task T-[0-9]*: ASKME" <<<"$p"; then echo '```json
{"status":"needs_decision","summary":"prepared","question":"Ship it?","options":["A: yes","B: no"],"recommendation":"A","lessons":["owner likes options"]}
```'
else echo '```json
{"status":"done","summary":"did it","followups":[{"title":"child task","agent":"reviewer"}]}
```'; fi
F
chmod +x "$W/fake-agent"
cat > config.local.toml <<F
[fleet]
primary = "pc"
[clis.claude]
command = ["$W/fake-agent"]
[judge]
cli = "claude"
[autonomy]
batch_minutes = 0
[idle]
enabled = false
F
# judge uses 'claude' binary directly → shim PATH
mkdir -p "$W/bin"; ln -s "$W/fake-agent" "$W/bin/claude"; export PATH="$W/bin:$PATH"
sed -i.bak 's/^\[\[routine\]\]/[[routine_disabled]]/' config.toml && rm config.toml.bak
hub add "plain task" -a rust-maintainer >/dev/null
hub add "ASKME task" -a release-manager >/dev/null
hub add "windows only" -r os:windows >/dev/null
# how many tasks one tick runs depends on the host load (a busy macOS runner runs one), so tick until a condition holds
tick_until() { for _ in 1 2 3 4 5 6 7 8; do hub tick >/dev/null; eval "$1" && return; done; }
tick_until "test -f tasks/done/T-0001.md && grep -qs held: decisions/open/D-0001.md"
hub status
test -f tasks/done/T-0001.md || { echo "FAIL: T-0001 should be done"; exit 1; }
test -f tasks/blocked/T-0002.md && test -f decisions/open/D-0001.md
grep -q held: decisions/open/D-0001.md
ls tasks/*/T-0004.md >/dev/null  # follow-up created
grep -q parked tasks/inbox/T-0003.md
hub decide D-0001 "A。Use the prepared option."
tick_until "test -f tasks/done/T-0002.md"
test -f tasks/done/T-0002.md && test -f decisions/closed/D-0001.md
grep -q "owner likes options" agents/release-manager/memory.md
test "$(bun -e "import {Database} from 'bun:sqlite'; console.log(new Database('$W/worker.sqlite').query('SELECT COUNT(DISTINCT ts) AS n FROM history').get().n)")" -gt 5

# Score an explicit pick with a note, then check each free-text reply.
assert_decision_metrics() {
  hub metrics | bun -e '
import { deepStrictEqual } from "node:assert";
const { decisions, shadow_judge } = await Bun.stdin.json();
deepStrictEqual({
  scored: shadow_judge.scored,
  agreed: shadow_judge.agreed,
  accepted: decisions.owner_accepted_recommendation["release-manager"],
}, { scored: Number(process.argv[1]), agreed: 1, accepted: 1 });
console.log(`Decision metrics: ${shadow_judge.scored} replies, 1 agreement, 1 adoption`);
' "$1"
}
assert_decision_metrics 1

decision_count=1
for answer in "An alternative needs more evidence." "A better approach would be to wait."; do
  decision_count=$((decision_count + 1))
  decision=$(printf 'D-%04d' "$decision_count")
  OTHER=$(hub add "ASKME alternative" -a release-manager | tail -1)
  tick_until "test -f tasks/blocked/$OTHER.md && grep -qs held: decisions/open/$decision.md"
  hub decide "$decision" "$answer"
  tick_until "test -f tasks/done/$OTHER.md"
  assert_decision_metrics "$decision_count"
done
# onboarding: self-generated (routine) work waits for approval; owner-derived follow-ups do not
# Earlier tasks can leave a follow-up approval batch open. Close it before creating
# the routine: a newly proposed task cannot join a recently notified batch.
for proposal in decisions/open/P-*.md; do
  test -f "$proposal" || continue
  hub decide "$(basename "$proposal" .md)" none
done
ls tasks/done/T-0004.md >/dev/null   # follow-up of an owner task ran without approval
RT=$(bun -e "import {newTask,setApprovalGate} from '$SRC/src/core.ts'; import {needsApproval} from '$SRC/src/autonomy.ts'; import {loadConfig} from '$SRC/src/core.ts'; setApprovalGate(s=>needsApproval(loadConfig(),s)); console.log(newTask('routine job','x',{source:'routine:pr-review'}))")
test -f tasks/proposed/$RT.md
hub tick >/dev/null
P=$(ls decisions/open | grep '^P-' | head -1 | sed 's/.md//'); test -n "$P"
hub decide "$P" all
test -f tasks/inbox/$RT.md
tick_until "test -f tasks/done/$RT.md"
test -f tasks/done/$RT.md
# owner request → delegate → children run without approval → parent consolidates
SPL=$(hub add "SPLIT big job" | tail -1)
tick_until "grep -qs 'Results from delegated subtasks' tasks/done/$SPL.md"
grep -q "Results from delegated subtasks" tasks/done/$SPL.md
! grep -l "parent: $SPL" tasks/proposed/*.md 2>/dev/null

# Each tick runs in a new process. Keep the fixtures in the inbox after requeue so we can inspect their original IDs.
(
  cd "$SRC"
  bun - <<'JS'
import { P, writeDoc } from "./src/core";
const parked_at = new Date().toISOString();
const wake_at = new Date(Date.now() + 120 * 60_000).toISOString();
const fixtures = [
  ["T-9101", "ci", "exit 0"],
  ["T-9102", "ci", 'test -f "$NOOP_HOME/ci-ready"'],
  ["T-9103", "ci", 'test -f "$NOOP_HOME/ci-changed" && exit 2; exit 1'],
  ["T-9104", "human", 'test ! -f "$NOOP_HOME/owner-event"'],
  ["T-9105", "ci", "exit 0", "0 exit 0"],
];
for (const [id, wait_kind, wait_check, wait_check_base] of fixtures) {
  writeDoc(P("tasks", "waiting", `${id}.md`), {
    id, title: "Wait for " + id, agent: "lead", planned: parked_at, requires: "cli:wait-e2e-fixture",
    parked_at, wait_kind, wake_at: wait_kind === "ci" ? wake_at : undefined, wait_check, wait_check_base,
  }, "Wait fixture");
}
JS
)
hub tick >/dev/null
for id in T-9101 T-9105; do
  grep -qs '^resumed: yes$' "tasks/inbox/$id.md" || { echo "FAIL: $id did not resume on the first CI exit 0"; exit 1; }
  test ! -e "tasks/waiting/$id.md"
done
echo "CI already finished: first exit 0 requeues the task with or without a saved zero"
for id in T-9102 T-9103; do
  grep -q '^wait_check_base: 1 ' "tasks/waiting/$id.md"
  test ! -e "tasks/inbox/$id.md"
done
grep -q '^wait_check_base: 0 ' tasks/waiting/T-9104.md
test ! -e tasks/inbox/T-9104.md
echo "CI pending and human wait: original tasks remain parked"
touch "$W/ci-ready" "$W/ci-changed" "$W/owner-event"
hub tick >/dev/null
for id in T-9102 T-9103 T-9104; do
  grep -q '^resumed: yes$' "tasks/inbox/$id.md"
  test ! -e "tasks/waiting/$id.md"
done
echo "After restart: CI 1 to 0, CI 1 to 2, and human 0 to 1 requeue the original tasks"

# a second host joins and mirrors the same data
NOOP_HOME="$W/w2" HUB_DATA="$W/w2/data" HUB_HOST=w2 bun "$SRC/src/cli.ts" init --worker http://unused --token x >/dev/null
cmp tasks/done/T-0001.md "$W/w2/data/tasks/done/T-0001.md"
test ! -e "$W/w2/data/config.local.toml.pc" && ! grep -q fake-agent "$W/w2/data/config.local.toml"
echo "E2E OK"; cat journal/*.md
