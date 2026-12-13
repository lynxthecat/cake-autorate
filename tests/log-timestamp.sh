#!/usr/bin/env bash
# Exercise only log_msg(), never start cake-autorate or touch router state.
# Usage: bash tests/log-timestamp.sh check cake-autorate.sh
#        time bash tests/log-timestamp.sh bench cake-autorate.sh replay 20000 pipe 20
# For bench, use unset TZ or export an explicit equivalent timezone beforehand.
set -fu -o pipefail
export LC_ALL=C
IFS=' ,'
mode=${1:?check or bench}
script=${2:?path to cake-autorate.sh}
source <(sed -n '/^log_msg()$/,/^}$/p' "$script")
declare -F log_msg >/dev/null || exit 1
log_datetime_epoch='' log_datetime=''
print_to_stdout=0 log_to_file=1 use_logger=0 debug=0 log_DEBUG_messages_to_syslog=0

case $mode in
check)
    work=$(mktemp -d) || exit 1
    trap 'rm -rf "$work"' EXIT
    fail() { echo "FAIL: $*" >&2; exit 1; }
    export TZ='GMT0BST,M3.5.0/1,M10.5.0/2'
    # Replace the Bash special variable only inside this isolated test process.
    unset EPOCHREALTIME
    conversions=0
    printf() {
        if [[ $1 == -v && $2 == log_datetime ]]; then ((++conversions)); fi
        builtin printf "$@"
    }
    logger() {
        builtin printf '%s\n' "$@" >> "$work/syslog"
        EPOCHREALTIME=1735689602.000001
    }
    print_to_stdout=1 log_fd=-1 log_file_path=$work/log instance_id=test
    record() {
        EPOCHREALTIME=$1
        log_msg "$2" "$4" >> "$work/stdout" || fail 'log_msg'
        builtin printf '%s; %s; %s; %s\n' "$2" "$3" "$1" "$4" >> "$work/expected"
    }
    record 0.000000 DATA 1970-01-01-00:00:00 'zero'
    record 0.999999 LOAD 1970-01-01-00:00:00 'same second; %s'
    ((conversions == 1)) || fail 'cache hit at epoch zero'
    record 1704067199.999999 DATA 2023-12-31-23:59:59 'before midnight'
    record 1704067200.000000 DATA 2024-01-01-00:00:00 'midnight'
    record 1711846799.999999 DATA 2024-03-31-00:59:59 'before spring DST'
    record 1711846800.000000 DATA 2024-03-31-02:00:00 'spring DST'
    record 1729990799.999999 DATA 2024-10-27-01:59:59 'before autumn DST'
    record 1729990800.000000 DATA 2024-10-27-01:00:00 'autumn DST'
    record 1729990799.000001 DATA 2024-10-27-01:59:59 'backward adjustment'
    record 1735689600.000000 DATA 2025-01-01-00:00:00 'forward adjustment'
    ((conversions == 9)) || fail 'cache misses'
    EPOCHREALTIME=1735689601.000000
    log_msg DEBUG 'disabled' >> "$work/stdout" || fail 'disabled debug'
    ((conversions == 9)) || fail 'disabled debug formatted a date'
    # Also exercise the existing descriptor path, retaining the stdout output.
    exec {log_fd}>> "$work/log"
    use_logger=1 debug=1 log_DEBUG_messages_to_syslog=1
    record 1735689601.999999 ERROR 2025-01-01-00:00:01 'logger crosses second'
    record 1735689601.000001 SYSLOG 2025-01-01-00:00:01 'same second'
    record 1735689601.000002 DEBUG 2025-01-01-00:00:01 'debug enabled'
    ((conversions == 10)) || fail 'syslog/cache interaction'
    exec {log_fd}>&-
    cmp "$work/stdout" "$work/expected" || fail 'stdout bytes'
    cmp "$work/log" "$work/expected" || fail 'file/descriptor bytes'
    builtin printf '%s\n' -t cake-autorate.test 'ERROR: 1735689601.999999 logger crosses second' -t cake-autorate.test 'INFO: 1735689601.000001 same second' -t cake-autorate.test 'DEBUG: 1735689601.000002 debug enabled' > "$work/expected_syslog"
    cmp "$work/syslog" "$work/expected_syslog" || fail 'syslog arguments'
    # Independent shell process can update its copy without affecting the parent.
    (print_to_stdout=0; log_to_file=0; use_logger=0; EPOCHREALTIME=1735689602.000000; log_msg DATA child; [[ $log_datetime_epoch == 1735689602 ]]) || fail 'child cache'
    [[ $log_datetime_epoch == 1735689601 ]] || fail 'parent cache'
    echo 'PASS: clock boundaries, DST, cache hits/misses, debug, syslog, stdout, file, descriptor and process isolation'
    ;;
bench)
    sample_mode=${3:-real} count=${4:-20000} output=${5:-fd} group=${6:-20}
    case $output in
        fd) exec {log_fd}>/dev/null ;;
        pipe) exec {log_fd}> >(cat >/dev/null); reader=$! ;;
        *) echo 'output must be fd or pipe' >&2; exit 1 ;;
    esac
    payload='1765600000.123456; 123456; 12345; 95; 12; 1765600000.012345; 1.1.1.1; 1234; 4000; 4200; 100; 200; 30000; 2500; 2700; 100; 200; 30000; 400; 100; 10000; 15000; 400; 100; 10000; 15000; dl_high; ul_low; 120000; 20000'
    case $sample_mode in
        real) for ((i=0;i<count;i++)); do log_msg DATA "$payload"; done ;;
        replay)
            unset EPOCHREALTIME
            epoch=1765600000
            for ((i=0;i<count;i++)); do
                if ((i%group==0)); then ((epoch+=1)); fi
                EPOCHREALTIME=${epoch}.123456
                log_msg DATA "$payload"
            done ;;
        *) echo 'sample mode must be real or replay' >&2; exit 1 ;;
    esac
    if [[ $output == pipe ]]; then exec {log_fd}>&-; wait "$reader"; fi
    ;;
*) echo 'mode must be check or bench' >&2; exit 1 ;;
esac
