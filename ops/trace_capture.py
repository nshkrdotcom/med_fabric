#!/usr/bin/env python3
"""Optional qualification tracing with capability evidence and sanitized output."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import time

CALL = re.compile(r"(?:\[pid\s+)?(?P<pid>\d+)(?:\])?\s+(?P<clock>\d+\.\d+)\s+(?P<call>\w+)\(.*\)\s+=\s+(?P<result>-?(?:0x[0-9a-f]+|\d+)).*<(?P<duration>[\d.]+)>$")
KINDS = {"fsync","fdatasync","link","linkat","read","pread64","write","pwrite64"}


def summarize(lines):
    totals = {name:{"count":0,"bytes":0,"seconds":0.0,"max_seconds":0.0} for name in KINDS}
    unknown = 0
    threads = set()
    for line in lines:
        match = CALL.search(line.strip())
        if not match:
            if any(name + "(" in line for name in KINDS):
                unknown += 1
            continue
        row = match.groupdict()
        if row["call"] not in totals:
            continue
        value = totals[row["call"]]
        duration = float(row["duration"])
        value["count"] += 1
        value["seconds"] += duration
        value["max_seconds"] = max(value["max_seconds"],duration)
        if row["call"] in {"read","pread64","write","pwrite64"}:
            value["bytes"] += max(0,int(row["result"],0) if row["result"].startswith("0x") else int(row["result"]))
        threads.add(int(row["pid"]))
    return {"syscalls":totals,"unparsed_events":unknown,"thread_ids":sorted(threads)}


def sanitize_argv(argv):
    safe=[]; hide=False
    for word in argv:
        safe.append("[REDACTED]" if hide else re.sub(r"(https?://)[^/@\s]+@",r"\1[REDACTED]@",word))
        hide=bool(re.fullmatch(r"--?(?:password|secret|token|credential|key)",word,re.I))
    return safe


def capability(command, output):
    executable = shutil.which(command)
    if not executable:
        return {"available":False,"reason":"tool_missing"}
    argv = [executable,"-o",str(output),"true"] if command == "strace" else \
           [executable,"sched","record","-o",str(output),"--","true"]
    result = subprocess.run(argv,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE,timeout=5)
    return {"available":result.returncode==0,"path":executable,
            "reason":None if result.returncode==0 else "privilege_or_kernel_capability",
            "diagnostic":result.stderr.decode(errors="replace")[:1000]}


def trace(output, argv, use_perf=False):
    output=Path(output);output.mkdir(mode=0o700)
    probe=capability("strace",output/"strace-probe.txt")
    perf=capability("perf",output/"perf-probe.data") if use_perf else \
        {"available":False,"reason":"not_requested"}
    clocks={"realtime_ns":time.time_ns(),"monotonic_ns":time.monotonic_ns()}
    mount=subprocess.run(["findmnt","-T",os.getcwd(),"-no","SOURCE,FSTYPE,OPTIONS"],
                         text=True,capture_output=True,timeout=5)
    actual=argv
    if probe["available"]:
        actual=[probe["path"],"-f","-qq","-ttt","-T","-s","0","-o",str(output/"syscalls.log"),
                "-e","trace="+",".join(sorted(KINDS)),
                "-e","raw=read,pread64,write,pwrite64",*actual]
    if perf["available"]:
        actual=[perf["path"],"sched","record","-o",str(output/"scheduler.data"),"--",*actual]
    started=time.monotonic()
    result=subprocess.run(actual)
    report={"schema":"medfabric.trace.v1","command":sanitize_argv(argv),"cwd":os.getcwd(),
            "exit":result.returncode,"elapsed_seconds":time.monotonic()-started,
            "clocks":clocks,"backing_mount":mount.stdout.strip(),"strace":probe,"perf":perf,
            "off_cpu_attribution":"unavailable", "clock_end":{
                "realtime_ns":time.time_ns(),"monotonic_ns":time.monotonic_ns()}}
    if perf["available"]:
        history=subprocess.run([perf["path"],"sched","timehist","-i",str(output/"scheduler.data"),
                                "--summary","--state"],text=True,capture_output=True,timeout=30)
        (output/"scheduler-timehist.txt").write_text(history.stdout)
        (output/"scheduler-diagnostics.txt").write_text(history.stderr)
        report["scheduler_analysis_exit"]=history.returncode
        report["scheduler_lost_events"]=sum(int(n) for n in re.findall(
            r"(?:lost|LOST)\s+(\d+)",history.stderr+history.stdout))
        report["off_cpu_attribution"]="perf_sched_timehist" if history.returncode==0 else "unavailable"
        report["scheduler_evidence"]="scheduler-timehist.txt"
        report["scheduler_scope"]="target process descendants and threads including BEAM dirty schedulers"
    if probe["available"]:
        report.update(summarize((output/"syscalls.log").read_text(errors="replace").splitlines()))
    (output/"trace.json").write_text(json.dumps(report,indent=2)+"\n")
    return result.returncode


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output",required=True)
    parser.add_argument("--perf",action="store_true")
    parser.add_argument("argv",nargs=argparse.REMAINDER)
    args=parser.parse_args();argv=args.argv[1:] if args.argv[:1]==["--"] else args.argv
    if not argv:parser.error("supply -- COMMAND [ARGS...]")
    return trace(args.output,argv,args.perf)

if __name__=="__main__":raise SystemExit(main())
