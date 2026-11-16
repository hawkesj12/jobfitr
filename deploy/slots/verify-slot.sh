#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
# jobfitr — check a slot is actually fit to serve, BEFORE flipping to it.
#
#   sudo bash verify-slot.sh green
#
# Exists because "the service started" is a much weaker claim than "this slot will
# serve users well", and the gap between them is where today's bugs lived: a slot can
# be up and healthy while serving a pool frozen days ago, or while every Workday job
# in it has no description and therefore cannot rank or be read.
#
# Exit code is the verdict — non-zero means do not flip.
# ─────────────────────────────────────────────────────────────────────────────
set -uo pipefail

slot="${1:-}"
[[ -z "$slot" ]] && { echo "usage: verify-slot.sh <blue|green>" >&2; exit 2; }
port=$([[ "$slot" == blue ]] && echo 8000 || echo 8001)
base="http://127.0.0.1:${port}"
fail=0

say() { printf '%-46s %s\n' "$1" "$2"; }
bad() { say "$1" "✗ $2"; fail=1; }
ok()  { say "$1" "✓ $2"; }

echo "── verifying slot '${slot}' on :${port} ─────────────────────"

# 1. the service answers at all
health=$(curl -s --max-time 15 "${base}/api/health" 2>/dev/null)
if [[ -z "$health" ]]; then
	bad "service responds" "no answer from ${base}"
	echo; echo "VERDICT: DO NOT FLIP"; exit 1
fi
ok "service responds" "200"

jqv() { printf '%s' "$health" | python3 -c "import json,sys;print(json.load(sys.stdin).get('$1'))" 2>/dev/null; }

pool=$(jqv pool_size)
snapcount=$(jqv snapshot_count)
# THE SERVABLE count, not the raw one — see the ratio test below.
snapservable=$(jqv snapshot_servable)
imported=$(jqv snapshot_imported_at)
adz=$(jqv adzuna_ok)

# 2b. THE RELEASE'S OWN COLUMNS ARE ACTUALLY FILLED.
#
# This gate had no idea what a v2 store is supposed to contain. A slot rebuilt from a
# snapshot written by an OLDER job-radar comes up healthy in every other check here —
# service responds, pool the right size, snapshot fresh — with title_root, category and
# seniority at 0%. The board renders, every filter drawer is empty, and the title scorer
# runs on one surface instead of two. Nothing errors, so nothing here noticed.
#
# title_root is the tell: a 0.7.0 harvest fills it on 100% of rows, so anything near zero
# means the snapshot predates the engine. `rebuild_store.py` now refuses that rebuild
# outright — this is the second line of defence for a store that got there another way.
# ASK THE SLOT'S OWN CODE where its store is, rather than hardcoding a path.
#
# This line used to read `/opt/jobfitr/${slot}/data/jobs.db`, and on 2026-08-17 the store was
# consolidated to ONE shared file whose name carries the schema version
# (`/opt/jobfitr/data/jobs-v3.db`). The check did not fail — it fell through to the `skipped`
# branch below and stopped verifying anything, silently, for the rest of the day. That is the
# exact failure this file's own header warns about: a gate that stays green while asserting a
# promise the system no longer makes.
#
# Deriving it from `store.DB_PATH` — with the same env file the units load — means a future
# schema bump or env change moves the check automatically instead of quietly retiring it.
db=$(
	"/opt/jobfitr/${slot}/jobfitr/.venv/bin/python" - "$slot" <<-'PY' 2>/dev/null
		import os, sys
		sys.path.insert(0, f"/opt/jobfitr/{sys.argv[1]}/jobfitr")
		for line in open("/etc/jobfitr/jobfitr.env"):
		    line = line.strip()
		    if line and not line.startswith("#") and "=" in line:
		        k, v = line.split("=", 1)
		        os.environ.setdefault(k, v.strip('"').strip("'"))
		from jobfitr import store
		print(store.DB_PATH)
	PY
)
fillpy='import sqlite3,sys
c=sqlite3.connect("file:%s?mode=ro"%sys.argv[1],uri=True)
n=c.execute("SELECT count(*) FROM jobs").fetchone()[0]
if not n: print("STALE|no rows"); raise SystemExit
def f(col): return c.execute("SELECT count(*) FROM jobs WHERE \"%s\" IS NOT NULL AND \"%s\" <> \x27\x27"%(col,col)).fetchone()[0]
r=f("title_root")
print(("OK" if r*2>n else "STALE")+"|"+" · ".join("%s %.0f%%"%(k,100*f(k)/n) for k in ("title_root","category","seniority")))'
if [[ -r "$db" ]]; then
	fillrep=$(python3 -c "$fillpy" "$db" 2>/dev/null)
	case "${fillrep%%|*}" in
	OK) ok "new-schema columns" "${fillrep#*|}" ;;
	STALE) bad "new-schema columns" "${fillrep#*|} — rebuilt from a PRE-0.7.0 snapshot; re-harvest then rerun rebuild_store.py" ;;
	*) bad "new-schema columns" "could not read ${db}" ;;
	esac
else
	# A FAILURE, not a skip. "I could not check" is not "it is fine", and reporting it as a
	# neutral dash is how this check spent a day asserting nothing. If the store genuinely
	# cannot be read from here, the slot cannot serve from it either.
	bad "new-schema columns" "cannot read the store at '${db:-<path not resolved>}' — the slot serves from it, so this must be readable; check JOBFITR_DB_DIR in /etc/jobfitr/jobfitr.env and the file's owner"
fi

# 2. the pool is not just NON-EMPTY but the right SIZE. A fixed >1000 floor let a
#    harvest that silently dropped 90% of the depth lane pass (the pool is ~34k). Gate
#    on the ratio to what the slot should be serving: the pool is the snapshot plus
#    live-fetch accumulation, so it should meet or exceed the snapshot; below 70% of
#    it means the slot under-ingested. Keep a small absolute floor for a cold snapshot.
#
#    COMPARE AGAINST snapshot_SERVABLE, NOT snapshot_count. `count` is every harvested
#    row; the pool can only ever hold the rows that survive US-only intake. Those were
#    the same number while nothing was filtered, and stopped being the same the moment
#    the intake filter started dropping ~18% — at which point this gate reported
#    DO NOT FLIP for a perfectly healthy slot, because on a freshly rebuilt one (which
#    is exactly when the gate runs) the ratio lands near 0.67 against a 0.70 floor.
#    A gate that fails for its own reasons is worse than no gate: it trains you to
#    override it. Falls back to snapshot_count for a snapshot written before the field.
if ! [[ "$pool" =~ ^[0-9]+$ ]] || [[ "$pool" -lt 500 ]]; then
	bad "pool size" "only ${pool} jobs — the slot has not ingested a snapshot"
else
	basis="$snapservable"
	label="servable"
	if ! [[ "$basis" =~ ^[0-9]+$ ]] || [[ "$basis" -eq 0 ]]; then
		basis="$snapcount"
		label="total (pre-filter — old snapshot)"
	fi
	if [[ "$basis" =~ ^[0-9]+$ ]] && [[ "$basis" -gt 0 ]] &&
		[[ $((pool * 10)) -lt $((basis * 7)) ]]; then
		bad "pool size" "${pool} jobs is <70% of the ${basis} ${label} — under-ingested"
	else
		ok "pool size" "$(printf "%'d" "$pool") jobs (${basis} ${label}, ${snapcount} harvested)"
	fi
fi

# 3. THE ONE THAT BIT US: is the slot serving a CURRENT snapshot, or a frozen one?
snap_mtime=$(stat -c %Y /opt/jobfitr/data/jobs.json 2>/dev/null || echo 0)
if [[ "$imported" == "None" || -z "$imported" ]]; then
	bad "snapshot ingested" "never — this slot will serve a stale pool forever"
else
	imported_epoch=$(date -d "$imported" +%s 2>/dev/null || echo 0)
	age=$(( (snap_mtime - imported_epoch) / 3600 ))
	if [[ "$age" -le 24 ]]; then
		ok "snapshot ingested" "$imported (current)"
	else
		bad "snapshot ingested" "$imported — ~${age}h behind the latest harvest"
	fi
fi

# 4. keys present (a slot with no Adzuna key silently loses the live-fetch lane)
[[ "$adz" == "True" ]] && ok "adzuna configured" "yes" || bad "adzuna configured" "no key"

# 5. real searches return real, diverse results. Test several titles, INCLUDING the
#    ones that expose a broken diversity cap: "nurse" and "driver" are dominated by a
#    few huge employers (Veterans Health Administration, McLane), so a cap that only
#    reorders instead of filtering fails here while "engineer" passes. That exact gap
#    shipped once — the gate must cover it.
# The search log's path comes from the service's own env file, so this checks the
# CONFIGURED location rather than a guess. Unset is a legitimate config (logging off).
searchlog=$(sed -n 's/^[[:space:]]*JOBFITR_SEARCH_LOG=//p' /etc/jobfitr/jobfitr.env 2>/dev/null \
	| tr -d "\"'" | tail -1)
searchlog_before=0
if [[ -n "$searchlog" && -f "$searchlog" ]]; then
	searchlog_before=$(wc -l < "$searchlog")
fi

for title in engineer nurse driver; do
	# "probe":true keeps these three out of the quality digest — see searchlog.record.
	res=$(curl -s --max-time 45 -X POST "${base}/api/candidates" \
		-H 'Content-Type: application/json' \
		-d "{\"titles\":[\"${title}\"],\"location\":\"\",\"probe\":true}" 2>/dev/null)
	if [[ -z "$res" ]]; then
		bad "search: ${title}" "/api/candidates returned nothing"
		continue
	fi
	# The response goes via a FILE, not argv. It used to be passed as a command-line
	# argument, which worked while a board was ~50 rows and broke the moment the delivery
	# cap went to 200 with descriptions attached: execve() has a hard ARG_MAX, so the gate
	# started dying with "Argument list too long" and reporting DO NOT FLIP for a slot that
	# was fine. A gate that fails for its own reasons is worse than no gate — it trains you
	# to override it.
	tmp=$(mktemp /tmp/verify-slot.XXXXXX.json)
	printf '%s' "$res" > "$tmp"
	TITLE="$title" JSON_FILE="$tmp" python3 - <<'PY'
import json, os, sys
from collections import Counter
t = os.environ["TITLE"]
with open(os.environ["JSON_FILE"]) as fh:
    d = json.load(fh)
jobs = d.get("jobs", [])
n = len(jobs)
comp = Counter(j.get("company") for j in jobs)
top = comp.most_common(1)[0][1] if comp else 0
# Readability is judged on the TOP OF THE BOARD, not the whole delivered set. The 0.7
# threshold was calibrated when a board was 50 rows, where it measured exactly what a
# user reads. Step 1.3 raised the delivery cap to 200, and the extra 150 are a tail that
# was previously never sent at all — measured on the live 'engineer' board, ranks 1-75
# are 96% readable while ranks 76-125 are 28%, so the whole-set average failed a board
# whose visible part is fine. Judging the head is a HIGHER bar for what matters, not a
# lowered one.
HEAD = 50
head = jobs[:HEAD]
withdesc = sum(1 for j in head if (j.get("description") or "").strip())
tail_desc = sum(1 for j in jobs if (j.get("description") or "").strip())

ok_n = n > 0
ok_desc = not head or withdesc >= len(head) * 0.8

# THE DENSE ARM IS LIVE. This replaced a `parts` sums to `points` check, which gated the
# scoreboard — deleted 2026-08-20 along with /api/score, so it was asserting arithmetic on
# fields that no longer exist and would have failed every row of a healthy slot.
#
# `semantic` is the right successor because its failure is SILENT and was real: the vector
# builder had no caller at all, so every harvest added rows nothing embedded, and on
# 2026-08-20 97% of Louisville rows in the pool had no vector while every dashboard read
# healthy. semantic.available() only proves the FILE is there, so a False here means the
# extra did not install or the file never shipped — the loud half of that failure.
ok_math = bool(d.get("semantic"))

# Not a cap — a smoke alarm. One employer owning the ENTIRE board means retrieval or
# dedup broke, which is a different thing from an employer legitimately dominating a niche.
ok_sane = n == 0 or top < n

good = ok_n and ok_desc and ok_math and ok_sane
mark = "✓" if good else "✗"
print(f"{'search: '+t:<40} {mark} {n} results · {len(comp)} companies · "
      f"max {top}/one · {withdesc}/{len(head)} readable in the head, {tail_desc}/{n} overall"
      + ("" if ok_math else " · SEMANTIC ARM DARK"))
sys.exit(0 if good else 1)
PY
	rc=$?
	rm -f "$tmp"
	[[ $rc -ne 0 ]] && fail=1
done

# 6. the search log actually received those three searches.
#
# This check exists because EVERY way the log can be broken is silent. record() swallows
# all exceptions on purpose (the observer must never take down the thing it observes), so
# a missing ReadWritePaths, a wrong owner, or a full disk all present identically: a file
# that simply stays empty, discovered weeks later when you sit down to review a month of
# searches and there are none. The three searches above just ran; if the log is
# configured and did not grow, it is broken NOW, while there is still a gate to fail.
# THE WRITER MOVED. /api/score wrote these lines and it is gone; `server.py` no longer
# imports searchlog at all. Only chat.search_jobs and chat.turn do, so the probe has to be
# a real conversation — and a bare "hi" will not do it, because the model interviews before
# it searches. One message carrying everything makes it search on the first turn.
#
# This costs one metered conversation per deploy (about $0.10-0.30 on sonnet-5.5; it was
# ~$0.01 on the cheap bench models) and it is
# worth more than the three free ones above: it is the ONLY gate that proves the whole
# product works on this slot — key reachable, tool loop running, retrieval answering, log
# writing — rather than proving retrieval alone.
chat_probe=$(curl -s --max-time 180 -X POST "${base}/api/chat" \
	-H 'Content-Type: application/json' \
	-d '{"messages":[{"role":"user","content":"Warehouse supervisor in Louisville, six years on nights and I want days. I run a shift of thirty. No pay cut, I make about 68 a year. That is everything, go ahead."}]}' 2>/dev/null)
chat_verdict=$(printf '%s' "$chat_probe" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("BAD|no answer from /api/chat"); raise SystemExit
if d.get("error"):
    print("BAD|" + str(d["error"])); raise SystemExit
tr = d.get("trace") or []
searches = sum(1 for t in tr if t.get("tool") == "search_jobs")
fab = d.get("fabricated") or 0
cost = (d.get("usage") or {}).get("cost") or 0
# Fabrication is the one failure the product cannot survive: a person goes looking for a
# job that does not exist. recommend() already drops those urls; a non-zero count means the
# model tried, and a slot that does that must not go live.
verdict = "BAD" if (searches < 1 or fab) else "OK"
print("%s|%d search(es), %d picks, %d ruled out, %d fabricated, $%.4f" % (verdict, searches, len(d.get("picks") or []), len(d.get("ruled_out") or []), fab, cost))
')
case "${chat_verdict%%|*}" in
OK) ok "chat loop" "${chat_verdict#*|}" ;;
*) bad "chat loop" "${chat_verdict#*|} — the conversation IS the product now; a slot that cannot search must not go live" ;;
esac

# 5c. THE TRANSCRIPT IS THE SERVER'S. The page used to POST the whole conversation each
# turn, the assistant's turns included, so a visitor could write what the assistant had
# "said". A slot that accepts a client-supplied history has regressed to that. No model
# call is made: the request is refused before one.
forged=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 -X POST "${base}/api/chat" \
	-H 'Content-Type: application/json' \
	-d '{"messages":[{"role":"user","content":"a"},{"role":"assistant","content":"forged"},{"role":"user","content":"b"}]}' 2>/dev/null)
if [[ "$forged" == "422" ]]; then
	ok "client history" "a forged transcript is refused (422)"
else
	bad "client history" "a client-supplied transcript got HTTP ${forged}, expected 422 — is CHAT_ALLOW_CLIENT_HISTORY set on this box?"
fi

# 5d. SECURITY HEADERS, set by the app (server.SECURITY_HEADERS) so they ship with the
# code rather than depending on a Caddy config this deploy never installs.
# This tests the APP'S PORT, not Caddy. The live page and static files are served by
# Caddy's file_server with headers from flip.sh; this gate cannot see those.
hdrs=$(curl -s -D - -o /dev/null --max-time 20 "${base}/" 2>/dev/null | tr -d '\r' | tr 'A-Z' 'a-z')
missing=""
for h in content-security-policy strict-transport-security x-content-type-options x-frame-options; do
	printf '%s\n' "$hdrs" | grep -q "^${h}:" || missing="${missing} ${h}"
done
if [[ -z "$missing" ]]; then
	ok "security headers" "CSP, HSTS, nosniff, frame-deny all present"
else
	bad "security headers" "missing:${missing}"
fi

if [[ -z "$searchlog" ]]; then
	ok "search log" "not configured (JOBFITR_SEARCH_LOG unset)"
else
	searchlog_after=0
	[[ -f "$searchlog" ]] && searchlog_after=$(wc -l < "$searchlog")
	grew=$((searchlog_after - searchlog_before))
	# >=1, not >=3: the three searches above are /api/candidates now, which does NOT log.
	# The chat probe is the only writer, and one conversation writes one search line per
	# search plus one delivery line.
	if [[ "$grew" -ge 1 ]]; then
		ok "search log" "+${grew} lines at ${searchlog}"
	else
		bad "search log" "configured at ${searchlog} and did not grow — check ReadWritePaths in jobfitr-web@.service, then owner"
	fi
fi

# ─────────────────────────────────────────────────────────────────────────────
# 6b. LOCAL SEARCH STILL WORKS — the check that would have caught 2026-08-17.
#
# On that day an intake policy removed 92.6% of in-metro results across four metros and
# nothing noticed: the frozen corpus and the 57 synthetic profiles both skew remote/tech, and
# local jobs mostly arrive on the LIVE lane, which the harness structurally cannot exercise.
# `CLAUDE.md`'s flagship local test went from 36 jobs led by Louisville/Watson/New Albany to
# FOUR, none of them local, and every other gate here stayed green.
#
# ASSERT LOCALITY AND SOURCE SPREAD, NOT A COUNT. A `>= N results` gate is both brittle (a
# genuinely quiet market fails it) and blind — that regression returned 4 results, which any
# sane threshold would have passed, while every one of them was out of state. Locality is the
# property that actually collapsed (10 in-metro -> 0), and source spread catches the class:
# "a change silently removed an entire source from local results", whatever causes it next.
#
# Carries "probe":true like the searches above, so it does not pollute the search digest.
locality=$(curl -s --max-time 90 -X POST "${base}/api/candidates" \
	-H 'Content-Type: application/json' \
	-d '{"titles":["Warehouse Supervisor"],"location":"Louisville, KY","probe":true}' |
	python3 -c '
import json, re, sys
try:
    jobs = json.load(sys.stdin).get("jobs", [])
except Exception:
    print("BAD|no answer"); raise SystemExit
if not jobs:
    print("BAD|no results at all for a Louisville warehouse search"); raise SystemExit
near = re.compile(r"louisville|jefferson|shepherdsville|new albany|clark county|floyd|\bKY\b|\bIN\b", re.I)
local = sum(1 for j in jobs if near.search(j.get("location") or ""))
srcs = {j.get("source") for j in jobs if j.get("source")}
share = local / len(jobs)
verdict = "OK" if (share >= 0.5 and len(srcs) >= 3) else "BAD"
print(f"{verdict}|{local}/{len(jobs)} in-metro ({share:.0%}), {len(srcs)} sources: {sorted(srcs)}")
')
case "${locality%%|*}" in
OK) ok "local search" "${locality#*|}" ;;
*) bad "local search" "${locality#*|} — expected >=50% in-metro and >=3 sources; a change has removed a source from LOCAL results (see store.CARRIED_AGGREGATORS)" ;;
esac

# ─────────────────────────────────────────────────────────────────────────────
# 7. the board universe reached the box, and is not stale.
#
# `deploy/board-universe.json` is the ENTIRE input to board discovery. Production cannot
# mine Common Crawl — its CDX host refuses this box's IP (TCP 443 rejected in 53-87ms) — so
# the file is generated off-box monthly and deployed like code. A unit test cannot know
# whether it arrived; this script is the only thing that runs HERE.
#
# Same argument that put the search-log write-probe above: `discover_new` reports a missing
# universe and carries on, by design, so the symptom is a nightly line nobody reads rather
# than a failure. Gate it while there is still a gate to fail.
# The slot's own checkout, so this verifies the file in the build being tested rather than
# whatever the active slot happens to hold.
universe="/opt/jobfitr/${slot}/jobfitr/deploy/board-universe.json"
if [[ ! -f "$universe" ]]; then
	bad "board universe" "MISSING at ${universe} — discovery is dark; regenerate OFF-box with 'python scripts/mine_universe.py' and redeploy"
else
	ustat=$(python3 - "$universe" <<'PY'
import json, sys
from datetime import datetime
from zoneinfo import ZoneInfo
ET = ZoneInfo("America/New_York")
try:
    doc = json.load(open(sys.argv[1]))
except Exception as e:
    print(f"BAD unreadable ({type(e).__name__})"); raise SystemExit
boards = doc.get("boards") or []
meta = doc.get("meta") or {}
counts = meta.get("counts") or {}
gh = counts.get("greenhouse", 0)
stamp = meta.get("generated_at", "")
try:
    then = datetime.fromisoformat(stamp)
    if then.tzinfo is None:
        then = then.replace(tzinfo=ET)
    age = int((datetime.now(ET) - then).total_seconds() // 86400)
except Exception:
    age = -1
# 500 greenhouse boards is a floor, not a target: the mined set is ~4,300 and the ledger
# already held 916 before any of this, so anything under 500 means the file is truncated or
# was generated against the wrong host — which is exactly the failure that started this work
# (the retired boards.greenhouse.io).
if gh < 500:
    print(f"BAD only {gh} greenhouse boards (expected >500) — truncated or wrong host?")
elif age < 0:
    print(f"BAD {len(boards)} boards but generated_at is missing/unparseable — cannot judge staleness")
elif age > 45:
    print(f"STALE {len(boards)} boards, generated {age}d ago (>45) from {meta.get('crawl','?')}")
else:
    print(f"OK {len(boards)} boards ({gh} greenhouse), {age}d old, {meta.get('crawl','?')}")
PY
	)
	case "$ustat" in
	OK*) ok "board universe" "${ustat#OK }" ;;
	# STALE does NOT block a flip. The file being a month old is a missed monthly refresh,
	# not a broken deploy, and blocking production over it would train you to override the
	# gate — the lesson this script already records about ARG_MAX.
	STALE*) ok "board universe" "⚠ ${ustat#STALE }  — regenerate off-box when convenient" ;;
	*) bad "board universe" "${ustat#BAD }" ;;
	esac
fi

echo
if [[ "$fail" -eq 0 ]]; then
	echo "VERDICT: OK to flip  →  sudo bash flip.sh"
	exit 0
fi
echo "VERDICT: DO NOT FLIP — fix the ✗ items first"
exit 1
