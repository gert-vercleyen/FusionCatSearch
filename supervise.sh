#!/usr/bin/env bash
# supervise.sh
#
# Goes through codes.txt and runs run_ring.wls on one ring at a time, unattended.
#  - a ring with summary.wxf (done) or failed.txt (given up) is skipped
#  - if Mathematica crashes, the ring is tried once more (MAX_ATTEMPTS), then marked failed
#  - out of memory: marked failed at once, since a retry would hit the same limit
#  - if no file in the ring's folder (logs included) changed for STALL_SECONDS,
#    the run is killed and the ring is marked failed as "stalled"
#  - after every ring (finished, crashed, stalled) everything is committed and pushed;
#    if that push fails, only the results and one log per ring are pushed
#  - files over GitHub's 100 MB limit are split (.wxf results) or left out (anything else)
#  - every outcome goes into status.csv; current.txt is refreshed every HEARTBEAT_SECONDS
#  - if Mathematica cannot start at all (licence, missing package), no ring is blamed:
#    it waits and tries again
#
# Settings: change them below, or put them in fusion_search.conf next to this script
# (plain lines like  BASEDIR=/home/me/fusion-search-results ), or set them in the environment.

set -u
set -o pipefail
set -m   # every worker gets its own process group, so a stalled run can be killed with its kernel

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
[[ -f "$SCRIPT_DIR/fusion_search.conf" ]] && source "$SCRIPT_DIR/fusion_search.conf"

: "${BASEDIR:=$HOME/fusion-search-results}"   # a git clone of the results repository
: "${CODES_FILE:=$BASEDIR/codes.txt}"         # one code per line, e.g. 6_1_0_5
: "${WOLFRAMSCRIPT:=wolframscript}"            # give the full path when started from cron
: "${WORKER:=$SCRIPT_DIR/run_ring.wls}"
: "${MAKE_CODES:=$SCRIPT_DIR/make_codes.wls}"
: "${MAX_MEMORY_BYTES:=96000000000}"           # passed to MemoryConstrained
: "${MAX_ATTEMPTS:=2}"                         # crashes allowed per ring before it is marked failed
: "${STALL_SECONDS:=86400}"                    # 24 hours without any write in the ring's folder
: "${CHECK_INTERVAL:=60}"                      # seconds between checks on a running ring
: "${HEARTBEAT_SECONDS:=21600}"                # push current.txt every 6 hours while a ring runs
: "${BRANCH:=main}"
: "${SSH_KEY:=}"                               # e.g. $HOME/.ssh/fusion_deploy_key
: "${BIG_FILE_MB:=95}"                         # GitHub refuses files over 100 MB
: "${SPLIT_MB:=90}"                            # size of the pieces a big result file is split into
: "${PUSH_TIMEOUT:=1800}"                      # seconds before a hanging push is given up
: "${ENV_FAIL_LIMIT:=3}"                       # Mathematica failing to start this often in a row ...
: "${ENV_RETRY_SECONDS:=3600}"                 # ... means waiting this long before the next try
: "${ENV_PAUSE_SECONDS:=60}"                   # wait after a single failed start
: "${KILL_GRACE:=60}"                          # seconds between SIGTERM and SIGKILL

STATUS="$BASEDIR/status.csv"
LOGFILE="$BASEDIR/supervisor.log"
CURRENT="$BASEDIR/current.txt"

WORKER_PID=""
CUR_CODE=""
CUR_PREV_ATTEMPTS=""
SLEEP_PID=""

# ---------------------------------------------------------------- small helpers

now()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch() { date +%s; }

log() {
	printf '%s %s\n' "$(now)" "$*" >> "$LOGFILE"
	printf '%s %s\n' "$(now)" "$*"
}

status_row() {  # ring outcome attempt seconds note
	[[ -f "$STATUS" ]] || echo "time_utc,ring,outcome,attempt,seconds,note" > "$STATUS"
	local note=${5//,/;}
	echo "$(now),$1,$2,$3,$4,$note" >> "$STATUS"
}

with_timeout() {  # seconds command...
	local t=$1; shift
	if command -v timeout >/dev/null 2>&1; then timeout "$t" "$@"
	elif command -v gtimeout >/dev/null 2>&1; then gtimeout "$t" "$@"
	else "$@"
	fi
}

g() {
	git -C "$BASEDIR" -c user.name="fusion-search" -c user.email="fusion-search@localhost" \
		-c core.quotePath=false "$@"
}

# Waits without blocking signals, so a shutdown is handled at once
pause() {
	sleep "$1" &
	SLEEP_PID=$!
	wait "$SLEEP_PID" 2>/dev/null
	SLEEP_PID=""
}

# Modification time (seconds since 1970) of the newest file under a directory
newest_mtime() {
	local d=$1 t
	if find "$d" -maxdepth 0 -printf '' >/dev/null 2>&1; then
		t=$(find "$d" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -n 1)
		t=${t%.*}
	else
		t=$(find "$d" -type f -exec stat -f %m {} + 2>/dev/null | sort -n | tail -n 1)
	fi
	echo "${t:-0}"
}

file_size() { wc -c < "$1" 2>/dev/null | tr -d ' ' || echo 0; }

read_attempts() {
	local n=""
	[[ -f "$1/attempts.txt" ]] && n=$(tr -dc '0-9' < "$1/attempts.txt")
	echo "${n:-0}"
}

# Same format as Put in finding_cats.wl, so Get reads them back
write_attempts() { echo "$2" > "$1/attempts.txt"; }
mark_failed()    { printf '"%s"\n' "$2" > "$1/failed.txt"; }

# True while any process of the group is alive (zombies don't count)
group_alive() {
	ps -A -o pgid= -o stat= 2>/dev/null | awk -v pg="$1" '$1 == pg && $2 !~ /^Z/ { found = 1 } END { exit !found }'
}

kill_worker() {
	local pid=$1 i
	kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
	for ((i = 0; i < KILL_GRACE; i++)); do
		group_alive "$pid" || break
		sleep 1
	done
	if group_alive "$pid"; then
		kill -KILL -- "-$pid" 2>/dev/null
		sleep 2
	fi
	wait "$pid" 2>/dev/null
	if group_alive "$pid"; then
		log "WARNING: processes of ring $CUR_CODE survive SIGKILL (pgid $pid)"
	fi
}

# ---------------------------------------------------------------- lock

acquire_lock() {
	local lock="$BASEDIR/.supervisor.lock"
	if command -v flock >/dev/null 2>&1; then
		exec 9> "$lock"
		if ! flock -n 9; then echo "supervise.sh is already running for $BASEDIR"; exit 0; fi
	else
		local ld="$lock.d"
		if ! mkdir "$ld" 2>/dev/null; then
			local other
			other=$(cat "$ld/pid" 2>/dev/null)
			if [[ -n "$other" ]] && kill -0 "$other" 2>/dev/null && ps -p "$other" -o command= | grep -q supervise; then
				echo "supervise.sh is already running for $BASEDIR (pid $other)"; exit 0
			fi
			rm -rf "$ld"; mkdir "$ld" || exit 1
		fi
		echo $$ > "$ld/pid"
		LOCKDIR_FALLBACK=$ld
	fi
}

release_lock() { if [[ -n "${LOCKDIR_FALLBACK:-}" ]]; then rm -rf "$LOCKDIR_FALLBACK"; fi; return 0; }

on_signal() {
	trap - TERM INT HUP
	[[ -n "$SLEEP_PID" ]] && kill "$SLEEP_PID" 2>/dev/null
	if [[ -n "$WORKER_PID" ]]; then
		log "supervisor stopped by a signal while ring $CUR_CODE was running; it will be resumed next start"
		kill_worker "$WORKER_PID"
		# a shutdown or a manual stop is not the ring's fault
		[[ -n "$CUR_PREV_ATTEMPTS" ]] && write_attempts "$BASEDIR/$CUR_CODE" "$CUR_PREV_ATTEMPTS"
		status_row "$CUR_CODE" "interrupted" "-" "-" "supervisor stopped; attempt not counted"
	else
		log "supervisor stopped by a signal"
	fi
	release_lock
	exit 143
}

# ---------------------------------------------------------------- git

ensure_gitignore() {
	local gi="$BASEDIR/.gitignore" line
	touch "$gi"
	for line in '*.tmp' '.supervisor.lock' '.supervisor.lock.d/' 'nohup.out'; do
		grep -qxF -- "$line" "$gi" || echo "$line" >> "$gi"
	done
}

# Files over BIG_FILE_MB: results (.wxf) are split into pieces, everything else is left out
guard_big_files() {
	local f rel
	while IFS= read -r f; do
		rel=${f#"$BASEDIR"/}
		grep -qxF -- "/$rel" "$BASEDIR/.gitignore" && continue
		case "$rel" in
			*.wxf)
				split -b "${SPLIT_MB}m" "$f" "$f.part-"
				log "split $rel ($(( $(file_size "$f") / 1048576 )) MB) into pieces; join them with: cat $(basename "$rel").part-* > $(basename "$rel")"
				status_row "${rel%%/*}" "note" "-" "-" "$(basename "$rel") split into ${SPLIT_MB} MB pieces"
				;;
			*)
				log "left $rel out of git: over ${BIG_FILE_MB} MB"
				status_row "${rel%%/*}" "note" "-" "-" "$(basename "$rel") over ${BIG_FILE_MB} MB; not pushed"
				;;
		esac
		echo "/$rel" >> "$BASEDIR/.gitignore"
		g rm -q --cached --ignore-unmatch -- "$rel" >/dev/null 2>&1
	done < <(find "$BASEDIR" -path "$BASEDIR/.git" -prune -o -type f ! -name '*.tmp' -size +"${BIG_FILE_MB}"M -print 2>/dev/null)
}

PUSH_OUTPUT=""
do_push() {
	local rc
	PUSH_OUTPUT=$(with_timeout "$PUSH_TIMEOUT" git -C "$BASEDIR" push -q origin "HEAD:refs/heads/$BRANCH" 2>&1)
	rc=$?
	if [[ $rc -ne 0 ]] && grep -qiE 'non-fast-forward|fetch first|rejected.*behind' <<< "$PUSH_OUTPUT"; then
		# someone changed the repository on github.com: put our commits on top and try again
		log "remote has new commits; rebasing"
		if with_timeout "$PUSH_TIMEOUT" git -C "$BASEDIR" fetch -q origin "$BRANCH" 2>/dev/null \
			&& g rebase -q "origin/$BRANCH" >/dev/null 2>&1; then
			PUSH_OUTPUT=$(with_timeout "$PUSH_TIMEOUT" git -C "$BASEDIR" push -q origin "HEAD:refs/heads/$BRANCH" 2>&1)
			rc=$?
		else
			g rebase --abort >/dev/null 2>&1
			log "rebase failed; changes stay local"
		fi
	fi
	return $rc
}

unpushed_commits() { g rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 1; }

# Paths that are always pushed: top-level files, the files directly in a ring's folder
# (results, summary, failed.txt, attempts.txt, worker.log) and each log folder's log.nb
is_light() { [[ "$1" =~ ^[^/]+$ || "$1" =~ ^[^/]+/[^/]+$ || "$1" =~ ^[^/]+/log_[^/]+/log\.nb$ ]]; }

# Commit everything and push. If the push is refused, push only the light files and
# stop trying to push the rest of those rings' log folders.
sync_repo() {
	local msg=$1 heavy=() f d
	ensure_gitignore
	guard_big_files
	g add -A . >/dev/null 2>&1
	g diff --cached --quiet || g commit -q -m "$msg" >/dev/null
	[[ "$(unpushed_commits)" == 0 ]] && return 0

	if do_push; then log "pushed: $msg"; return 0; fi

	if grep -qiE 'could not resolve|timed out|network is unreachable|connection refused|connection reset|no route to host' <<< "$PUSH_OUTPUT"; then
		log "push failed, no network? Will try again after the next ring. ($(head -n 2 <<< "$PUSH_OUTPUT" | tr '\n' ' '))"
		return 1
	fi

	log "push failed ($(head -n 3 <<< "$PUSH_OUTPUT" | tr '\n' ' ')); pushing only results and one log per ring"
	g reset -q --mixed "origin/$BRANCH"
	while IFS= read -r f; do
		[[ -z "$f" ]] && continue
		if is_light "$f"; then g add -- "$f"; else heavy+=("$f"); fi
	done < <(g ls-files --others --modified --exclude-standard)
	g diff --cached --quiet || g commit -q -m "$msg (results and one log per ring only)" >/dev/null

	if do_push; then
		log "pushed: $msg (results only)"
		# never try the left-out log files again
		if [[ ${#heavy[@]} -gt 0 ]]; then
			printf '%s\n' "${heavy[@]}" | awk -F/ 'NF >= 3 { print $1 "/" $2 }' | sort -u | while IFS= read -r d; do
				grep -qxF -- "/$d/*" "$BASEDIR/.gitignore" && continue
				printf '/%s/*\n!/%s/log.nb\n' "$d" "$d" >> "$BASEDIR/.gitignore"
				status_row "${d%%/*}" "note" "-" "-" "small files in $(basename "$d") not pushed (push too large)"
			done
			g add -- .gitignore status.csv >/dev/null 2>&1
			g commit -q -m "leave out small log files that did not fit in a push" >/dev/null 2>&1
			do_push || log "push of .gitignore failed; will retry"
		fi
		return 0
	fi
	log "push of results only failed too ($(head -n 3 <<< "$PUSH_OUTPUT" | tr '\n' ' ')); will retry after the next ring"
	return 1
}

# Small push while a ring is running, so it is visible from abroad that the machine is alive
heartbeat() {
	local code=$1 attempt=$2 started=$3 last=$4
	{
		echo "Running ring $code (attempt $attempt) since $(date -u -d "@$started" +%FT%TZ 2>/dev/null || date -u -r "$started" +%FT%TZ)"
		echo "Last write in its folder: $(date -u -d "@$last" +%FT%TZ 2>/dev/null || date -u -r "$last" +%FT%TZ)"
		echo "This file was written: $(now)"
	} > "$CURRENT"
	g add -- current.txt status.csv supervisor.log >/dev/null 2>&1
	g diff --cached --quiet || g commit -q -m "heartbeat: ring $code" >/dev/null
	do_push >/dev/null 2>&1 || log "heartbeat push failed"
}

# ---------------------------------------------------------------- one ring

# Runs one attempt. Sets OUTCOME to done | out_of_memory | stalled | crashed | env_error
OUTCOME=""
run_attempt() {
	local code=$1 attempt=$2 dir="$BASEDIR/$1" wlog="$BASEDIR/$1/worker.log"
	local started last_hb t newest rc stalled=0

	mkdir -p "$dir"
	rm -f "$dir/worker_started.txt"   # the worker writes it once Anyonica is loaded
	echo "===== $(now) attempt $attempt =====" >> "$wlog"
	started=$(epoch)
	last_hb=$started

	"$WOLFRAMSCRIPT" -file "$WORKER" "$code" "$BASEDIR" "$MAX_MEMORY_BYTES" < /dev/null >> "$wlog" 2>&1 &
	WORKER_PID=$!
	log "ring $code: attempt $attempt started (pid $WORKER_PID)"

	while kill -0 "$WORKER_PID" 2>/dev/null && group_alive "$WORKER_PID"; do
		pause "$CHECK_INTERVAL"
		t=$(epoch)
		newest=$(newest_mtime "$dir")
		if (( t - newest > STALL_SECONDS )); then
			log "ring $code: nothing written for $(( (t - newest) / 3600 )) h; killing it"
			kill_worker "$WORKER_PID"
			stalled=1
			break
		fi
		if (( t - last_hb >= HEARTBEAT_SECONDS )); then
			heartbeat "$code" "$attempt" "$started" "$newest"
			last_hb=$t
		fi
	done

	if (( stalled )); then
		rc=137
	else
		wait "$WORKER_PID"
		rc=$?
	fi
	WORKER_PID=""
	ELAPSED=$(( $(epoch) - started ))
	EXIT_CODE=$rc

	if (( stalled )); then OUTCOME=stalled
	elif [[ -f "$dir/summary.wxf" ]]; then OUTCOME="done"
	elif [[ $rc -eq 3 ]]; then OUTCOME=out_of_memory
	elif [[ $rc -eq 10 || $rc -eq 11 || ! -f "$dir/worker_started.txt" ]]; then
		OUTCOME=env_error
	else OUTCOME=crashed
	fi
}

ENV_FAILS=0
# Runs a ring until it is done or given up
process_ring() {
	local code=$1 dir="$BASEDIR/$1" attempts
	mkdir -p "$dir"
	while :; do
		attempts=$(read_attempts "$dir")
		if (( attempts >= MAX_ATTEMPTS )); then
			mark_failed "$dir" "crashed"
			log "ring $code: started $attempts times without finishing; marked failed"
			status_row "$code" "failed_crashed" "$attempts" "-" "gave up after $attempts attempts"
			sync_repo "ring $code: failed after $attempts attempts"
			return
		fi
		CUR_CODE=$code
		CUR_PREV_ATTEMPTS=$attempts
		# counted before the run, so a crash that takes the machine down also counts
		write_attempts "$dir" $((attempts + 1))
		run_attempt "$code" $((attempts + 1))
		CUR_PREV_ATTEMPTS=""

		case $OUTCOME in
			done)
				ENV_FAILS=0
				log "ring $code: finished in ${ELAPSED}s"
				status_row "$code" "done" $((attempts + 1)) "$ELAPSED" ""
				sync_repo "ring $code: finished"
				return ;;
			out_of_memory)
				ENV_FAILS=0
				mark_failed "$dir" "out of memory"
				log "ring $code: out of memory; marked failed"
				status_row "$code" "out_of_memory" $((attempts + 1)) "$ELAPSED" "over $MAX_MEMORY_BYTES bytes"
				sync_repo "ring $code: out of memory"
				return ;;
			stalled)
				ENV_FAILS=0
				mark_failed "$dir" "stalled"
				log "ring $code: stalled; marked failed"
				status_row "$code" "stalled" $((attempts + 1)) "$ELAPSED" "no write for ${STALL_SECONDS}s"
				sync_repo "ring $code: stalled"
				return ;;
			crashed)
				ENV_FAILS=0
				log "ring $code: crashed (exit code $EXIT_CODE) after ${ELAPSED}s"
				status_row "$code" "crashed" $((attempts + 1)) "$ELAPSED" "exit code $EXIT_CODE"
				sync_repo "ring $code: crashed (attempt $((attempts + 1)))" ;;
			env_error)
				# Mathematica did not get as far as loading Anyonica: do not blame the ring
				write_attempts "$dir" "$attempts"
				ENV_FAILS=$((ENV_FAILS + 1))
				log "ring $code: Mathematica or Anyonica did not start (exit code $EXIT_CODE); see $code/worker.log"
				status_row "$code" "mathematica_did_not_start" "-" "$ELAPSED" "exit code $EXIT_CODE; ring not blamed"
				sync_repo "Mathematica did not start"
				if (( ENV_FAILS >= ENV_FAIL_LIMIT )); then
					log "Mathematica failed to start $ENV_FAILS times in a row; waiting ${ENV_RETRY_SECONDS}s"
					pause "$ENV_RETRY_SECONDS"
				else
					pause "$ENV_PAUSE_SECONDS"
				fi ;;
		esac
	done
}

# ---------------------------------------------------------------- main

main() {
	if ! g rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "BASEDIR=$BASEDIR is not a git clone of the results repository. See README.md."; exit 1
	fi
	acquire_lock
	trap on_signal TERM INT HUP

	if [[ -n "$SSH_KEY" ]]; then
		export GIT_SSH_COMMAND="ssh -i $SSH_KEY -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10"
	else
		export GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10"
	fi
	export GIT_TERMINAL_PROMPT=0

	if ! command -v "$WOLFRAMSCRIPT" >/dev/null 2>&1; then
		log "cannot find wolframscript ($WOLFRAMSCRIPT); set WOLFRAMSCRIPT to its full path in fusion_search.conf"
		exit 1
	fi
	if ! g rev-parse --verify -q "origin/$BRANCH" >/dev/null; then
		log "origin/$BRANCH not found: create the repository with a README on github.com and clone it"
		exit 1
	fi

	log "supervisor started (pid $$)"

	if [[ ! -s "$CODES_FILE" ]]; then
		log "making $CODES_FILE"
		"$WOLFRAMSCRIPT" -file "$MAKE_CODES" "$CODES_FILE" "$BASEDIR/AnyonicaVersion.txt" < /dev/null >> "$LOGFILE" 2>&1
		if [[ ! -s "$CODES_FILE" ]]; then log "could not make $CODES_FILE"; exit 1; fi
	fi
	sync_repo "supervisor started"

	local code
	exec 3< "$CODES_FILE"
	while IFS= read -r code <&3 || [[ -n "$code" ]]; do
		code=${code%%#*}
		code=${code//[[:space:]]/}
		[[ -z "$code" ]] && continue
		if [[ ! "$code" =~ ^[0-9]+(_[0-9]+)*$ ]]; then log "skipping line '$code' in codes file"; continue; fi
		[[ -f "$BASEDIR/$code/summary.wxf" || -f "$BASEDIR/$code/failed.txt" ]] && continue
		process_ring "$code"
	done
	exec 3<&-

	echo "All rings in $(basename "$CODES_FILE") are finished or failed: $(now)" > "$CURRENT"
	date -u +%FT%TZ > "$BASEDIR/finished.txt"
	log "all rings done"
	sync_repo "all rings done"
	release_lock
}

main "$@"
