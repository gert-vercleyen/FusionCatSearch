#!/bin/bash
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --time=00:05:00
#SBATCH --job-name=fusioncat-by-hand
#
# negishi_search.sh
#
# Runs the fusion category search (run_ring.wls, one ring at a time) on Purdue's Negishi
# cluster and pushes every finished ring to GitHub. Setup: see NEGISHI.md.
#
#   ./negishi_search.sh check                 one small test job: Mathematica, Anyonica, GitHub
#   ./negishi_search.sh start                 submit the jobs (run again any time to top them up)
#   ./negishi_search.sh start --only CODE...  the same, but only for these rings (a test first)
#   ./negishi_search.sh status                jobs in the queue, counts of rings, last log lines
#   ./negishi_search.sh push                  commit and push whatever is finished but not pushed
#   ./negishi_search.sh retry CODE...         give failed rings (e.g. 7_1_0_18) another go
#   ./negishi_search.sh redo CODE... | --all  compute finished rings again from the first stage,
#                                             with the Anyonica of the settings (old results kept)
#   ./negishi_search.sh compare [CODE...]     counts from before a redo next to the new ones
#   ./negishi_search.sh anyonica              put the Anyonica folder at the commit of the settings
#   ./negishi_search.sh stop [--after-ring]   cancel the jobs, or let them finish their ring
#
# WHAT THE JOBS USE. By default (QOS=normal) the jobs are ordinary jobs of your account:
# the cores they ask for are taken out of the account's cores until the job ends. The
# search never has more than MAX_CORES cores in running jobs on the regular nodes (partition
# cpu), and at most one job on the 1 TB nodes (partition highmem). Waiting jobs count too,
# except the ones that wait for other jobs of the search to end and then take over their cores.
# With QOS=standby the jobs on the regular nodes use idle cores instead: they are not
# taken out of the account, but such a job ends after 4 hours.
# Jobs only ever go to cpu/normal, cpu/standby or highmem/normal. The script
#   - calls sbatch in one place only (submit_job), which refuses anything else
#   - asks Slurm after each submission where the job went, and cancels the job if the
#     answer is not what was asked for
#   - checks again at the start of each job, before any computing
#
# MEMORY. A job gets about 2 GB per core on the regular nodes. LEVELS lists the job sizes,
# smallest first. Every ring starts in the smallest size. A ring that runs out of memory
# there goes to the next size, and after the largest one to the 1 TB nodes. Only a ring
# that runs out of memory in the last size is marked failed ("out of memory").
#
# What a job does: it takes the first ring in codes.txt that is not finished, that needs
# its size of job and that no other job is working on, runs run_ring.wls on it, commits
# and pushes the ring's folder, and takes the next one. Before it ends it submits the
# jobs that are needed next, within the limits above. A job that got nothing done never
# submits a job of its own size.
#
# Per ring:
#   - finished (summary.wxf): pushed
#   - out of memory: see MEMORY
#   - time: a ring gets MAX_RING_SECONDS (6 h) in each size of job. With QOS=normal a job
#     does not start a ring that it cannot give all of that time, so no ring is cut off by
#     the end of a job. Over the time: failed.txt = "timeout".
#     With QOS=standby a job ends after 4 hours and run_ring.wls can only pick up after a
#     finished stage, so a stage that does not finish in one whole job can never finish
#   - crash: tried again, MAX_ATTEMPTS times in all, then failed.txt = "crashed"
#   - Mathematica or Anyonica does not start: no ring is blamed. The job stops and one
#     new job is tried an hour later, ENV_FAIL_LIMIT times in a row at most
#
# ANYONICA. With ANYONICA_DIR set, Anyonica is loaded from that folder (a git clone) and
# from nowhere else; with ANYONICA_COMMIT set as well, no ring is started unless the
# folder is at exactly that commit. Each ring folder gets anyonica_used.csv: which result
# files were computed in which job with which Anyonica.
#
# Files it writes in the repository: the ring folders, negishi_status.csv (one row per
# outcome) and negishi.log. Everything else (claims, lock, job output) is in .negishi/,
# which is never committed.
#
# Settings: negishi.conf next to this script (see negishi.conf.example).

set -u
set -o pipefail

# ------------------------------------------------------------------ fixed
readonly CLUSTER=negishi
readonly JOB_NAME=fusioncat
readonly NODE_CORES=128                # cores of one node, regular and 1 TB nodes alike
readonly CPU_MB_PER_CORE=2000          # memory a job gets per core on the regular nodes (about)
readonly HIGHMEM_MB_PER_CORE=8000      # the same on the 1 TB nodes
readonly NORMAL_MAX_MINUTES=20160      # cpu/normal: two weeks
readonly STANDBY_MAX_MINUTES=240       # cpu/standby: 4 hours
readonly HIGHMEM_MAX_MINUTES=1440      # highmem: 24 hours
readonly STANDBY_ACCOUNT_CORES=14272   # standby cores all members of an account can use together
readonly HIGHMEM_MIN_CORES=65          # a job on the 1 TB nodes must use more than 64 cores

die() { echo "negishi_search.sh: $*" >&2; exit 1; }

# ------------------------------------------------------------------ settings

is_int() { [[ $1 =~ ^[0-9]+$ ]]; }

declare -A RING_CAP=()   # rings with a time of their own (LONG_RINGS)

# Seconds a ring may compute in one size of job
ring_cap() { echo "${RING_CAP[$1]:-$MAX_RING_SECONDS}"; }

# The sizes of job ("levels"), smallest first; filled by load_config
NLEVELS=0
L_PART=() L_QOS=() L_CORES=() L_JOBS=() L_MINUTES=() L_BYTES=()
MY_LEVEL=0     # inside a job: the level of this job

load_config() {
	SCRIPT_DIR=$1
	local conf="$SCRIPT_DIR/negishi.conf" v tok k prev=0 max_minutes need_minutes
	if [[ -f $conf ]]; then
		if grep -Eq '^[[:space:]]*((export|readonly|declare|typeset)[[:space:]]+(-[A-Za-z]+[[:space:]]+)*)?(CLUSTER|JOB_NAME|NODE_CORES)[+]?=' "$conf"; then
			die "negishi.conf sets CLUSTER, JOB_NAME or NODE_CORES. Those are not settings. Take the lines out."
		fi
		if grep -Eq '^[[:space:]]*(export[[:space:]]+)?(MAX_JOBS|CORES)[+]?=' "$conf"; then
			die "negishi.conf still has MAX_JOBS or CORES, from the first version of this script. They were replaced by LEVELS and MAX_CORES: see negishi.conf.example."
		fi
		# shellcheck source=/dev/null
		source "$conf"
	fi

	: "${ACCOUNT:=}"                      # your Slurm account, from the command: slist
	: "${QOS:=normal}"                    # normal: cores of the account. standby: idle cores, 4 hours per job
	: "${MAX_CORES:=64}"                  # cores in jobs on the regular nodes at the same time, at most
	: "${LEVELS:=16x4 64x1}"              # sizes of job on the regular nodes: CORESxJOBS, smallest first
	: "${HIGHMEM:=}"                      # yes: rings that need more go to the 1 TB nodes. Empty: yes with QOS=normal
	: "${HIGHMEM_CORES:=$NODE_CORES}"     # 128 cores is the whole node, about 1 TB
	: "${BASEDIR:=$SCRIPT_DIR}"           # the clone of the results repository
	: "${CODES_FILE:=$BASEDIR/codes.txt}" # one code per line, e.g. 6_1_0_5
	: "${WORKER:=$SCRIPT_DIR/run_ring.wls}"
	: "${MATHEMATICA_MODULE:=mathematica}" # e.g. mathematica/14.1
	: "${WOLFRAMSCRIPT:=}"                # empty: wolframscript (or wolfram) from the module
	: "${ANYONICA_DIR:=}"                 # a git clone of Anyonica. Empty: the Anyonica installed for Mathematica
	: "${ANYONICA_COMMIT:=}"              # the commit (all 40 characters) the clone must be at
	: "${ANYONICA_VERSION:=}"             # e.g. 0.9.29.0: no ring is computed with another version
	: "${ANYONICA_URL:=https://github.com/gert-vercleyen/Anyonica.git}"
	: "${MAX_RING_SECONDS:=21600}"        # 6 hours per ring, in each size of job
	: "${LONG_RINGS:=}"                   # rings with a time of their own: CODE=SECONDS, e.g. "7_1_4_7=72000"
	: "${MEMORY_PERCENT:=90}"             # share of the job's memory given to MemoryConstrained
	: "${MAX_ATTEMPTS:=2}"                # crashes per ring before it is marked failed
	: "${JOB_MINUTES:=}"                  # length of a job. Empty: 24 hours, or longer if MAX_RING_SECONDS needs it (4 hours on standby)
	: "${SYNC_RESERVE_SECONDS:=1200}"     # kept free at the end of a job for commit and push
	: "${MIN_SLICE_SECONDS:=900}"         # no ring is started with less job time left than this
	: "${BRANCH:=main}"
	: "${SSH_KEY:=}"                      # e.g. $HOME/.ssh/fusion_deploy_key
	: "${BIG_FILE_MB:=95}"                # GitHub refuses files over 100 MB
	: "${SPLIT_MB:=90}"                   # size of the pieces a big result file is split into
	: "${PUSH_TIMEOUT:=600}"              # seconds before a hanging push is given up
	: "${LOCK_WAIT_SECONDS:=600}"         # how long a job waits for another job's commit and push
	: "${ENV_FAIL_LIMIT:=6}"              # jobs in a row that may get nothing done (Mathematica does not start, ...)
	: "${ENV_RETRY_MINUTES:=60}"          # wait before the next try after such a job
	: "${MAX_GENERATIONS:=500}"           # a chain of jobs stops after this many, whatever happens
	: "${STARTUP_ALLOWANCE:=120}"
	: "${FRESH_TOLERANCE:=600}"
	: "${CAP_MARGIN:=60}"                 # a ring with less than this left of its time is not started again
	: "${STARTUP_SECONDS:=900}"           # Anyonica not loaded after this long: Mathematica hangs, stop it

	for v in MAX_RING_SECONDS MAX_CORES MEMORY_PERCENT MAX_ATTEMPTS SYNC_RESERVE_SECONDS HIGHMEM_CORES \
		MIN_SLICE_SECONDS BIG_FILE_MB SPLIT_MB PUSH_TIMEOUT LOCK_WAIT_SECONDS ENV_FAIL_LIMIT \
		ENV_RETRY_MINUTES MAX_GENERATIONS STARTUP_ALLOWANCE FRESH_TOLERANCE CAP_MARGIN STARTUP_SECONDS; do
		is_int "${!v}" || die "$v must be a whole number, not '${!v}'"
	done
	[[ -z $JOB_MINUTES ]] || is_int "$JOB_MINUTES" || die "JOB_MINUTES must be a whole number or empty, not '$JOB_MINUTES'"
	(( MEMORY_PERCENT >= 10 && MEMORY_PERCENT <= 100 )) || die "MEMORY_PERCENT must be between 10 and 100"
	(( MAX_RING_SECONDS >= 1 )) || die "MAX_RING_SECONDS must be at least 1"
	case "$QOS" in
		normal)  max_minutes=$NORMAL_MAX_MINUTES;  NO_CUT=1 ;;
		standby) max_minutes=$STANDBY_MAX_MINUTES; NO_CUT=0 ;;
		*) die "QOS must be normal or standby, not '$QOS'" ;;
	esac
	case "${HIGHMEM:-}" in
		"")      if [[ $QOS == normal ]]; then HIGHMEM=yes; else HIGHMEM=no; fi ;;
		yes|no)  ;;
		*) die "HIGHMEM must be yes or no, not '$HIGHMEM'" ;;
	esac
	[[ -z $ANYONICA_COMMIT || $ANYONICA_COMMIT =~ ^[0-9a-f]{40}$ ]] \
		|| die "ANYONICA_COMMIT must be all 40 characters of the commit (0-9, a-f), not '$ANYONICA_COMMIT'"
	[[ -z $ANYONICA_COMMIT || -n $ANYONICA_DIR ]] || die "ANYONICA_COMMIT is set but ANYONICA_DIR is not"
	[[ -z $ANYONICA_VERSION || $ANYONICA_VERSION =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "ANYONICA_VERSION must look like 0.9.29.0, not '$ANYONICA_VERSION'"
	RING_CAP=()
	local longest=$MAX_RING_SECONDS
	for tok in $LONG_RINGS; do
		[[ $tok =~ ^([0-9]+(_[0-9]+)*)=([0-9]+)$ ]] || die "LONG_RINGS: '$tok' is not CODE=SECONDS, like 7_1_4_7=72000"
		(( BASH_REMATCH[3] >= 1 )) || die "LONG_RINGS: '$tok' gives the ring no time"
		RING_CAP[${BASH_REMATCH[1]}]=${BASH_REMATCH[3]}
		(( BASH_REMATCH[3] > longest )) && longest=${BASH_REMATCH[3]}
	done

	# length of a job on the regular nodes
	if [[ -z $JOB_MINUTES ]]; then
		if [[ $QOS == standby ]]; then
			JOB_MINUTES=$STANDBY_MAX_MINUTES
		else
			JOB_MINUTES=1440
			need_minutes=$(( (longest + SYNC_RESERVE_SECONDS + STARTUP_ALLOWANCE + FRESH_TOLERANCE) / 60 + 2 ))
			(( need_minutes > JOB_MINUTES )) && JOB_MINUTES=$need_minutes
			(( JOB_MINUTES > max_minutes )) && JOB_MINUTES=$max_minutes
		fi
	fi
	(( JOB_MINUTES >= 5 && JOB_MINUTES <= max_minutes )) \
		|| die "JOB_MINUTES must be between 5 and $max_minutes: a job with QOS $QOS cannot run longer"

	# the sizes of job
	NLEVELS=0
	L_PART=(-) L_QOS=(-) L_CORES=(0) L_JOBS=(0) L_MINUTES=(0) L_BYTES=(0)
	for tok in $LEVELS; do
		[[ $tok =~ ^([0-9]+)x([0-9]+)$ ]] || die "LEVELS: '$tok' is not CORESxJOBS, like 16x8"
		local cores=${BASH_REMATCH[1]} jobs=${BASH_REMATCH[2]}
		(( cores >= 1 && cores <= NODE_CORES )) || die "LEVELS: $cores cores is not between 1 and $NODE_CORES (one node)"
		(( jobs >= 1 )) || die "LEVELS: '$tok' asks for no jobs"
		(( cores * 4 >= prev * 5 )) || die "LEVELS: sizes must go up, each at least a quarter larger than the one before ($prev, then $cores)"
		(( cores <= MAX_CORES )) || die "LEVELS has jobs of $cores cores, but MAX_CORES is $MAX_CORES: such a job could never be submitted"
		prev=$cores
		NLEVELS=$(( NLEVELS + 1 ))
		L_PART[NLEVELS]=cpu
		L_QOS[NLEVELS]=$QOS
		L_CORES[NLEVELS]=$cores
		L_JOBS[NLEVELS]=$jobs
		L_MINUTES[NLEVELS]=$JOB_MINUTES
		L_BYTES[NLEVELS]=$(( cores * CPU_MB_PER_CORE * 1048576 / 100 * MEMORY_PERCENT ))
	done
	(( NLEVELS >= 1 )) || die "LEVELS is empty"
	if [[ $HIGHMEM == yes ]]; then
		(( HIGHMEM_CORES >= HIGHMEM_MIN_CORES && HIGHMEM_CORES <= NODE_CORES )) \
			|| die "HIGHMEM_CORES must be between $HIGHMEM_MIN_CORES and $NODE_CORES: a job on the 1 TB nodes must use more than 64 cores"
		NLEVELS=$(( NLEVELS + 1 ))
		L_PART[NLEVELS]=highmem
		L_QOS[NLEVELS]=normal
		L_CORES[NLEVELS]=$HIGHMEM_CORES
		L_JOBS[NLEVELS]=1               # an account can run 128 cores there, and a job needs more than 64
		L_MINUTES[NLEVELS]=$HIGHMEM_MAX_MINUTES
		L_BYTES[NLEVELS]=$(( HIGHMEM_CORES * HIGHMEM_MB_PER_CORE * 1048576 / 100 * MEMORY_PERCENT ))
		(( L_BYTES[NLEVELS] * 10 > L_BYTES[NLEVELS - 1] * 11 )) \
			|| die "the job on the 1 TB nodes ($HIGHMEM_CORES cores) would not have more memory than the largest job of LEVELS"
	fi

	[[ -d $BASEDIR ]] || die "BASEDIR=$BASEDIR does not exist"
	BASEDIR=$(cd "$BASEDIR" && pwd -P) || die "cannot enter BASEDIR"
	if [[ -n $ANYONICA_DIR && -d $ANYONICA_DIR ]]; then
		ANYONICA_DIR=$(cd "$ANYONICA_DIR" && pwd -P) || die "cannot enter ANYONICA_DIR"
	fi

	STATE="$BASEDIR/.negishi"            # claims, locks, job output: local, never committed
	LOCK="$STATE/lock"
	SUBMIT_LOCK="$STATE/submit.lock"
	STATUS="$BASEDIR/negishi_status.csv"
	LOGFILE="$BASEDIR/negishi.log"
	PINNED_WLS="$STATE/run_ring_pinned.wls"
	# "start --only CODE..." leaves a short list of codes here; it then stands in for codes.txt
	ONLY_FILE="$STATE/only_codes.txt"
	set_job_seconds "$JOB_MINUTES"
}

# What a whole fresh job of the given length can give one ring
set_job_seconds() {  # minutes
	JOB_SECONDS=${FCS_TEST_JOB_SECONDS:-$(( $1 * 60 ))}   # the variable is for testing this script without waiting hours
	FULL_SLICE=$(( JOB_SECONDS - SYNC_RESERVE_SECONDS - STARTUP_ALLOWANCE ))
	(( FULL_SLICE >= MIN_SLICE_SECONDS )) || die "a job of $1 minutes is too short for SYNC_RESERVE_SECONDS and MIN_SLICE_SECONDS"
}

gb() { echo $(( ($1 + 536870912) / 1073741824 )); }   # bytes, rounded to GB

# "8 jobs of 16 cores (29 GB for Mathematica)" for a level
level_text() {
	local k=$1 where="regular nodes"
	[[ ${L_PART[k]} == highmem ]] && where="1 TB nodes"
	echo "${L_CORES[k]} cores on the $where, $(gb "${L_BYTES[k]}") GB for Mathematica"
}

# ------------------------------------------------------------------ small helpers

now()   { date -u +%Y-%m-%dT%H:%M:%SZ; }
epoch() { date +%s; }

ME=${USER:-$(id -un)}
OWNER="login-$(hostname -s 2>/dev/null || echo host)-$$"   # replaced by the job id inside a job
JOB_END=0                                                   # end of this job (seconds since 1970); 0 on a login node

# Tracked files (negishi.log, negishi_status.csv) are only written while holding the lock,
# so git never sees them change under its feet. Until then lines wait in .negishi/pending.
log() {
	local line
	line="$(now) [${OWNER}] $*"
	printf '%s\n' "$line"
	[[ -d ${STATE:-/nonexistent}/pending ]] && printf '%s\n' "$line" >> "$STATE/pending/$OWNER.log"
	return 0
}

status_row() {  # ring outcome attempt seconds total_seconds note
	local note=${6//,/;}
	echo "$(now),$1,$2,$3,$4,$5,${SLURM_JOB_ID:-login},$note" >> "$STATE/pending/$OWNER.csv"
}

g() {
	git -C "$BASEDIR" -c user.name="fusion-search-negishi" -c user.email="fusion-search@negishi" \
		-c core.quotePath=false -c gc.auto=0 "$@" < /dev/null
}

read_num() {  # first number in a file, 0 if there is none
	local n=""
	[[ -f $1 ]] && n=$(tr -dc '0-9' < "$1" | head -c 12)
	echo "${n:-0}"
}

file_size() { wc -c < "$1" 2>/dev/null | tr -d ' ' || echo 0; }

# Same format as Put in Mathematica, so Get reads it back
mark_failed() { printf '"%s"\n' "$2" > "$BASEDIR/$1/failed.txt"; }

count_stage_files() { find "$BASEDIR/$1" -maxdepth 1 -type f -name '*.wxf' 2>/dev/null | wc -l; }

valid_code() { [[ $1 =~ ^[0-9]+(_[0-9]+)*$ ]]; }

# Prints the codes of the codes file, comments and empty lines left out
# The list of codes in use: the short list of "start --only" while there is one, else codes.txt
codes_file() {
	if [[ -z ${ALL_CODES:-} && -s $ONLY_FILE ]]; then echo "$ONLY_FILE"; else echo "$CODES_FILE"; fi
}

codes() {
	local line file
	file=$(codes_file)
	[[ -r $file ]] || return 0
	while IFS= read -r line || [[ -n $line ]]; do
		line=${line%%#*}
		line=${line//[[:space:]]/}
		[[ -z $line ]] && continue
		valid_code "$line" && echo "$line"
	done < "$file"
}

# ------------------------------------------------------------------ Slurm

declare -A ALIVE_CACHE=()

# 0: the job is waiting or running, or Slurm did not answer. 1: it is certainly gone.
job_alive() {
	local id=$1 out rc
	[[ $id == "${SLURM_JOB_ID:-}" ]] && return 0
	is_int "$id" || return 1
	if [[ -n ${ALIVE_CACHE[$id]:-} ]]; then return "${ALIVE_CACHE[$id]}"; fi
	out=$(squeue -h -j "$id" -o %T 2>&1); rc=$?
	if (( rc == 0 )); then
		case "$out" in
			*PENDING*|*RUNNING*|*CONFIGURING*|*COMPLETING*|*SUSPENDED*|*REQUEUE*|*RESIZING*|*STAGE_OUT*|*SIGNALING*|*STOPPED*) rc=0 ;;
			*) rc=1 ;;
		esac
	elif grep -qi 'invalid job id' <<< "$out"; then rc=1
	else rc=0
	fi
	ALIVE_CACHE[$id]=$rc
	return $rc
}

# The only places a job of this script may go. With QOS=standby in the settings a job on
# the regular nodes must be a standby job.
allowed_place() {  # partition qos
	case "$1|$2" in
		"cpu|normal")     [[ $QOS == normal ]] ;;
		"cpu|standby")    [[ $QOS == standby ]] ;;
		"highmem|normal") [[ $HIGHMEM == yes ]] ;;
		*) return 1 ;;
	esac
}

# Asks Slurm where a job went. True only for the partition and QOS that were asked for.
verify_job() {  # id partition qos
	local id=$1 part=$2 qos=$3 out
	for _ in 1 2 3 4 5; do
		out=$(squeue -h -j "$id" -o '%P|%q' 2>/dev/null | head -n 1)
		[[ $out == "$part|$qos" ]] && return 0
		if [[ -n $out ]]; then
			echo "job $id is on partition|QOS '$out', not '$part|$qos'" >&2
			return 1
		fi
		sleep 2
	done
	out=$(scontrol show job "$id" 2>/dev/null)
	grep -qw "Partition=$part" <<< "$out" && grep -qw "QOS=$qos" <<< "$out"
}

# THE ONLY PLACE THAT CALLS sbatch. Sets SUBMITTED_ID.
# SUBMIT_AFTER: the number of the calling job once it has no more rings to start. New jobs
# then wait for it to end (Slurm's --dependency), and it no longer counts for MAX_CORES.
SUBMIT_AFTER=""
# kind: worker (the real jobs), check (the test job) or test-only (nothing is submitted)
SUBMITTED_ID=""
submit_job() {  # kind partition qos cores minutes begin arguments-for-the-job...
	local kind=$1 part=$2 qos=$3 cores=$4 minutes=$5 begin=$6 out id name limit
	shift 6
	SUBMITTED_ID=""
	[[ -n $ACCOUNT ]] || die "ACCOUNT is not set"
	allowed_place "$part" "$qos" || die "refusing to submit a job to partition $part with QOS $qos: not what the settings allow"
	case "$part|$qos" in
		"cpu|normal")  limit=$NORMAL_MAX_MINUTES ;;
		"cpu|standby") limit=$STANDBY_MAX_MINUTES ;;
		*)             limit=$HIGHMEM_MAX_MINUTES ;;
	esac
	is_int "$minutes" && (( minutes >= 1 && minutes <= limit )) || die "refusing to submit a job of $minutes minutes to $part/$qos"
	is_int "$cores" && (( cores >= 1 && cores <= NODE_CORES )) || die "refusing to submit a job of $cores cores"
	if [[ $part == highmem ]]; then
		(( cores >= HIGHMEM_MIN_CORES )) || die "refusing to submit a job of $cores cores to the 1 TB nodes"
	else
		(( cores <= MAX_CORES )) || die "refusing to submit a job of $cores cores: MAX_CORES is $MAX_CORES"
	fi
	case $kind in
		worker) name="$JOB_NAME-L${3:-0}" ;;   # the job's arguments are: --worker dir level ...
		check)  name="$JOB_NAME-check" ;;
		*)      name="$JOB_NAME-test" ;;
	esac
	local opts=(
		--parsable
		--partition="$part"
		--qos="$qos"
		--account="$ACCOUNT"
		--nodes=1 --ntasks=1 --cpus-per-task="$cores"
		--time="$(printf '%d:%02d:00' $(( minutes / 60 )) $(( minutes % 60 )))"
		--job-name="$name"
		--output="$STATE/logs/$kind-%j.out"
		--chdir="$BASEDIR"
		--signal=B:TERM@180
		--export=ALL
	)
	[[ -n $begin ]] && opts+=( --begin="$begin" )
	# a job that is about to end hands its cores on: the new job waits until it is gone
	[[ -n $SUBMIT_AFTER && $kind == worker ]] && opts+=( --dependency="afterany:$SUBMIT_AFTER" )
	# "test-only" asks Slurm whether it would take the job and submits nothing
	[[ $kind == test-only ]] && opts+=( --test-only )
	out=$(
		# options hidden in the environment (SBATCH_QOS, SBATCH_PARTITION, ...) and the
		# variables of the job we may be running in must not reach the new job
		for v in $(compgen -v | grep -E '^(SBATCH_|SLURM_)' | grep -vx 'SLURM_CONF'); do unset "$v"; done
		sbatch "${opts[@]}" "$SCRIPT_DIR/negishi_search.sh" "$@" 2>&1
	) || { echo "sbatch failed: $out" >&2; return 1; }
	[[ $kind == test-only ]] && return 0
	id=${out##*$'\n'}
	id=${id%%;*}
	if ! is_int "$id"; then echo "sbatch gave no job number: $out" >&2; return 1; fi
	if ! verify_job "$id" "$part" "$qos"; then
		scancel "$id" 2>/dev/null
		echo "job $id CANCELLED: Slurm did not confirm partition $part with QOS $qos" >&2
		return 1
	fi
	SUBMITTED_ID=$id
}

# Submits one worker job of a level. Arguments for the job: --worker dir level generation streak
submit_worker() {  # level generation streak begin [kind]
	local k=$1 kind=${5:-worker}
	submit_job "$kind" "${L_PART[k]}" "${L_QOS[k]}" "${L_CORES[k]}" "${L_MINUTES[k]}" "$4" --worker "$SCRIPT_DIR" "$k" "$2" "$3"
}

# First thing every job does, once the settings are read. A job that is not where the
# settings say it should be stops here.
guard_inside_job() {  # partition qos (what this job should be on)
	[[ -n ${SLURM_JOB_ID:-} ]] || die "this only runs inside a Slurm job. Use: negishi_search.sh start"
	local want_part=$1 want_qos=$2 part=${SLURM_JOB_PARTITION:-} qos=${SLURM_JOB_QOS:-} out
	if [[ -z $part || -z $qos ]]; then
		out=$(squeue -h -j "$SLURM_JOB_ID" -o '%P|%q' 2>/dev/null | head -n 1)
		[[ -z $part ]] && part=${out%%|*}
		[[ -z $qos ]] && qos=${out##*|}
	fi
	if [[ -n ${SLURM_CLUSTER_NAME:-} && ${SLURM_CLUSTER_NAME} != "$CLUSTER" ]]; then
		echo "REFUSING TO RUN: this is cluster '$SLURM_CLUSTER_NAME', the script is written for $CLUSTER." >&2
		exit 1
	fi
	if [[ $part != "$want_part" || $qos != "$want_qos" ]] || ! allowed_place "$part" "$qos"; then
		echo "REFUSING TO RUN: this job is on partition '${part:-unknown}' with QOS '${qos:-unknown}'." >&2
		echo "The settings ask for partition $want_part with QOS $want_qos here. Nothing was computed; the script stops here." >&2
		exit 1
	fi
}

# The jobs of this search that are waiting or running: "id|name|cores|partition|state" per line
my_jobs() { squeue -h -u "$ME" -o '%i|%j|%C|%P|%T' | grep -E "^[0-9_]+\|$JOB_NAME-L[0-9]+\|" || [[ ${PIPESTATUS[0]} -eq 0 ]]; }

# ------------------------------------------------------------------ lock and claims
#
# All jobs share one clone, so only one of them may use git at a time. mkdir is atomic on
# every file system of the cluster; flock is not reliable across nodes.

HAVE_LOCK=0          # the lock on the repository (git, tracked files)
HAVE_SUBMIT_LOCK=0   # the lock on submitting jobs (so that two jobs do not both fill the last free cores)

dir_lock_is_stale() {  # lock directory
	local l=$1 owner age id t
	owner=$(cat "$l/owner" 2>/dev/null)
	if [[ -z $owner ]]; then
		t=$(stat -c %Y "$l" 2>/dev/null) || return 1
		(( $(epoch) - t > 120 ))
		return
	fi
	id=${owner%% *}
	t=${owner##* }
	is_int "$t" || t=0
	age=$(( $(epoch) - t ))
	if is_int "$id"; then
		unset "ALIVE_CACHE[$id]"
		! job_alive "$id" || (( age > 7200 ))
	else
		(( age > 3600 ))
	fi
}

dir_lock() {  # lock directory, seconds to wait
	local l=$1 deadline=$(( $(epoch) + $2 ))
	mkdir -p "$STATE"
	while ! mkdir "$l" 2>/dev/null; do
		if dir_lock_is_stale "$l"; then
			mv "$l" "$l.stale.$OWNER.$RANDOM" 2>/dev/null && rm -rf "$l".stale.*
			continue
		fi
		(( $(epoch) >= deadline )) && return 1
		sleep $(( 3 + RANDOM % 5 ))
	done
	echo "$OWNER $(epoch)" > "$l/owner"
}

lock()   { dir_lock "$LOCK" "$1" && HAVE_LOCK=1; }
unlock() { (( HAVE_LOCK )) && rm -rf "$LOCK"; HAVE_LOCK=0; }
submit_lock()   { dir_lock "$SUBMIT_LOCK" "$1" && HAVE_SUBMIT_LOCK=1; }
submit_unlock() { (( HAVE_SUBMIT_LOCK )) && rm -rf "$SUBMIT_LOCK"; HAVE_SUBMIT_LOCK=0; }
unlock_all()    { unlock; submit_unlock; }

claim_owner() { cat "$STATE/claims/$1/job" 2>/dev/null; }

# True if another job that is still alive works on this ring
claimed_by_other() {
	local o
	[[ -d $STATE/claims/$1 ]] || return 1
	o=$(claim_owner "$1")
	[[ -n $o && $o != "$OWNER" ]] && job_alive "$o"
}

try_claim() {
	local code=$1 o t
	if ! mkdir "$STATE/claims/$code" 2>/dev/null; then
		o=$(claim_owner "$code")
		if [[ -z $o ]]; then
			# just made by another job, or left by one that died at that very moment
			t=$(stat -c %Y "$STATE/claims/$code" 2>/dev/null) || return 1
			(( $(epoch) - t > 120 )) || return 1
		elif [[ $o != "$OWNER" ]] && job_alive "$o"; then
			return 1
		fi
		# the job that held it is gone
		rm -rf "${STATE:?}/claims/${code:?}"
		mkdir "$STATE/claims/$code" 2>/dev/null || return 1
	fi
	echo "$OWNER" > "$STATE/claims/$code/job"
}

release_claim() { [[ $(claim_owner "$1") == "$OWNER" ]] && rm -rf "${STATE:?}/claims/${1:?}"; return 0; }

# ------------------------------------------------------------------ which rings are finished

declare -A HEAD_STATE=()

# What is already in the repository counts too: on scratch, files that were not touched
# for 60 days are deleted, and a deleted summary.wxf must not start a ring again.
load_head_state() {
	local p code
	HEAD_STATE=()
	while IFS= read -r p; do
		code=${p%%/*}
		case "$p" in
			*/summary.wxf) HEAD_STATE[$code]="done" ;;
			*/failed.txt)  [[ -z ${HEAD_STATE[$code]:-} ]] && HEAD_STATE[$code]=failed ;;
		esac
	done < <(g ls-tree -r --name-only HEAD 2>/dev/null | grep -E '^[^/]+/(summary\.wxf|failed\.txt)$')
}

ring_state() {  # prints done, failed or pending
	if [[ -f $BASEDIR/$1/summary.wxf ]]; then echo "done"
	elif [[ -f $BASEDIR/$1/failed.txt ]]; then echo failed
	else echo "${HEAD_STATE[$1]:-pending}"
	fi
}

# The size of job a ring needs: the smallest level with more memory than the ring already
# ran out of (oom_bytes.txt in its folder). Prints 0 if no level of the settings has that much.
ring_level() {  # code
	local f k
	f=$(read_num "$BASEDIR/$1/oom_bytes.txt")
	for (( k = 1; k <= NLEVELS; k++ )); do
		(( L_BYTES[k] * 10 > f * 11 )) && { echo "$k"; return; }
	done
	echo 0
}

# Unfinished rings that no living job is working on, per level: NEED[k].
# NEED[0]: rings that need more memory than any level of the settings gives.
declare -a NEED=()
NEED_TOTAL=0
count_need() {
	local code k
	ALIVE_CACHE=()
	NEED_TOTAL=0
	for (( k = 0; k <= NLEVELS; k++ )); do NEED[k]=0; done
	while IFS= read -r code; do
		[[ $(ring_state "$code") == pending ]] || continue
		claimed_by_other "$code" && continue
		k=$(ring_level "$code")
		NEED[k]=$(( NEED[k] + 1 ))
		(( k > 0 )) && NEED_TOTAL=$(( NEED_TOTAL + 1 ))
	done < <(codes)
	return 0
}

# ------------------------------------------------------------------ submitting the jobs that are needed

# Submits worker jobs for the levels that have rings waiting, within LEVELS and MAX_CORES.
# which: all, others (not the level of the calling job) or own (one job of that level).
# A calling job that is about to end (SUBMIT_AFTER) does not count. Sets TOPPED to the number submitted.
TOPPED=0
top_up() {  # which generation streak begin
	local which=$1 gen=$2 streak=$3 begin=$4 jobs id name cores part k want used=0 behind="" keep
	local -a have=()
	TOPPED=0
	if ! submit_lock 300; then
		log "another job is submitting jobs; nothing submitted by this one"
		return 1
	fi
	if ! jobs=$(my_jobs); then
		submit_unlock
		log "squeue did not answer, so the jobs in the queue cannot be counted; nothing submitted"
		return 1
	fi
	while IFS='|' read -r id name cores part _; do
		[[ -n $id ]] || continue
		k=${name##*-L}
		is_int "$k" || continue
		[[ $part == cpu ]] && behind="$behind:$id"
		[[ -n $SUBMIT_AFTER && $id == "$SUBMIT_AFTER" ]] && continue
		have[k]=$(( ${have[k]:-0} + 1 ))
		if [[ $part == cpu ]]; then is_int "$cores" || cores=$NODE_CORES; used=$(( used + cores )); fi
	done <<< "$jobs"
	load_head_state
	count_need
	for (( k = 1; k <= NLEVELS; k++ )); do
		case $which in
			others) (( k == MY_LEVEL )) && continue ;;
			own)    (( k == MY_LEVEL )) || continue ;;
		esac
		want=$(( NEED[k] < L_JOBS[k] ? NEED[k] : L_JOBS[k] ))
		want=$(( want - ${have[k]:-0} ))
		[[ $which == own ]] && (( want > 1 )) && want=1
		while (( want > 0 )); do
			# never more than MAX_CORES in jobs on the regular nodes
			if [[ ${L_PART[k]} == cpu ]] && (( used + L_CORES[k] > MAX_CORES )); then break; fi
			if ! submit_worker "$k" "$gen" "$streak" "$begin"; then
				submit_unlock
				log "could not submit a job of $(level_text "$k"); run 'negishi_search.sh start' to go on"
				return 1
			fi
			log "submitted job $SUBMITTED_ID: $(level_text "$k")${begin:+, to start $begin}"
			if [[ ${L_PART[k]} == cpu ]]; then used=$(( used + L_CORES[k] )); behind="$behind:$SUBMITTED_ID"; fi
			have[k]=$(( ${have[k]:-0} + 1 ))
			want=$(( want - 1 ))
			TOPPED=$(( TOPPED + 1 ))
		done
	done
	# A size that rings wait for, that has no job at all and that did not fit in MAX_CORES: one
	# job of it is queued behind every job of the search that is alive now, so it starts when
	# their cores are free again and never runs next to them. Without this such rings could
	# wait for ever: when the last jobs end at the same moment, each sees the others' cores as taken.
	for (( k = 1; k <= NLEVELS; k++ )); do
		case $which in
			others) (( k == MY_LEVEL )) && continue ;;
			own)    (( k == MY_LEVEL )) || continue ;;
		esac
		[[ ${L_PART[k]} == cpu && -n $behind ]] || continue
		(( NEED[k] > 0 && ${have[k]:-0} == 0 )) || continue
		keep=$SUBMIT_AFTER
		SUBMIT_AFTER=${behind#:}
		if ! submit_worker "$k" "$gen" "$streak" "$begin"; then
			SUBMIT_AFTER=$keep
			submit_unlock
			log "could not submit a job of $(level_text "$k"); run 'negishi_search.sh start' to go on"
			return 1
		fi
		SUBMIT_AFTER=$keep
		log "submitted job $SUBMITTED_ID: $(level_text "$k"). It waits until the jobs that hold the cores now have ended (${behind#:})"
		used=$(( used + L_CORES[k] )); behind="$behind:$SUBMITTED_ID"
		have[k]=1
		TOPPED=$(( TOPPED + 1 ))
	done
	submit_unlock
	return 0
}

# ------------------------------------------------------------------ git

EXCLUDE=""

# Local ignore list (.git/info/exclude): nothing of this is committed
ensure_excludes() {
	local line
	EXCLUDE=$(g rev-parse --git-path info/exclude) || return 1
	[[ $EXCLUDE == /* ]] || EXCLUDE="$BASEDIR/$EXCLUDE"
	mkdir -p "$(dirname "$EXCLUDE")"
	touch "$EXCLUDE"
	for line in '/.negishi/' '/negishi.conf' '*.tmp'; do
		grep -qxF -- "$line" "$EXCLUDE" || echo "$line" >> "$EXCLUDE"
	done
}

setup_git_env() {
	local ssh="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10"
	[[ -n $SSH_KEY ]] && ssh="$ssh -i '$SSH_KEY' -o IdentitiesOnly=yes"
	export GIT_SSH_COMMAND=$ssh
	export GIT_TERMINAL_PROMPT=0
}

# Files over BIG_FILE_MB in a ring's folder: results (.wxf) are split, the rest is left out
guard_big_files() {
	local code=$1 f rel
	while IFS= read -r f; do
		rel=${f#"$BASEDIR"/}
		grep -qxF -- "/$rel" "$EXCLUDE" && continue
		case "$rel" in
			*.wxf)
				split -b "${SPLIT_MB}m" "$f" "$f.part-"
				log "split $rel ($(( $(file_size "$f") / 1048576 )) MB); join the pieces with: cat $(basename "$rel").part-* > $(basename "$rel")"
				status_row "$code" "note" "-" "-" "-" "$(basename "$rel") split into ${SPLIT_MB} MB pieces"
				;;
			*)
				log "left $rel out of git: over ${BIG_FILE_MB} MB"
				status_row "$code" "note" "-" "-" "-" "$(basename "$rel") over ${BIG_FILE_MB} MB; not pushed"
				;;
		esac
		echo "/$rel" >> "$EXCLUDE"
		g rm -q --cached --ignore-unmatch -- "$rel" >/dev/null 2>&1
	done < <(find "$BASEDIR/$code" -type f ! -name '*.tmp' ! -name '*.part-*' -size +"${BIG_FILE_MB}"M -print 2>/dev/null)
}

# Moves waiting log lines and status rows into the tracked files. Lock must be held.
consume_pending() {
	local f owner ext
	for f in "$STATE"/pending/*; do
		[[ -f $f ]] || continue
		owner=${f##*/}
		ext=${owner##*.}
		owner=${owner%.*}
		if [[ $owner != "$OWNER" ]]; then
			if is_int "$owner"; then
				job_alive "$owner" && continue     # that job writes its own lines
			else
				# left by a command on a login node: take it once it is an hour old
				(( $(epoch) - $(stat -c %Y "$f" 2>/dev/null || echo 0) > 3600 )) || continue
			fi
		fi
		case "$ext" in
			log) cat "$f" >> "$LOGFILE" && rm -f "$f" ;;
			csv)
				[[ -f $STATUS ]] || echo "time_utc,ring,outcome,attempt,seconds,total_seconds,job,note" > "$STATUS"
				cat "$f" >> "$STATUS" && rm -f "$f"
				;;
		esac
	done
}

# Seconds a push may take: PUSH_TIMEOUT, less if the job is about to end
push_seconds() {
	local t=$PUSH_TIMEOUT room
	if (( JOB_END > 0 )); then
		room=$(( JOB_END - $(epoch) - 45 ))
		(( room < t )) && t=$room
		(( t < 30 )) && t=30
	fi
	echo "$t"
}

PUSH_OUTPUT=""
do_push() {
	local rc
	PUSH_OUTPUT=$(timeout "$(push_seconds)" git -C "$BASEDIR" push -q origin "HEAD:refs/heads/$BRANCH" 2>&1 < /dev/null)
	rc=$?
	if [[ $rc -ne 0 ]] && grep -qiE 'non-fast-forward|fetch first|rejected.*behind' <<< "$PUSH_OUTPUT"; then
		# someone else pushed to the repository. Merging (not rebasing) works while other
		# jobs are writing in their own ring folders
		log "GitHub has new commits; merging them"
		if timeout "$(push_seconds)" git -C "$BASEDIR" fetch -q origin "$BRANCH" 2>/dev/null < /dev/null \
			&& g merge -q --no-edit "origin/$BRANCH" >/dev/null 2>&1; then
			PUSH_OUTPUT=$(timeout "$(push_seconds)" git -C "$BASEDIR" push -q origin "HEAD:refs/heads/$BRANCH" 2>&1 < /dev/null)
			rc=$?
		else
			g merge --abort >/dev/null 2>&1
			log "merge failed; changes stay on Negishi until that is sorted out by hand"
		fi
	fi
	return $rc
}

unpushed_commits() { g rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 1; }

# Always pushed: the files directly in a ring's folder and each log folder's log.nb
is_light() { [[ $1 =~ ^[^/]+/[^/]+$ || $1 =~ ^[^/]+/log_[^/]+/log\.nb$ ]]; }

sync_locked() {
	local msg=$1 rings=() code f il t prc

	# a git command that was killed (scancel, node failure) leaves its lock file behind
	il=$(g rev-parse --git-path index.lock 2>/dev/null)
	[[ -n $il && $il != /* ]] && il="$BASEDIR/$il"
	if [[ -n $il && -f $il ]]; then
		t=$(stat -c %Y "$il" 2>/dev/null || echo 0)
		if (( $(epoch) - t > 120 )); then rm -f "$il"; log "removed a stale git index.lock"; fi
	fi

	# rings with changes that are not pushed yet, except those another job is working on
	ALIVE_CACHE=()
	for f in "$STATE"/unsynced/*; do
		[[ -e $f ]] || continue
		code=${f##*/}
		claimed_by_other "$code" && continue
		[[ -d $BASEDIR/$code ]] || { rm -f "$f"; continue; }
		rings+=( "$code" )
	done

	for code in ${rings[@]+"${rings[@]}"}; do guard_big_files "$code"; done
	consume_pending
	for code in ${rings[@]+"${rings[@]}"}; do g add -A -- "$code" >/dev/null 2>&1; done
	[[ -f $STATUS ]] && g add -- "$(basename "$STATUS")" >/dev/null 2>&1
	[[ -f $LOGFILE ]] && g add -- "$(basename "$LOGFILE")" >/dev/null 2>&1
	g diff --cached --quiet || g commit -q -m "$msg" >/dev/null

	if [[ $(unpushed_commits) == 0 ]]; then
		for code in ${rings[@]+"${rings[@]}"}; do rm -f "$STATE/unsynced/$code"; done
		return 0
	fi

	do_push
	prc=$?
	if (( prc == 0 )); then
		for code in ${rings[@]+"${rings[@]}"}; do rm -f "$STATE/unsynced/$code"; done
		echo "$(now) pushed: $msg"
		return 0
	fi

	# no connection, or the key is not accepted: nothing is wrong with the commits
	if (( prc != 124 )) && grep -qiE 'could not resolve|timed out|network is unreachable|connection refused|connection reset|connection closed|broken pipe|no route to host|could not read from remote|unable to access|permission denied' <<< "$PUSH_OUTPUT"; then
		log "push failed; will try again at the next ring. ($(head -n 2 <<< "$PUSH_OUTPUT" | tr '\n' ' '))"
		return 1
	fi
	if (( prc == 124 && JOB_END > 0 && JOB_END - $(epoch) < 120 )); then
		log "no time left in this job to push; the next job does it"
		return 1
	fi

	# GitHub refused the push, or it did not get through in time (too big): push the
	# results and one log per ring only
	log "push did not go through (exit code $prc; $(head -n 3 <<< "$PUSH_OUTPUT" | tr '\n' ' ')); pushing only results and one log per ring"
	g reset -q --mixed "origin/$BRANCH"
	for code in ${rings[@]+"${rings[@]}"}; do
		while IFS= read -r f; do
			[[ -z $f ]] && continue
			is_light "$f" && g add -- "$f" >/dev/null 2>&1
		done < <(g ls-files --others --modified --exclude-standard -- "$code")
	done
	[[ -f $STATUS ]] && g add -- "$(basename "$STATUS")" >/dev/null 2>&1
	[[ -f $LOGFILE ]] && g add -- "$(basename "$LOGFILE")" >/dev/null 2>&1
	g diff --cached --quiet || g commit -q -m "$msg (results and one log per ring only)" >/dev/null

	if do_push; then
		for code in ${rings[@]+"${rings[@]}"}; do
			# never try the other log files of these rings again
			if ! grep -qxF -- "/$code/log_*/*" "$EXCLUDE"; then
				printf '/%s/log_*/*\n!/%s/log_*/log.nb\n' "$code" "$code" >> "$EXCLUDE"
				status_row "$code" "note" "-" "-" "-" "small log files not pushed (push too large)"
			fi
			rm -f "$STATE/unsynced/$code"
		done
		echo "$(now) pushed: $msg (results and one log per ring only)"
		return 0
	fi
	log "push of results only failed too ($(head -n 3 <<< "$PUSH_OUTPUT" | tr '\n' ' ')); will try again at the next ring"
	return 1
}

# Commit and push everything that is finished. Returns 1 if it could not be pushed now.
sync_repo() {  # message [seconds to wait for the lock]
	local rc wait=${2:-$LOCK_WAIT_SECONDS} room
	if (( JOB_END > 0 )); then
		room=$(( JOB_END - $(epoch) - 300 ))
		(( room < wait )) && wait=$room
		(( wait < 5 )) && wait=5
	fi
	if ! lock "$wait"; then
		log "another job is still pushing; this one's results are pushed with the next ring"
		return 1
	fi
	sync_locked "$1"
	rc=$?
	unlock
	return $rc
}

mark_unsynced() { : > "$STATE/unsynced/$1"; }

# ------------------------------------------------------------------ inside a job: Mathematica

WOLFRAM_CMD=()

setup_mathematica() {
	local f
	set +u   # the module command does not survive "set -u"
	if ! type module >/dev/null 2>&1; then
		for f in /etc/profile.d/modules.sh /etc/profile.d/lmod.sh /usr/share/lmod/lmod/init/bash; do
			# shellcheck source=/dev/null
			[[ -r $f ]] && source "$f" && break
		done
	fi
	if [[ -n $MATHEMATICA_MODULE ]] && type module >/dev/null 2>&1; then
		module load "$MATHEMATICA_MODULE" || log "module load $MATHEMATICA_MODULE failed"
	fi
	set -u
	if [[ -n $WOLFRAMSCRIPT ]]; then
		command -v "$WOLFRAMSCRIPT" >/dev/null 2>&1 || { log "WOLFRAMSCRIPT=$WOLFRAMSCRIPT not found"; return 1; }
		WOLFRAM_CMD=( "$WOLFRAMSCRIPT" -file )
	elif command -v wolframscript >/dev/null 2>&1; then
		WOLFRAM_CMD=( wolframscript -file )
	elif command -v wolfram >/dev/null 2>&1; then
		WOLFRAM_CMD=( wolfram -script )
	elif command -v math >/dev/null 2>&1; then
		WOLFRAM_CMD=( math -script )
	else
		log "no wolframscript, wolfram or math after 'module load $MATHEMATICA_MODULE'"
		return 1
	fi
	# wolframscript looks for a kernel in the standard places only
	if [[ -z ${WOLFRAMSCRIPT_KERNELPATH:-} ]] && command -v WolframKernel >/dev/null 2>&1; then
		export WOLFRAMSCRIPT_KERNELPATH
		WOLFRAMSCRIPT_KERNELPATH=$(command -v WolframKernel)
	fi
	return 0
}

# Directories of the memory control groups this job runs in, innermost first
memory_cgroups() {
	local id ctrl path d
	while IFS=: read -r id ctrl path; do
		if [[ $id == 0 && -z $ctrl ]]; then d="/sys/fs/cgroup$path"                 # cgroup v2
		elif [[ ",$ctrl," == *,memory,* ]]; then d="/sys/fs/cgroup/memory$path"    # cgroup v1
		else continue
		fi
		while [[ $d == /sys/fs/cgroup/* && $d != /sys/fs/cgroup/memory ]]; do
			[[ -d $d ]] && echo "$d"
			[[ $d == */job_* && $d != */job_*/* ]] && break   # stop at the job's own group
			d=${d%/*}
		done
	done < /proc/self/cgroup 2>/dev/null
}

# Memory this job may use, in bytes: the smallest of what Slurm says, what the control
# group enforces and what the node has
job_memory_bytes() {
	local best=0 v d f cpus=${SLURM_CPUS_ON_NODE:-0}
	consider() { is_int "${1:-}" && (( $1 > 0 )) && { (( best == 0 || $1 < best )) && best=$1; }; return 0; }
	if is_int "${SLURM_MEM_PER_NODE:-}"; then
		consider $(( SLURM_MEM_PER_NODE * 1048576 ))
	elif is_int "${SLURM_MEM_PER_CPU:-}" && (( cpus > 0 )); then
		consider $(( SLURM_MEM_PER_CPU * cpus * 1048576 ))
	fi
	while IFS= read -r d; do
		for f in memory.max memory.limit_in_bytes; do
			[[ -r $d/$f ]] || continue
			v=$(cat "$d/$f" 2>/dev/null)
			# "max" or a huge number means no limit
			is_int "$v" && (( ${#v} < 17 )) && consider "$v"
		done
	done < <(memory_cgroups)
	if (( best == 0 && cpus > 0 )); then
		consider $(( cpus * 2000 * 1048576 ))   # about 2 GB per core on the cpu partition
	fi
	v=$(awk '/^MemTotal:/ { print $2 * 1024 }' /proc/meminfo 2>/dev/null)
	consider "${v:-0}"
	echo "$best"
}

# How often the kernel killed a process of this job for using too much memory
oom_kills() {
	local d f n total=0
	while IFS= read -r d; do
		for f in memory.events memory.oom_control; do
			[[ -r $d/$f ]] || continue
			n=$(awk '$1 == "oom_kill" { print $2 }' "$d/$f" 2>/dev/null)
			is_int "${n:-}" && total=$(( total + n ))
		done
	done < <(memory_cgroups)
	echo "$total"
}

job_end_epoch() {
	local t
	if is_int "${SLURM_JOB_END_TIME:-}"; then echo "$SLURM_JOB_END_TIME"; return; fi
	t=$(scontrol show job "$SLURM_JOB_ID" 2>/dev/null | grep -oE 'EndTime=[0-9T:-]+' | head -n 1)
	t=$(date -d "${t#EndTime=}" +%s 2>/dev/null)
	if is_int "${t:-}" && (( t > $(epoch) )); then echo "$t"; return; fi
	echo $(( $(epoch) + JOB_SECONDS - 60 ))
}

# ------------------------------------------------------------------ Anyonica from one folder

ANYONICA_HEAD=""    # the commit the Anyonica folder is at

# True if the Anyonica folder of the settings is what a ring may be computed with.
# Prints why not. Without ANYONICA_DIR there is nothing to check here.
anyonica_ok() {
	ANYONICA_HEAD=""
	[[ -n $ANYONICA_DIR ]] || return 0
	if [[ ! -f $ANYONICA_DIR/PacletInfo.m && ! -f $ANYONICA_DIR/PacletInfo.wl ]]; then
		echo "ANYONICA_DIR=$ANYONICA_DIR is not an Anyonica folder (no PacletInfo.m). Run: negishi_search.sh anyonica"
		return 1
	fi
	if ! ANYONICA_HEAD=$(git -C "$ANYONICA_DIR" rev-parse HEAD 2>/dev/null); then
		ANYONICA_HEAD=""
		echo "ANYONICA_DIR=$ANYONICA_DIR is not a git clone. Run: negishi_search.sh anyonica"
		return 1
	fi
	if [[ -n $ANYONICA_COMMIT && $ANYONICA_HEAD != "$ANYONICA_COMMIT" ]]; then
		echo "Anyonica in $ANYONICA_DIR is at commit $ANYONICA_HEAD, the settings ask for $ANYONICA_COMMIT. Run: negishi_search.sh anyonica"
		return 1
	fi
	if [[ -n $(git --no-optional-locks -C "$ANYONICA_DIR" status --porcelain --untracked-files=no 2>/dev/null | head -n 1) ]]; then
		echo "files of Anyonica in $ANYONICA_DIR were changed after commit $ANYONICA_HEAD. Run: negishi_search.sh anyonica"
		return 1
	fi
	return 0
}

# With ANYONICA_DIR or ANYONICA_VERSION set, Mathematica runs this file instead of
# run_ring.wls. It makes sure of the Anyonica that is loaded, then runs run_ring.wls.
write_pinned_wls() {
	local tmp="$PINNED_WLS.$OWNER.tmp"
	cat > "$tmp" <<'WLS' || return 1
(* Written by negishi_search.sh, do not edit: it is written again by every job.
   Loads Anyonica from one folder only (if the settings name one), checks its version, then
   runs run_ring.wls.
   The ring's code, the results folder and the memory limit come in environment variables.
   run_ring.wls reads its arguments from $ScriptCommandLine, and that is empty when the kernel
   is started as "wolfram -script" (Negishi has no wolframscript). So it is set here.
   Exit code 10 means: not the Anyonica the settings ask for, or the arguments did not arrive. *)
fcsDir     = Environment[ "FCS_ANYONICA_DIR" ];
fcsVersion = Environment[ "FCS_ANYONICA_VERSION" ];
fcsWorker  = Environment[ "FCS_WORKER" ];
fcsCode    = Environment[ "FCS_CODE" ];
fcsBase    = Environment[ "FCS_BASEDIR" ];
fcsMem     = Environment[ "FCS_MAXMEM" ];
fcsStop[ msg__ ] := ( Print[ "ANYONICA_CHECK_FAILED ", msg ]; Exit[ 10 ] );
If[ !StringQ @ fcsWorker || !FileExistsQ @ fcsWorker, fcsStop[ "run_ring.wls not found: ", fcsWorker ] ];
If[ !StringQ @ fcsCode || fcsCode === "" || !StringQ @ fcsBase || fcsBase === "",
	fcsStop[ "the job did not pass the ring's code and the results folder (FCS_CODE, FCS_BASEDIR)" ]
];
fcsArgs = If[ StringQ @ fcsMem && fcsMem =!= "", { fcsCode, fcsBase, fcsMem }, { fcsCode, fcsBase } ];
If[ StringQ @ fcsDir && fcsDir =!= "",
	If[ !DirectoryQ @ fcsDir, fcsStop[ "no folder ", fcsDir ] ];
	PacletDirectoryLoad[ fcsDir ];
	fcsFound = FindFile[ "Anyonica`" ];
	If[
		!StringQ @ fcsFound ||
		!StringStartsQ[ ExpandFileName @ fcsFound, ExpandFileName[ fcsDir ] <> $PathnameSeparator ],
		fcsStop[
			"Mathematica would load Anyonica from ", fcsFound, " and not from ", fcsDir,
			". Another copy with a higher version number is installed; remove it with PacletUninstall[\"Anyonica\"]"
		]
	]
];
If[ StringQ @ fcsVersion && fcsVersion =!= "",
	fcsHave = Quiet @ Check[ PacletObject[ "Anyonica" ][ "Version" ], "none" ];
	If[ !StringQ @ fcsHave, fcsHave = "none (not installed)" ];
	If[ fcsHave =!= fcsVersion, fcsStop[ "Anyonica is version ", fcsHave, ", the settings ask for ", fcsVersion ] ]
];
Print[ "ANYONICA_CHECK_OK ", If[ StringQ @ fcsDir && fcsDir =!= "", fcsDir, "the installed copy" ] ];
Block[ { $ScriptCommandLine = Prepend[ fcsArgs, fcsWorker ] },
	If[ Rest @ $ScriptCommandLine =!= fcsArgs,
		fcsStop[ "this Mathematica does not let $ScriptCommandLine be set, so run_ring.wls would get no arguments" ]
	];
	Get[ fcsWorker ]
];
WLS
	mv -f "$tmp" "$PINNED_WLS"
}

# Names of the result files (*.wxf) in a ring's folder, sorted
stage_files() { find "$BASEDIR/$1" -maxdepth 1 -type f -name '*.wxf' -printf '%f\n' 2>/dev/null | sort; }

# The Anyonica version the last kernel of a ring reported
reported_version() {
	grep -a 'WORKER_READY' "$BASEDIR/$1/worker.log" 2>/dev/null | tail -n 1 | sed -n 's/.* Anyonica \([^ ]*\).*/\1/p'
}

# One line in the ring's anyonica_used.csv: the result files an attempt wrote, and with what
record_anyonica() {  # code "file file ..."
	local code=$1 files=$2 f="$BASEDIR/$1/anyonica_used.csv" version
	[[ -n $files ]] || return 0
	version=$(reported_version "$code")
	[[ -f $f ]] || echo "time_utc,job,anyonica_version,anyonica_commit,result_files" > "$f"
	echo "$(now),${SLURM_JOB_ID:-login},${version:-unknown},${ANYONICA_HEAD:-installed copy},$files" >> "$f"
}

# ------------------------------------------------------------------ inside a job: one ring

WORKER_PID=""
CUR_CODE=""
CUR_PREV_ATTEMPTS=""
CUR_USED=0
CUR_T0=0
OUTCOME=""
ELAPSED=0
EXIT_CODE=0
STAGES_DONE=0
NEW_FILES=""
ANYONICA_WHY=""

# Runs run_ring.wls once, for at most the given seconds.
# Sets OUTCOME to done | out_of_memory | timeout | crashed | env_error | wrong_anyonica
run_attempt() {  # code attempt seconds
	local code=$1 attempt=$2 slice=$3 dir="$BASEDIR/$1" wlog="$BASEDIR/$1/worker.log"
	local before after oom_before rc timed_out=0 watcher script=$PINNED_WLS

	ELAPSED=0; EXIT_CODE=0; STAGES_DONE=0; NEW_FILES=""
	CUR_T0=$(epoch)
	# the Anyonica folder must still be at the commit of the settings
	if ! ANYONICA_WHY=$(anyonica_ok); then OUTCOME=wrong_anyonica; return; fi
	anyonica_ok > /dev/null   # once more in this shell: sets ANYONICA_HEAD

	rm -f "$dir/worker_started.txt"   # run_ring.wls writes it once Anyonica is loaded
	before=$(stage_files "$code")
	oom_before=$(oom_kills)
	echo "===== $(now) attempt $attempt, Negishi job $SLURM_JOB_ID on $(hostname -s), at most ${slice}s, memory limit $MAX_MEMORY_BYTES bytes, Anyonica ${ANYONICA_HEAD:-installed copy}${ANYONICA_VERSION:+ (must be version $ANYONICA_VERSION)} =====" >> "$wlog"

	CUR_T0=$(epoch)
	FCS_ANYONICA_DIR=$ANYONICA_DIR FCS_ANYONICA_VERSION=$ANYONICA_VERSION FCS_WORKER=$WORKER \
	FCS_CODE=$code FCS_BASEDIR=$BASEDIR FCS_MAXMEM=$MAX_MEMORY_BYTES \
		timeout --signal=TERM --kill-after=60 "$slice" \
		"${WOLFRAM_CMD[@]}" "$script" "$code" "$BASEDIR" "$MAX_MEMORY_BYTES" < /dev/null >> "$wlog" 2>&1 &
	WORKER_PID=$!
	# a kernel that hangs while starting must not sit there for hours
	( sleep "$STARTUP_SECONDS"; [[ -f $dir/worker_started.txt ]] || kill -TERM "$WORKER_PID" 2>/dev/null ) > /dev/null 2>&1 &
	watcher=$!
	wait "$WORKER_PID"
	rc=$?
	WORKER_PID=""
	pkill -P "$watcher" 2>/dev/null; kill "$watcher" 2>/dev/null; wait "$watcher" 2>/dev/null
	ELAPSED=$(( $(epoch) - CUR_T0 ))
	EXIT_CODE=$rc
	after=$(stage_files "$code")
	NEW_FILES=$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | tr '\n' ' ')
	NEW_FILES=${NEW_FILES% }
	STAGES_DONE=$(wc -w <<< "$NEW_FILES")
	record_anyonica "$code" "$NEW_FILES"
	if [[ $rc -eq 124 ]] || { [[ $rc -eq 137 ]] && (( ELAPSED >= slice )); }; then timed_out=1; fi

	if [[ -f $dir/summary.wxf ]]; then OUTCOME="done"
	elif (( timed_out )); then
		# cut off before Anyonica was loaded: Mathematica hung while starting
		if [[ -f $dir/worker_started.txt ]]; then OUTCOME="timeout"; else OUTCOME=env_error; fi
	elif [[ $rc -eq 3 ]]; then OUTCOME=out_of_memory
	elif (( $(oom_kills) > oom_before )) || [[ $rc -eq 137 ]]; then OUTCOME=out_of_memory
	elif [[ $rc -eq 10 || $rc -eq 11 || ! -f $dir/worker_started.txt ]]; then OUTCOME=env_error
	else OUTCOME=crashed
	fi
}

# Works on a claimed ring for at most "left" seconds, records the outcome, pushes
process_ring() {  # code seconds-left-in-this-job
	local code=$1 left=$2 dir="$BASEDIR/$1" attempts used budget slice cap limit prev next with=""
	mkdir -p "$dir"
	cap=$(ring_cap "$code")
	attempts=$(read_num "$dir/attempts.txt")
	used=$(read_num "$dir/seconds_used.txt")
	budget=$(( cap - used ))
	OUTCOME=""

	if (( attempts >= MAX_ATTEMPTS )); then
		mark_failed "$code" "crashed"
		log "ring $code: started $attempts times without finishing; marked failed"
		status_row "$code" "failed_crashed" "$attempts" "-" "$used" "gave up after $attempts attempts"
		OUTCOME=failed_crashed
	elif (( budget < CAP_MARGIN )); then
		mark_failed "$code" "timeout"
		log "ring $code: used ${used}s of ${cap}s; marked failed"
		status_row "$code" "timeout" "$attempts" "-" "$used" "reached ${cap}s"
		OUTCOME="timeout"
	fi
	if [[ -n $OUTCOME ]]; then
		rm -f "$STATE/fresh/$code"
		mark_unsynced "$code"
		sync_repo "ring $code: failed ($OUTCOME)"
		return
	fi

	slice=$(( budget < left ? budget : left ))
	CUR_CODE=$code
	CUR_PREV_ATTEMPTS=$attempts
	CUR_USED=$used
	# counted before the run, so a crash that takes the whole job down also counts
	echo $(( attempts + 1 )) > "$dir/attempts.txt"
	log "ring $code: attempt $(( attempts + 1 )) started, at most ${slice}s (${used}s used before)"
	run_attempt "$code" $(( attempts + 1 )) "$slice"
	used=$(( used + ELAPSED ))
	echo "$used" > "$dir/seconds_used.txt"
	CUR_CODE=""
	CUR_PREV_ATTEMPTS=""
	rm -f "$STATE/fresh/$code"
	with=$(reported_version "$code")
	with="Anyonica ${with:-?}${ANYONICA_HEAD:+ ${ANYONICA_HEAD:0:12}}"

	case $OUTCOME in
		done)
			log "ring $code: finished in ${ELAPSED}s (${used}s in all), $with"
			status_row "$code" "done" $(( attempts + 1 )) "$ELAPSED" "$used" "$with"
			;;
		out_of_memory)
			echo "$attempts" > "$dir/attempts.txt"   # running out of memory is not a crash
			limit=$MAX_MEMORY_BYTES
			(( L_BYTES[MY_LEVEL] > limit )) && limit=${L_BYTES[MY_LEVEL]}
			prev=$(read_num "$dir/oom_bytes.txt")
			(( prev > limit )) && limit=$prev
			echo "$limit" > "$dir/oom_bytes.txt"
			next=$(ring_level "$code")
			if (( next > 0 )); then
				# it starts again from its last finished stage, with the full time, in a larger job
				echo 0 > "$dir/seconds_used.txt"
				OUTCOME=more_memory
				log "ring $code: out of memory after ${ELAPSED}s with $(gb "$MAX_MEMORY_BYTES") GB (exit code $EXIT_CODE); it goes on in a job of $(level_text "$next")"
				status_row "$code" "out_of_memory" $(( attempts + 1 )) "$ELAPSED" "$used" "limit $MAX_MEMORY_BYTES bytes; exit code $EXIT_CODE; goes on with $(gb "${L_BYTES[next]}") GB"
			else
				mark_failed "$code" "out of memory"
				log "ring $code: out of memory after ${ELAPSED}s with $(gb "$MAX_MEMORY_BYTES") GB (exit code $EXIT_CODE), the most the settings give; marked failed"
				status_row "$code" "out_of_memory" $(( attempts + 1 )) "$ELAPSED" "$used" "limit $MAX_MEMORY_BYTES bytes; exit code $EXIT_CODE; no larger job in the settings: failed"
			fi
			;;
		timeout)
			echo "$attempts" > "$dir/attempts.txt"   # running out of time is not a crash
			if (( used >= cap - CAP_MARGIN )); then
				mark_failed "$code" "timeout"
				log "ring $code: not finished after ${used}s; marked failed"
				status_row "$code" "timeout" $(( attempts + 1 )) "$ELAPSED" "$used" "reached ${cap}s"
			elif (( STAGES_DONE > 0 )); then
				: > "$STATE/fresh/$code"
				OUTCOME=paused
				log "ring $code: job time over after ${ELAPSED}s, $STAGES_DONE stage(s) finished; it continues in a later job"
				status_row "$code" "paused" $(( attempts + 1 )) "$ELAPSED" "$used" "$STAGES_DONE stage(s) finished; continues in a later job"
			elif (( slice >= FULL_SLICE - FRESH_TOLERANCE )); then
				mark_failed "$code" "timeout"
				log "ring $code: no stage finished in a whole job (${ELAPSED}s); marked failed"
				status_row "$code" "timeout" $(( attempts + 1 )) "$ELAPSED" "$used" "a stage needs more than one whole job (${slice}s)"
			else
				: > "$STATE/fresh/$code"
				OUTCOME=paused
				log "ring $code: job time over after ${ELAPSED}s before a stage finished; it gets a whole job next"
				status_row "$code" "paused" $(( attempts + 1 )) "$ELAPSED" "$used" "job ended before a stage finished; gets a whole job next"
			fi
			;;
		crashed)
			log "ring $code: crashed (exit code $EXIT_CODE) after ${ELAPSED}s"
			status_row "$code" "crashed" $(( attempts + 1 )) "$ELAPSED" "$used" "exit code $EXIT_CODE"
			;;
		env_error)
			# Mathematica did not get as far as loading Anyonica: do not blame the ring
			echo "$attempts" > "$dir/attempts.txt"
			echo "$CUR_USED" > "$dir/seconds_used.txt"
			if grep -aq 'ANYONICA_CHECK_FAILED' <(tail -n 5 "$dir/worker.log" 2>/dev/null); then
				OUTCOME=wrong_anyonica
				ANYONICA_WHY=$(grep -a 'ANYONICA_CHECK_FAILED' "$dir/worker.log" | tail -n 1 | sed 's/^ANYONICA_CHECK_FAILED //')
				log "ring $code: not started: $ANYONICA_WHY"
				status_row "$code" "wrong_anyonica" "-" "$ELAPSED" "$CUR_USED" "$ANYONICA_WHY; ring not blamed"
			else
				log "ring $code: Mathematica or Anyonica did not start (exit code $EXIT_CODE); see $code/worker.log"
				status_row "$code" "mathematica_did_not_start" "-" "$ELAPSED" "$CUR_USED" "exit code $EXIT_CODE; ring not blamed"
			fi
			;;
		wrong_anyonica)
			echo "$attempts" > "$dir/attempts.txt"
			echo "$CUR_USED" > "$dir/seconds_used.txt"
			log "ring $code: not started: $ANYONICA_WHY"
			status_row "$code" "wrong_anyonica" "-" "-" "$CUR_USED" "$ANYONICA_WHY; ring not blamed"
			;;
	esac
	mark_unsynced "$code"
	sync_repo "ring $code: $OUTCOME"
}

# Takes the first ring of the codes file that this job can work on. Sets CLAIMED.
CLAIMED=""
claim_next() {  # seconds left in this job
	local left=$1 code used budget need
	CLAIMED=""
	ALIVE_CACHE=()
	while IFS= read -r code; do
		[[ $(ring_state "$code") == pending ]] || continue
		[[ $(ring_level "$code") == "$MY_LEVEL" ]] || continue
		used=$(read_num "$BASEDIR/$code/seconds_used.txt")
		budget=$(( $(ring_cap "$code") - used ))
		# With QOS normal no ring is cut off by the end of a job: it is only started if this
		# job can give it what a whole new job could. On standby that holds for rings that
		# were cut off before.
		if (( budget >= CAP_MARGIN )) && { (( NO_CUT )) || [[ -e $STATE/fresh/$code ]]; }; then
			need=$(( FULL_SLICE - FRESH_TOLERANCE ))
			(( budget < need )) && need=$budget
			(( left < need )) && continue
		fi
		try_claim "$code" || continue
		if [[ $(ring_state "$code") != pending || $(ring_level "$code") != "$MY_LEVEL" ]]; then release_claim "$code"; continue; fi
		CLAIMED=$code
		return 0
	done < <(codes)
	return 1
}

# ------------------------------------------------------------------ inside a job: main

on_signal() {
	trap - TERM INT HUP
	log "job $SLURM_JOB_ID was told to stop (cancelled, or out of time)"
	if [[ -n $WORKER_PID ]]; then
		kill -TERM "$WORKER_PID" 2>/dev/null
		for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$WORKER_PID" 2>/dev/null || break; sleep 1; done
		kill -KILL "$WORKER_PID" 2>/dev/null
		wait "$WORKER_PID" 2>/dev/null
		WORKER_PID=""
	fi
	if [[ -n $CUR_CODE ]]; then
		# not the ring's fault
		[[ -n $CUR_PREV_ATTEMPTS ]] && echo "$CUR_PREV_ATTEMPTS" > "$BASEDIR/$CUR_CODE/attempts.txt"
		echo $(( CUR_USED + $(epoch) - CUR_T0 )) > "$BASEDIR/$CUR_CODE/seconds_used.txt"
		status_row "$CUR_CODE" "interrupted" "-" $(( $(epoch) - CUR_T0 )) "-" "job stopped; attempt not counted"
		mark_unsynced "$CUR_CODE"
	fi
	submit_unlock
	PUSH_TIMEOUT=90
	sync_repo "Negishi job $SLURM_JOB_ID stopped" 15
	[[ -n $CLAIMED ]] && release_claim "$CLAIMED"
	unlock_all
	exit 143
}

worker_main() {  # script-dir level generation streak
	load_config "$1"
	local generation=${3:-1} streak=${4:-0}
	MY_LEVEL=${2:-0}
	is_int "$MY_LEVEL" && (( MY_LEVEL >= 1 && MY_LEVEL <= NLEVELS )) \
		|| die "this job was submitted for job size number '$MY_LEVEL', which the settings no longer have. Run: negishi_search.sh start"
	guard_inside_job "${L_PART[MY_LEVEL]}" "${L_QOS[MY_LEVEL]}"
	is_int "$generation" || generation=1
	is_int "$streak" || streak=0
	OWNER=$SLURM_JOB_ID
	set_job_seconds "${L_MINUTES[MY_LEVEL]}"

	mkdir -p "$STATE"/{claims,unsynced,fresh,pending,logs}
	g rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "BASEDIR=$BASEDIR is not a git clone"
	ensure_excludes || die "cannot write the local ignore list"
	setup_git_env

	local job_end left made_progress=0 env_fails=0 env_trouble=0 settings_trouble=0 resized=0 f why
	job_end=$(job_end_epoch)
	JOB_END=$job_end

	# left over from this same job if Slurm started it a second time
	for f in "$STATE"/claims/*; do
		[[ -d $f && $(cat "$f/job" 2>/dev/null) == "$OWNER" ]] && rm -rf "$f"
	done
	for f in "$LOCK" "$SUBMIT_LOCK"; do
		why=$(cat "$f/owner" 2>/dev/null)
		[[ ${why%% *} == "$OWNER" ]] && rm -rf "$f"
	done

	trap on_signal TERM INT HUP
	trap unlock_all EXIT

	# Mathematica sees all cores of the node; these tell its libraries how many are ours
	export OMP_NUM_THREADS=${SLURM_CPUS_ON_NODE:-1} MKL_NUM_THREADS=${SLURM_CPUS_ON_NODE:-1}

	MAX_MEMORY_BYTES=$(( $(job_memory_bytes) / 100 * MEMORY_PERCENT ))
	log "job started on $(hostname -s): ${L_PART[MY_LEVEL]}/${L_QOS[MY_LEVEL]}, generation $generation, ${SLURM_CPUS_ON_NODE:-?} cores, memory limit for Mathematica $MAX_MEMORY_BYTES bytes ($(gb "$MAX_MEMORY_BYTES") GB), $(( (job_end - $(epoch)) / 60 )) minutes"

	if [[ -n ${SLURM_CPUS_ON_NODE:-} && ${SLURM_CPUS_ON_NODE} != "${L_CORES[MY_LEVEL]}" ]]; then
		log "this job has $SLURM_CPUS_ON_NODE cores, the settings now ask for ${L_CORES[MY_LEVEL]} in this size of job: the settings were changed after it was submitted. It ends here"
		resized=1
	elif ! why=$(anyonica_ok); then
		log "$why"
		settings_trouble=1
	elif ! write_pinned_wls; then
		log "cannot write $PINNED_WLS"
		env_trouble=1
	elif ! setup_mathematica; then
		env_trouble=1
	elif [[ ! -f $WORKER ]]; then
		log "cannot find $WORKER"
		env_trouble=1
	elif (( MAX_MEMORY_BYTES < 1000000000 )); then
		log "could not work out how much memory this job has"
		env_trouble=1
	else
		load_head_state
		while :; do
			if [[ -e $STATE/stop ]]; then log "stop file found: no more rings in this job"; break; fi
			left=$(( job_end - $(epoch) - SYNC_RESERVE_SECONDS ))
			(( left < MIN_SLICE_SECONDS )) && break
			claim_next "$left" || break
			process_ring "$CLAIMED" "$left"
			release_claim "$CLAIMED"
			CLAIMED=""
			case $OUTCOME in
				wrong_anyonica) settings_trouble=1; break ;;
				env_error)
					env_fails=$(( env_fails + 1 ))
					if (( env_fails >= 2 )); then env_trouble=1; break; fi
					sleep 60 & wait $!
					;;
				*)
					env_fails=0
					made_progress=1
					# a ring that needs a larger job: make sure there is one
					if [[ $OUTCOME == more_memory && ! -e $STATE/stop ]] && (( generation < MAX_GENERATIONS )); then
						top_up others $(( generation + 1 )) 0 ""
					fi
					;;
			esac
		done
	fi

	# the jobs that are needed next, within LEVELS and MAX_CORES. They start once this job is gone
	SUBMIT_AFTER=$SLURM_JOB_ID
	load_head_state
	count_need
	if [[ -e $STATE/stop ]]; then
		log "stop file found: no new job"
	elif (( settings_trouble )); then
		log "no new job. Put Anyonica right (see the line above), then run 'negishi_search.sh start'"
	elif (( NEED_TOTAL == 0 )); then
		log "no ring left that needs a new job"
	elif (( generation >= MAX_GENERATIONS )); then
		log "this chain of jobs reached MAX_GENERATIONS=$MAX_GENERATIONS; run 'negishi_search.sh start' to go on"
	elif (( made_progress )); then
		top_up all $(( generation + 1 )) 0 "" \
			&& log "$NEED_TOTAL ring(s) waiting for a job; this job submitted $TOPPED"
	elif (( streak + 1 >= ENV_FAIL_LIMIT )); then
		log "$ENV_FAIL_LIMIT jobs in a row got nothing done: giving up. Run 'negishi_search.sh check', then 'start'"
	elif (( env_trouble )); then
		top_up own $(( generation + 1 )) $(( streak + 1 )) "now+${ENV_RETRY_MINUTES}minutes" \
			&& log "Mathematica did not start in this job ($(( streak + 1 )) in a row); submitted $TOPPED job(s) to try again in $ENV_RETRY_MINUTES minutes"
	elif (( resized )); then
		top_up all $(( generation + 1 )) $(( streak + 1 )) "" \
			&& log "submitted $TOPPED job(s) with the sizes of the settings as they are now"
	else
		# nothing for a job of this size to do: other sizes may still need a job
		top_up others $(( generation + 1 )) $(( streak + 1 )) "" \
			&& log "this job found no ring to start; submitted $TOPPED job(s) of other sizes"
	fi

	# the last log lines, and anything other jobs could not push
	if [[ -n $(ls -A "$STATE/unsynced" 2>/dev/null) || -n $(ls -A "$STATE/pending" 2>/dev/null) ]]; then
		sync_repo "Negishi job $SLURM_JOB_ID: end of job" 120
	fi
	# tidy the repository now and then (only does something after thousands of new files)
	if (( job_end - $(epoch) > 900 )); then
		timeout 600 git -C "$BASEDIR" -c gc.autoDetach=false gc --auto -q < /dev/null > /dev/null 2>&1
	fi
	exit 0
}

# The test job of "negishi_search.sh check"
check_main() {  # script-dir
	load_config "$1"
	guard_inside_job cpu "$QOS"
	OWNER=$SLURM_JOB_ID
	STATE_REAL=$STATE
	local tmp="$STATE/check-$SLURM_JOB_ID" code rc bad=0 out k script why
	mkdir -p "$tmp"
	STATE=$tmp   # log lines of the test stay out of negishi.log
	PINNED_WLS="$tmp/run_ring_pinned.wls"
	setup_git_env
	say() { printf '%-5s %s\n' "$1" "$2"; [[ $1 == FAIL ]] && bad=1; return 0; }

	say OK "job $SLURM_JOB_ID on $(hostname -s): partition ${SLURM_JOB_PARTITION:-?}, QOS ${SLURM_JOB_QOS:-?}, account ${SLURM_JOB_ACCOUNT:-?}"
	MAX_MEMORY_BYTES=$(( $(job_memory_bytes) / 100 * MEMORY_PERCENT ))
	say OK "${SLURM_CPUS_ON_NODE:-?} cores; Mathematica would get $(gb "$MAX_MEMORY_BYTES") GB here (about 2 GB per core)"

	if why=$(anyonica_ok); then
		anyonica_ok > /dev/null
		if [[ -n $ANYONICA_DIR ]]; then
			say OK "Anyonica folder $ANYONICA_DIR is at commit $ANYONICA_HEAD${ANYONICA_COMMIT:+, the commit of the settings}"
		else
			say WARN "ANYONICA_DIR is not set: the Anyonica installed for Mathematica is used, whatever version that is"
		fi
	else
		say FAIL "$why"
	fi
	script=$PINNED_WLS
	write_pinned_wls || say FAIL "cannot write $PINNED_WLS"

	if setup_mathematica; then
		say OK "Mathematica: ${WOLFRAM_CMD[*]} ($(command -v "${WOLFRAM_CMD[0]}"))"
		code=$(codes | head -n 1)
		if [[ -z $code || ! -f $WORKER ]]; then
			say FAIL "no code in $CODES_FILE or no $WORKER"
		elif (( bad )); then
			say FAIL "run_ring.wls was not tried: Anyonica is not right (see above)"
		else
			FCS_ANYONICA_DIR=$ANYONICA_DIR FCS_ANYONICA_VERSION=$ANYONICA_VERSION FCS_WORKER=$WORKER \
			FCS_CODE=$code FCS_BASEDIR=$tmp FCS_MAXMEM=$MAX_MEMORY_BYTES \
				timeout --signal=TERM --kill-after=30 600 "${WOLFRAM_CMD[@]}" "$script" "$code" "$tmp" "$MAX_MEMORY_BYTES" < /dev/null > "$tmp/worker.log" 2>&1
			rc=$?
			if [[ $rc -eq 0 && -f $tmp/$code/summary.wxf ]]; then
				say OK "run_ring.wls computed ring $code: $(grep -a -m 1 WORKER_READY "$tmp/worker.log")"
				say OK "$(grep -a -m 1 ANYONICA_CHECK_OK "$tmp/worker.log" | sed 's/^ANYONICA_CHECK_OK/Anyonica was loaded from/')${ANYONICA_VERSION:+, version $ANYONICA_VERSION as the settings ask}"
				[[ -f $tmp/$code/log_pentagon/log.nb ]] || say FAIL "ring $code has no log_pentagon/log.nb: PrintLog does not work without a front end?"
			else
				say FAIL "run_ring.wls on ring $code gave exit code $rc. Its output:"
				sed 's/^/        /' "$tmp/worker.log" | tail -n 30
				[[ $rc -eq 10 ]] && echo "        (exit code 10: Anyonica could not be loaded, or it is not the Anyonica of the settings)"
			fi
		fi
	else
		say FAIL "no Mathematica after 'module load $MATHEMATICA_MODULE'"
	fi

	if out=$(timeout 120 git -C "$BASEDIR" ls-remote --heads origin "$BRANCH" 2>&1) && [[ -n $out ]]; then
		say OK "this node reaches GitHub and can read the repository"
		if out=$(timeout 120 git -C "$BASEDIR" push --dry-run origin "HEAD:refs/heads/$BRANCH" 2>&1); then
			say OK "the key is allowed to push"
		else
			say FAIL "the key cannot push: $(head -n 2 <<< "$out" | tr '\n' ' ')"
		fi
	else
		say FAIL "git cannot reach the repository from this node: $(head -n 2 <<< "$out" | tr '\n' ' ')"
	fi

	# would Slurm take the real jobs, submitted from a compute node? (nothing is submitted)
	for (( k = 1; k <= NLEVELS; k++ )); do
		if submit_worker "$k" 1 0 "" test-only 2> "$tmp/sbatch.err"; then
			say OK "Slurm accepts a job of $(level_text "$k"), ${L_MINUTES[k]} minutes, ${L_PART[k]}/${L_QOS[k]}, submitted from a compute node"
		elif (( k == 1 )); then
			say FAIL "a job cannot submit the jobs that follow it: $(tr '\n' ' ' < "$tmp/sbatch.err")"
		else
			say WARN "Slurm does not take a job of $(level_text "$k") (${L_PART[k]}/${L_QOS[k]}): $(tr '\n' ' ' < "$tmp/sbatch.err") Rings that need this size would wait for ever: take it out of the settings or ask RCAC"
		fi
	done

	rm -rf "$tmp"
	STATE=$STATE_REAL
	if (( bad )); then echo "CHECK FAILED: fix the FAIL lines before 'start'"; exit 1; fi
	echo "CHECK PASSED: './negishi_search.sh start' can go ahead"
}

# ------------------------------------------------------------------ commands on the login node

preflight() {
	local c accts why
	for c in sbatch squeue scancel scontrol git timeout split comm; do
		command -v "$c" >/dev/null 2>&1 || die "command '$c' not found. Run this on a Negishi login node"
	done
	c=$(scontrol show config 2>/dev/null | awk -F= '/^ClusterName/ { gsub(/[[:space:]]/, "", $2); print $2; exit }')
	if [[ -z $c ]]; then case "$(hostname -f 2>/dev/null)" in *"$CLUSTER"*) c=$CLUSTER ;; esac; fi
	[[ $c == "$CLUSTER" ]] || die "this is cluster '${c:-unknown}', not $CLUSTER. Partitions and limits are different elsewhere, so nothing is submitted"

	[[ -n $ACCOUNT ]] || die "ACCOUNT is not set. Put the name the command 'slist' shows in negishi.conf"
	case "$ACCOUNT" in
		standby|normal|highmem|gpu|cpu|interactive) die "ACCOUNT=$ACCOUNT is a QOS or partition, not an account. Use the name the command 'slist' shows" ;;
	esac
	accts=$(sacctmgr -nP show assoc where user="$ME" format=account 2>/dev/null | sort -u)
	if [[ -n $accts ]] && ! grep -qxF -- "$ACCOUNT" <<< "$accts"; then
		die "ACCOUNT=$ACCOUNT is not one of your accounts ($(tr '\n' ' ' <<< "$accts"))"
	fi
	if [[ $QOS == standby ]]; then
		(( MAX_CORES <= STANDBY_ACCOUNT_CORES )) || die "MAX_CORES=$MAX_CORES is more than the $STANDBY_ACCOUNT_CORES standby cores one account may use"
	fi

	g rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "BASEDIR=$BASEDIR is not a git clone of the results repository"
	g rev-parse --verify -q "origin/$BRANCH" >/dev/null || die "origin/$BRANCH not found in $BASEDIR"
	[[ -s $CODES_FILE ]] || die "$CODES_FILE is missing or empty"
	[[ -f $WORKER ]] || die "$WORKER is missing"
	[[ -f $SCRIPT_DIR/negishi_search.sh ]] || die "this script must keep the name negishi_search.sh"
	[[ -z $SSH_KEY || -f $SSH_KEY ]] || die "SSH_KEY=$SSH_KEY does not exist"
	case "$BASEDIR/" in
		"$HOME"/*) echo "note: BASEDIR is in your home folder (25 GB). The logs of big rings are large; scratch (\$RCAC_SCRATCH) is the safer place." ;;
		/depot/*)  echo "note: BASEDIR is in the Data Depot, which is storage that a group pays for." ;;
	esac
	why=$(anyonica_ok) || die "$why"
	anyonica_ok > /dev/null   # in this shell: sets ANYONICA_HEAD

	mkdir -p "$STATE"/{claims,unsynced,fresh,pending,logs}
	ensure_excludes || die "cannot write the local ignore list"
	setup_git_env
}

# What the settings can take from the account at most
print_footprint() {
	local k
	echo "What this search takes at most with these settings (account $ACCOUNT):"
	if [[ $QOS == normal ]]; then
		echo "  Regular nodes (partition cpu, QOS normal): $MAX_CORES cores at the same time."
		echo "  While a job runs, its cores are taken out of the cores of account $ACCOUNT."
	else
		echo "  Regular nodes (partition cpu, QOS standby): $MAX_CORES idle cores at the same time."
		echo "  Standby cores are not taken out of the cores of account $ACCOUNT. A standby job ends after 4 hours."
	fi
	for (( k = 1; k <= NLEVELS; k++ )); do
		[[ ${L_PART[k]} == cpu ]] || continue
		echo "    up to ${L_JOBS[k]} job(s) of ${L_CORES[k]} cores ($(gb "${L_BYTES[k]}") GB for Mathematica), $(( L_MINUTES[k] / 60 )) h $(( L_MINUTES[k] % 60 )) min each at most"
	done
	if [[ $HIGHMEM == yes ]]; then
		echo "  1 TB nodes (partition highmem): one job of $HIGHMEM_CORES cores ($(gb "${L_BYTES[NLEVELS]}") GB for Mathematica), 24 hours at most,"
		echo "  and only when a ring ran out of memory in the largest job above. An account can run 128 cores there"
		echo "  at a time, so while that job runs nobody else in account $ACCOUNT can use the 1 TB nodes."
	else
		echo "  1 TB nodes: not used."
	fi
	if command -v slist >/dev/null 2>&1; then
		echo "What your accounts have now (the command 'slist'):"
		slist 2>&1 | head -n 25 | sed 's/^/    /'
	else
		echo "The command 'slist' shows how many cores account $ACCOUNT has."
	fi
}

cmd_start() {
	local k a only=()
	if [[ ${1:-} == --only ]]; then
		shift
		(( $# > 0 )) || die "start --only needs codes, e.g.: negishi_search.sh start --only 6_1_0_5 6_1_0_9 7_1_0_8"
		for a in "$@"; do valid_code "$a" || die "start --only: '$a' is not a code"; only+=( "$a" ); done
		mkdir -p "$STATE"
		printf '%s\n' "${only[@]}" > "$ONLY_FILE"
	elif (( $# > 0 )); then
		die "start: unknown argument '$1'"
	elif [[ -e $ONLY_FILE ]]; then
		rm -f "${ONLY_FILE:?}"
	fi
	preflight
	rm -f "${STATE:?}/stop"
	if [[ -s $ONLY_FILE ]]; then
		echo "ONLY these rings are worked on until the next 'start' without --only: $(tr '\n' ' ' < "$ONLY_FILE")"
		echo
	fi
	print_footprint
	echo
	load_head_state
	count_need
	echo "$NEED_TOTAL ring(s) wait for a job:"
	for (( k = 1; k <= NLEVELS; k++ )); do
		(( NEED[k] > 0 )) && echo "  ${NEED[k]} for a job of $(level_text "$k")"
	done
	(( NEED[0] > 0 )) && echo "  ${NEED[0]} more ran out of memory in the largest job these settings allow; they wait until the settings allow a larger one"
	top_up all 1 0 "" || die "the jobs could not be submitted (see the lines above)"
	if (( TOPPED == 0 )); then
		echo "Nothing to submit: the jobs in the queue are enough, or MAX_CORES=$MAX_CORES is reached."
	else
		echo "$TOPPED job(s) submitted. Watch them with: ./negishi_search.sh status"
	fi
	return 0
}

cmd_check() {
	preflight
	local cores=4
	(( cores > MAX_CORES )) && cores=$MAX_CORES
	submit_job check cpu "$QOS" "$cores" 20 "" --check-job "$SCRIPT_DIR" || die "the test job was not submitted"
	echo "Test job $SUBMITTED_ID submitted ($cores cores, 20 minutes at most, partition cpu, QOS $QOS)."
	echo "When 'squeue -u $ME' no longer shows it, read the result with:"
	echo "  cat $STATE/logs/check-$SUBMITTED_ID.out"
}

cmd_status() {
	local code k names n_done=0 n_failed=0 n_pending=0 n_running=0 total=0 out
	local -a waiting=()
	g rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "BASEDIR=$BASEDIR is not a git clone"
	names="$JOB_NAME-check"
	for (( k = 1; k <= NLEVELS + 2; k++ )); do names="$names,$JOB_NAME-L$k"; done
	echo "Jobs:"
	if out=$(squeue -u "$ME" -n "$names" -o '%.10i %.13j %.8P %.8q %.12a %.3t %.11M %.11l %.5C %R' 2>/dev/null); then
		echo "$out"
		if grep -qE 'AssocGrp|QOSGrp|AssocMax|QOSMax' <<< "$out"; then
			echo "  (a job that waits with AssocGrp... or QOSGrp... as the reason: the account has no cores free for it now,"
			echo "   or the job is larger than what the account has. 'slist' shows the account's cores.)"
		fi
	else
		echo "  (squeue did not answer)"
	fi
	load_head_state
	ALIVE_CACHE=()
	for (( k = 0; k <= NLEVELS; k++ )); do waiting[k]=0; done
	while IFS= read -r code; do
		total=$(( total + 1 ))
		case $(ring_state "$code") in
			done)   n_done=$(( n_done + 1 )) ;;
			failed) n_failed=$(( n_failed + 1 )) ;;
			*)
				n_pending=$(( n_pending + 1 ))
				if claimed_by_other "$code"; then n_running=$(( n_running + 1 ))
				else k=$(ring_level "$code"); waiting[k]=$(( waiting[k] + 1 ))
				fi
				;;
		esac
	done < <(codes)
	echo
	if [[ -s $ONLY_FILE ]]; then
		echo "Only the rings of 'start --only' are worked on now: $(tr '\n' ' ' < "$ONLY_FILE")"
		echo "'./negishi_search.sh start' without --only goes on with all of $(basename "$CODES_FILE")."
	fi
	echo "Rings: $total in $(basename "$(codes_file)"): $n_done done, $n_failed failed, $n_pending to do ($n_running of them running now)"
	for (( k = 1; k <= NLEVELS; k++ )); do
		(( waiting[k] > 0 )) && echo "  ${waiting[k]} wait for a job of $(level_text "$k")"
	done
	(( waiting[0] > 0 )) && echo "  ${waiting[0]} ran out of memory in the largest job the settings allow"
	echo "Not pushed yet: $(ls -A "$STATE/unsynced" 2>/dev/null | wc -l) ring folder(s), $(g rev-list --count "origin/$BRANCH..HEAD" 2>/dev/null || echo '?') commit(s)"
	if [[ -f $LOGFILE ]]; then echo; echo "Last lines of $(basename "$LOGFILE"):"; tail -n 12 "$LOGFILE"; fi
	[[ -e $STATE/stop ]] && echo && echo "A stop file is set: jobs finish their ring and no new ones are submitted. 'start' removes it."
	return 0
}

cmd_push() {
	preflight
	sync_repo "Negishi: push from the login node" 60 && echo "Everything is pushed." || echo "Not everything could be pushed; see the lines above."
}

cmd_retry() {
	preflight
	(( $# > 0 )) || die "retry needs codes, e.g.: negishi_search.sh retry 7_1_0_18"
	local code f done_codes=""
	lock 120 || die "another job is using the repository; try again in a few minutes"
	trap unlock_all EXIT
	for code in "$@"; do
		valid_code "$code" || { echo "skipping '$code': not a code"; continue; }
		ALIVE_CACHE=()
		if claimed_by_other "$code"; then echo "skipping $code: a job is working on it"; continue; fi
		for f in failed.txt attempts.txt seconds_used.txt; do
			g rm -q --cached --ignore-unmatch -- "$code/$f" >/dev/null 2>&1
			rm -f "${BASEDIR:?}/${code:?}/${f:?}"
		done
		# it ran out of memory in the largest job: start again from the smallest
		if [[ $(ring_level "$code") == 0 ]]; then
			g rm -q --cached --ignore-unmatch -- "$code/oom_bytes.txt" >/dev/null 2>&1
			rm -f "${BASEDIR:?}/${code:?}/oom_bytes.txt"
		fi
		rm -f "${STATE:?}/fresh/${code:?}"
		echo "ring $code will be tried again, in a job of $(level_text "$(ring_level "$code")")"
		done_codes="$done_codes $code"
		log "ring $code: marked for another try"
	done
	g diff --cached --quiet || g commit -q -m "Negishi: retry$done_codes" >/dev/null
	sync_locked "Negishi: retry$done_codes"
	unlock
	echo "Now run: ./negishi_search.sh start"
}

# True if the ring's results were computed, from the first stage on, with the Anyonica of the settings
computed_with_current() {  # code
	local f="$BASEDIR/$1/anyonica_used.csv" line ver com rest
	[[ -f $f ]] || return 1
	line=$(grep -a 'raw_pentagon_solutions\.wxf' "$f" | tail -n 1)
	[[ -n $line ]] || return 1
	IFS=, read -r rest rest ver com rest <<< "$line"
	if [[ -n $ANYONICA_DIR ]]; then [[ $com == "$ANYONICA_HEAD" ]]; else [[ $ver == "$ANYONICA_VERSION" ]]; fi
}

# Moves everything in a finished ring's folder into a subfolder, so that the ring is
# computed again from the first stage. The lock must be held.
redo_ring() {  # code subfolder
	local code=$1 dest=$2 dir="$BASEDIR/$1" e name line tmp
	# files that were deleted on scratch come back from the repository first
	if [[ -n $(g ls-files --deleted -- "$code" | head -n 1) ]]; then
		g checkout -q HEAD -- "$code" || return 1
	fi
	[[ -d $dir ]] || return 1
	mkdir -p "$dir/$dest" || return 1
	for e in "$dir"/* "$dir"/.[!.]*; do
		[[ -e $e ]] || continue
		name=${e##*/}
		case "$name" in before_redo_*|oom_bytes.txt) continue ;; esac
		g mv -k -- "$code/$name" "$code/$dest/$name" >/dev/null 2>&1
		if [[ -e $e ]]; then mv -- "$e" "$dir/$dest/$name" || return 1; fi
	done
	# the local ignore list (big files that are not pushed) follows the files
	tmp="$EXCLUDE.tmp.$$"
	while IFS= read -r line || [[ -n $line ]]; do
		case "$line" in
			"/$code/log_*/*"|"!/$code/log_*/log.nb") printf '%s\n' "$line" "${line/"$code/"/"$code/$dest/"}" ;;
			"/$code/before_redo_"*|"!/$code/before_redo_"*) printf '%s\n' "$line" ;;
			"/$code/"*|"!/$code/"*) printf '%s\n' "${line/"$code/"/"$code/$dest/"}" ;;
			*) printf '%s\n' "$line" ;;
		esac
	done < "$EXCLUDE" > "$tmp" && mv -f "$tmp" "$EXCLUDE"
	rm -f "${STATE:?}/fresh/${code:?}"
	status_row "$code" "redo" "-" "-" "-" "all stages again; the results so far are in $dest/"
	mark_unsynced "$code"
}

cmd_redo() {
	local all=0 force=0 a code n=0 same=0 list=() stamp dest last
	for a in "$@"; do
		case "$a" in
			--all)   all=1 ;;
			--force) force=1 ;;
			-*)      die "redo: unknown option $a" ;;
			*)       valid_code "$a" || die "redo: '$a' is not a code"; list+=( "$a" ) ;;
		esac
	done
	(( all || ${#list[@]} > 0 )) || die "redo needs codes or --all, e.g.: negishi_search.sh redo 6_1_0_5 6_1_0_9 7_1_0_8"
	(( all && ${#list[@]} > 0 )) && die "redo: give codes or --all, not both"
	preflight
	[[ -n $ANYONICA_COMMIT || -n $ANYONICA_VERSION ]] \
		|| die "redo computes finished rings again with another Anyonica. Set ANYONICA_DIR and ANYONICA_COMMIT (or ANYONICA_VERSION) in negishi.conf first, so that it is certain which Anyonica the jobs use"
	if (( all )); then mapfile -t list < <(ALL_CODES=1 codes); fi
	lock 120 || die "another job is using the repository; try again in a few minutes"
	trap unlock_all EXIT
	load_head_state
	last=$(g rev-parse --short HEAD 2>/dev/null)
	stamp=$(date -u +%Y%m%d-%H%M%S)
	dest="before_redo_$stamp"
	ALIVE_CACHE=()
	for code in ${list[@]+"${list[@]}"}; do
		if [[ $(ring_state "$code") != "done" ]]; then
			(( all )) || echo "skipping $code: not a finished ring (failed rings: use retry)"
			continue
		fi
		if claimed_by_other "$code"; then echo "skipping $code: a job is working on it"; continue; fi
		if (( ! force )) && computed_with_current "$code"; then
			same=$(( same + 1 ))
			(( all )) || echo "skipping $code: already computed with this Anyonica (--force does it anyway)"
			continue
		fi
		if redo_ring "$code" "$dest"; then
			n=$(( n + 1 ))
		else
			echo "ring $code: could not move its files; left as it is"
		fi
	done
	if (( n == 0 )); then
		unlock
		echo "No ring to redo.$( (( same > 0 )) && echo " $same finished ring(s) were computed with this Anyonica already.")"
		return 0
	fi
	log "redo: $n finished ring(s) will be computed again from the first stage; their results so far are in $dest/ in each ring's folder"
	g diff --cached --quiet || g commit -q -m "Negishi: redo of $n ring(s); results so far moved to $dest/" >/dev/null
	sync_locked "Negishi: redo of $n ring(s); results so far moved to $dest/"
	unlock
	echo "$n ring(s) will be computed again from the first stage, with Anyonica ${ANYONICA_HEAD:-version $ANYONICA_VERSION}."
	echo "Their results so far were moved to $dest/ inside each ring's folder (commit $last is the last one with the old layout)."
	(( same > 0 )) && echo "$same finished ring(s) were left alone: already computed with this Anyonica."
	echo "Now run: ./negishi_search.sh start"
}

# Puts the Anyonica folder at the commit of the settings (clones it first if it is not there)
cmd_anyonica() {
	[[ -n $ANYONICA_DIR && -n $ANYONICA_COMMIT ]] || die "set ANYONICA_DIR and ANYONICA_COMMIT in negishi.conf first"
	local jobs v
	if anyonica_ok > /dev/null; then
		echo "Anyonica in $ANYONICA_DIR is at commit $ANYONICA_COMMIT already."
	else
		jobs=$(my_jobs 2>/dev/null)
		[[ -z $jobs ]] || die "jobs of the search are in the queue. Changing Anyonica under them would mix versions: run 'negishi_search.sh stop' first"
		if [[ ! -e $ANYONICA_DIR ]]; then
			mkdir -p "$ANYONICA_DIR" && git -C "$ANYONICA_DIR" init -q && git -C "$ANYONICA_DIR" remote add origin "$ANYONICA_URL" \
				|| die "could not make $ANYONICA_DIR"
		fi
		git -C "$ANYONICA_DIR" rev-parse --git-dir > /dev/null 2>&1 || die "ANYONICA_DIR=$ANYONICA_DIR exists but is not a git clone"
		if git -C "$ANYONICA_DIR" rev-parse -q --verify HEAD > /dev/null 2>&1 \
			&& [[ -n $(git --no-optional-locks -C "$ANYONICA_DIR" status --porcelain --untracked-files=no | head -n 1) ]]; then
			die "files in $ANYONICA_DIR were changed by hand. Undo that first (git -C $ANYONICA_DIR status shows them)"
		fi
		if ! git -C "$ANYONICA_DIR" cat-file -e "$ANYONICA_COMMIT^{commit}" 2>/dev/null; then
			echo "Fetching commit $ANYONICA_COMMIT from $(git -C "$ANYONICA_DIR" remote get-url origin 2>/dev/null) (several hundred MB) ..."
			git -C "$ANYONICA_DIR" fetch -q --depth 1 origin "$ANYONICA_COMMIT" < /dev/null 2>/dev/null \
				|| git -C "$ANYONICA_DIR" fetch -q origin < /dev/null \
				|| die "could not fetch from $ANYONICA_URL"
		fi
		git -C "$ANYONICA_DIR" cat-file -e "$ANYONICA_COMMIT^{commit}" 2>/dev/null || die "commit $ANYONICA_COMMIT was not found in the Anyonica repository"
		git -C "$ANYONICA_DIR" checkout -q --detach "$ANYONICA_COMMIT" < /dev/null || die "could not check out $ANYONICA_COMMIT"
		ANYONICA_DIR=$(cd "$ANYONICA_DIR" && pwd -P)
		v=$(anyonica_ok) || die "$v"
		echo "Anyonica in $ANYONICA_DIR is now at commit $ANYONICA_COMMIT."
	fi
	v=$(grep -o '"Version"[[:space:]]*->[[:space:]]*"[^"]*"' "$ANYONICA_DIR/PacletInfo.m" 2>/dev/null | grep -o '[0-9][0-9.]*' | head -n 1)
	echo "Its PacletInfo.m says version ${v:-?}."
	if [[ -n $ANYONICA_VERSION && -n $v && $v != "$ANYONICA_VERSION" ]]; then
		echo "WARNING: ANYONICA_VERSION in the settings is $ANYONICA_VERSION. No ring would be started; make the two agree."
	fi
	return 0
}

# Old and new counts of rings that were computed again (compare_redo.wls). A few seconds of
# Mathematica on the login node; it only reads the small summary files
cmd_compare() {
	local a
	for a in "$@"; do valid_code "$a" || die "compare: '$a' is not a code"; done
	[[ -f $SCRIPT_DIR/compare_redo.wls ]] || die "compare_redo.wls is not in $SCRIPT_DIR"
	setup_mathematica > /dev/null || die "no Mathematica after 'module load $MATHEMATICA_MODULE'"
	FCS_COMPARE_ARGS=$(printf '%s\n' "$BASEDIR" "$@") \
		"${WOLFRAM_CMD[@]}" "$SCRIPT_DIR/compare_redo.wls" "$BASEDIR" "$@" < /dev/null
}

cmd_stop() {
	local ids
	mkdir -p "$STATE"
	: > "$STATE/stop"
	if [[ ${1:-} == --after-ring ]]; then
		echo "Jobs finish the ring they are on and then end. No new jobs are submitted until 'start'."
		return 0
	fi
	ids=$(my_jobs | cut -d'|' -f1 | tr '\n' ' ') || die "squeue did not answer; nothing was cancelled. Try again in a minute"
	if [[ -z ${ids// /} ]]; then echo "No jobs of the search are in the queue."; return 0; fi
	# shellcheck disable=SC2086
	scancel $ids && echo "Cancelled the jobs of the search: $ids. Rings that were running are not counted as failed."
}

usage() {
	cat <<'USAGE'
negishi_search.sh: fusion category search on Negishi

  ./negishi_search.sh check                 one small test job: Mathematica, Anyonica, GitHub
  ./negishi_search.sh start                 submit the jobs (run again any time to top them up)
  ./negishi_search.sh start --only CODE...  the same, but only for these rings (a test before the real run)
  ./negishi_search.sh status                jobs in the queue, counts of rings, last log lines
  ./negishi_search.sh push                  commit and push whatever is finished but not pushed
  ./negishi_search.sh retry CODE...         give failed rings (e.g. 7_1_0_18) another go
  ./negishi_search.sh redo CODE...          compute finished rings again from the first stage, with
  ./negishi_search.sh redo --all            the Anyonica of the settings; the results so far are kept
                                            in a subfolder of each ring's folder
  ./negishi_search.sh compare [CODE...]     counts from before a redo next to the new ones
  ./negishi_search.sh anyonica              put the Anyonica folder at the commit of the settings
  ./negishi_search.sh stop [--after-ring]   cancel the jobs, or let them finish their ring

Settings are in negishi.conf next to the script.
USAGE
}

# ------------------------------------------------------------------ entry

case "${1:-}" in
	--worker)    shift; worker_main "$@" ;;
	--check-job) shift; check_main "$@" ;;
	start|check|status|push|retry|redo|compare|anyonica|stop)
		cmd=$1; shift
		# Output cut short by a pipe (| head) must not stop a command half way through its git work
		[[ $cmd == status || $cmd == compare ]] || trap '' PIPE
		load_config "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
		"cmd_$cmd" "$@"
		;;
	*)
		if [[ -n ${SLURM_JOB_ID:-} && -z ${1:-} ]]; then
			die "submitted by hand. Use: negishi_search.sh start"
		fi
		usage
		;;
esac
