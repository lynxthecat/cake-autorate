#!/usr/bin/env python3
"""Linux-only accelerated terminate() benchmark; no real networking or router I/O.

Run with two lib.sh files (baseline, candidate), preferably under timeout 120s.
Set BASH_BIN to select a 64-bit Bash binary with exported jobstats symbol js.
The /proc reader assumes the jobstats layout used in Bash 5.2/5.3.
"""
import os
import shlex
import statistics
import struct
import subprocess
import sys

bash = os.path.realpath(os.environ.get('BASH_BIN', '/bin/bash'))
syms = {s.split()[-1]: int(s.split()[0], 16)
        for s in subprocess.check_output(['nm', '-D', bash], text=True).splitlines()
        if len(s.split()) == 3 and s.split()[-1] == 'js'}
if 'js' not in syms or struct.calcsize('l') != 8:
    sys.exit('Requires 64-bit Bash with an exported js symbol')

SETUP = r'''
set +m
set -u
IFS=' ,'
exec {ready_fd}<> <(:)
live=()
for ((j=0;j<5;j++)); do sleep 120 & live+=("$!"); done
trap 'kill "${live[@]}" 2>/dev/null; wait "${live[@]}" 2>/dev/null || :' EXIT
# Accelerate the existing termination polling, not the measured work.
sleep_s() { read -r -t 0.002 -u "${__sleep_fd}" || :; }
worker() {
    trap - EXIT
    printf 'ready\n' >&"${ready_fd}"
    read -r -t 30 -u "${__sleep_fd}" || :
}
cycle() {
    local j pid k
    for ((j=0;j<$1;j++)); do
        worker & pid=$!
        read -r -t 2 -u "${ready_fd}" || exit 2
        terminate "$pid" || :
        # The baseline returns immediately after KILL. Allow it to be reaped
        # without consuming its exit status (this is not measured work).
        for ((k=0;k<100;k++)); do
            [[ -d /proc/${pid} ]] || break
            sleep_s 0.1
        done
        [[ ! -d /proc/${pid} ]] || { kill -KILL "$pid" 2>/dev/null || :; exit 3; }
    done
}
empty() { local i=0; while ((i<50000)); do ((i+=1)); done; }
work() {
    local n=0 p=0 sum=0 x=0 s reflector
    local -a d=(0 1 2 3 4 5 6 7) names=(a b c d)
    local -A refl=([a]=0 [b]=1 [c]=2 [d]=3)
    while ((n<15000)); do
        reflector=${names[n%4]}
        p=${refl[$reflector]}
        s=${EPOCHREALTIME/.}
        ((x=(s%20000)+d[p], sum+=x, d[p]=(d[p]*7+x)/8, n+=1))
        printf -v s '%s; %s; %s' "$n" "$x" "$sum"
    done
}
'''

class Probe:
    def __init__(self, path):
        self.p = subprocess.Popen([bash, '--noprofile', '--norc'],
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1,
                                  start_new_session=True)
        self.pid = self.p.pid
        self.cmd('. ' + shlex.quote(os.path.abspath(path)) + '\n' + SETUP)
        # Locate the file-offset-zero mapping of this exact binary (PIE or ET_EXEC).
        with open(f'/proc/{self.pid}/maps') as f:
            base = int(next(l for l in f if l.rstrip().endswith(bash) and l.split()[2] == '00000000').split('-')[0], 16)
        elf_type = struct.unpack('<H', open(bash, 'rb').read(18)[16:18])[0]
        self.address = syms['js'] + (base if elf_type == 3 else 0)
        self.mem = open(f'/proc/{self.pid}/mem', 'rb', buffering=0)

    def cmd(self, command):
        self.p.stdin.write(command + '\nprintf "READY\\n"\n')
        self.p.stdin.flush()
        if self.p.stdout.readline() != 'READY\n':
            raise RuntimeError(f'Bash failed: {self.p.poll()}')

    def snapshot(self):
        self.mem.seek(self.address)
        a = struct.unpack('=q12i', self.mem.read(56))
        d = dict(zip('childmax living reaped injobs forked totreaped slots last first njobs dead current previous'.split(), a))
        assert d['slots'] >= d['njobs'] >= d['dead'] >= 0, d
        assert d['forked'] - d['totreaped'] == d['living'], d
        with open(f'/proc/{self.pid}/status') as f:
            d.update({l.split(':')[0]: int(l.split()[1]) for l in f
                      if l.startswith(('VmRSS:', 'VmData:', 'VmSize:'))})
        return d

    def cpu(self):
        with open(f'/proc/{self.pid}/stat') as f:
            a = f.read().rsplit(')', 1)[1].split()
        return (int(a[11]) + int(a[12])) / os.sysconf('SC_CLK_TCK')

    def measure(self, events):
        d = self.snapshot()
        for fn in ('empty', 'work'):
            runs = []
            for _ in range(3):
                a = self.cpu()
                self.cmd(fn)
                runs.append(round(self.cpu() - a, 3))
            d[fn] = statistics.median(runs)
        print(events, d, flush=True)
        return d

    def close(self):
        self.mem.close()
        if self.p.poll() is None:
            self.p.stdin.write('exit\n')
            self.p.stdin.flush()
            self.p.wait(timeout=5)

print(subprocess.check_output([bash, '--version'], text=True).splitlines()[0], flush=True)
for path in sys.argv[1:]:
    print(path, flush=True)
    p = Probe(path)
    try:
        p.measure(0)
        events = 0
        for n in (250, 750, 2000):
            p.cmd(f'cycle {n}')
            events += n
            p.measure(events)
    finally:
        p.close()
