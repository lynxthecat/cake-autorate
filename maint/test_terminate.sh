#!/usr/bin/env bash
# Run with: timeout 15s bash maint/test_terminate.sh [path/to/lib.sh]
set -eu -o pipefail
IFS=' ,'
. "${1:-$(dirname "${BASH_SOURCE[0]}")/../lib.sh}"
exec {ready_fd}<> <(:)
wait_calls=()
children=()
wait()
{
	wait_calls+=("$1")
	builtin wait "$@"
}
cleanup()
{
	local pid
	for pid in "${children[@]}"; do
		if [[ -d /proc/${pid} ]]; then builtin kill -KILL -- "${pid}" 2>/dev/null || :; fi
		builtin wait "${pid}" 2>/dev/null || :
	done
}
trap cleanup EXIT
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
assert_gone() { [[ ! -d /proc/$1 ]] || fail "PID $1 still exists"; }
assert_waited() { local x; for x in "${wait_calls[@]}"; do [[ $x == "$1" ]] && return 0; done; fail "PID $1 not waited for"; }
assert_not_waited() { local x; for x in "${wait_calls[@]}"; do [[ $x != "$1" ]] || fail "unexpected wait for $1"; done; }
worker()
{
	trap - EXIT
	if [[ $1 == ignore ]]; then trap '' TERM; else trap 'exit 23' TERM; fi
	printf 'ready\n' >&"${ready_fd}"
	read -r -t 30 -u "${__sleep_fd}" || :
}
start_worker()
{
	worker "$1" &
	child=$! children+=("$!")
	read -r -t 2 -u "${ready_fd}" || fail 'worker did not start'
}
start_worker normal; unrelated=$child
terminate '' || :
[[ ${#wait_calls[@]} == 0 ]] || fail 'wait for empty input'
: &
dead=$! children+=("$!")
for ((j=0; j<100; j++)); do [[ -d /proc/$dead ]] || break; sleep_s 0.01; done
assert_gone "$dead"
start_worker normal; a=$child
start_worker normal; b=$child
terminate "$dead $a $b" || :
for pid in "$dead" "$a" "$b"; do assert_gone "$pid"; assert_waited "$pid"; done
assert_not_waited "$unrelated"
kill -0 "$unrelated" || fail 'unrelated child killed'
printf 'PASS: empty, already exited, graceful exit, multiple PIDs, unrelated child\n'
start_worker ignore; stubborn=$child
terminate "$stubborn" 100
assert_gone "$stubborn"; assert_waited "$stubborn"
printf 'PASS: TERM timeout and KILL\n'
# Model a surviving child without inducing an uninterruptible kernel task.
# Signal delivery fails; kill -0 still sees the worker; wait must not block.
start_worker ignore; survivor=$child
kill() { if [[ $1 == -TERM || $1 == -KILL ]]; then return 1; fi; builtin kill "$@"; }
status=0; terminate "$survivor" 0 || status=$?
unset -f kill
[[ $status == 1 ]] || fail 'forced-kill status lost'
kill -0 "$survivor" || fail 'mock survivor unexpectedly exited'
assert_not_waited "$survivor"
# A permission-denied probe must not turn into a blocking wait either.
kill() { return 1; }
terminate "$survivor" 100 || :
unset -f kill
assert_not_waited "$survivor"
printf 'PASS: surviving child and failed liveness probe\n'
# Start a private process group. Although it is our child in this test,
# negative IDs are group targets (as with IRTT), not wait operands.
set -m
start_worker normal; group=$child
set +m
terminate "-$group" 300 || :
assert_gone "$group"; assert_not_waited "-$group"; assert_not_waited "$group"
printf 'PASS: negative process-group ID\n'
kill -0 "$unrelated" || fail 'unrelated child killed'
assert_not_waited "$unrelated"
printf 'All termination tests passed.\n'
