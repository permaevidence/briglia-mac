#!/usr/bin/env python3
"""Read-only process checks for the tester run ("Briglia Test" managing ~/.local/briglia-tester).

    tester_tools.py bree-snap <out.json>          Bree's process list: its daemon(s) and their long-lived descendants
    tester_tools.py bree-compare <a.json> <b.json>  exit 1 when anything in a is gone or changed in b
    tester_tools.py target <pid>                   exit 0 only when <pid> is the hosted test assistant (prints why not)
    tester_tools.py path-proof <pid>               day 0: the hosted assistant's start environment, read from the kernel
                                                   (KERN_PROCARGS2, as the starter's sweep reads it): no ~/.local/bin and no
                                                   folder with an executable briglia on its PATH, the tester's XDG roots, and
                                                   `command -v briglia` in a scratch shell given exactly that environment

Bree's daemon is any process whose program is ~/.local/bin/briglia (not started by another such process); its pid and
start time are compared (a restart of Bree is a change). Its descendants that had run for at least
ten minutes when the snapshot was taken are part of the list (its MCP servers, its browser); younger ones are
Bree's ordinary short work and are left out, because they come and go by themselves. Nothing is signalled here.
"""
import ctypes, json, os, subprocess, sys, time

HOME = os.path.expanduser("~")
BREE = os.path.join(HOME, ".local/bin/briglia")
TROOT = os.path.join(HOME, ".local/briglia-tester")
TBIN = os.path.join(TROOT, "bin/briglia-tester")
TDATA = os.path.join(TROOT, "data")
LONG = 600


def table():
    out = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,etime=,lstart=,args="], capture_output=True, text=True, check=True).stdout
    procs = {}
    for line in out.splitlines():
        parts = line.split(None, 8)
        if len(parts) < 9:
            continue
        pid, ppid, etime = int(parts[0]), int(parts[1]), parts[2]
        lstart = " ".join(parts[3:8])
        procs[pid] = {"pid": pid, "ppid": ppid, "age": age(etime), "start": lstart, "args": parts[8]}
    return procs


def age(etime):
    days, rest = (etime.split("-", 1) + [""])[:2] if "-" in etime else ("0", etime)
    nums = [int(x) for x in rest.split(":")]
    while len(nums) < 3:
        nums.insert(0, 0)
    return int(days) * 86400 + nums[0] * 3600 + nums[1] * 60 + nums[2]


_libproc = ctypes.CDLL("/usr/lib/libproc.dylib")


def program(pid):
    """The process's executable, as the kernel knows it (argv[0] can be a bare name)."""
    buf = ctypes.create_string_buffer(4096)
    return buf.value.decode() if _libproc.proc_pidpath(int(pid), buf, 4096) > 0 else None


def bree_snapshot():
    procs = table()
    # Bree's daemon(s): its executable, started by something that is not itself Bree (its own helpers run the same
    # executable as trampolines; those are descendants, under the ten-minute rule).
    daemons = [p for p in procs.values() if program(p["pid"]) == BREE and program(p["ppid"]) != BREE]
    keep = {p["pid"]: p for p in daemons}
    children = {}
    for p in procs.values():
        children.setdefault(p["ppid"], []).append(p)
    todo = [p["pid"] for p in daemons]
    while todo:
        for c in children.get(todo.pop(), []):
            if c["pid"] not in keep and c["age"] >= LONG:
                keep[c["pid"]] = c
            if c["pid"] not in keep:
                continue
            todo.append(c["pid"])
    return {"taken": time.strftime("%Y-%m-%d %H:%M:%S"), "daemons": sorted(p["pid"] for p in daemons),
            "daemon_starts": {str(p["pid"]): p["start"] for p in daemons},
            "processes": {str(k): {"start": v["start"], "args": v["args"][:200]} for k, v in sorted(keep.items())}}


def target(pid):
    """The hosted test assistant: its program, its data root in the environment it was started with, its own launch record."""
    why = []
    prog = program(pid)
    if prog != TBIN:
        why.append(f"program is {prog!r}, not the test assistant's")
    args = subprocess.run(["/bin/ps", "-o", "args=", "-p", str(pid)], capture_output=True, text=True).stdout.split()
    if args[:2] != [TBIN, "daemon"]:
        why.append(f"command line is {' '.join(args[:3])!r}, not the test assistant's daemon")
    env = subprocess.run(["/bin/ps", "eww", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
    if f"XDG_DATA_HOME={TDATA}" not in env.split():
        why.append("its environment does not name the test assistant's data root")
    if "BRIGLIA_HOST=mac-app/1" not in env.split():
        why.append("it is not a launch of the app's starter")
    try:
        launch = json.load(open(os.path.join(TROOT, "support/host/launch.json")))
        if launch.get("process", {}).get("pid") != pid or launch.get("phase") != "running":
            why.append("the starter's launch record does not name it as running")
    except Exception as e:
        why.append(f"the starter's launch record cannot be read ({type(e).__name__})")
    return why


def started_with(pid):
    """The arguments and environment a process started with, from the kernel (the same parsing as Proc.startedWith)."""
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    mib = (ctypes.c_int * 3)(1, 49, int(pid))                     # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(0)
    if libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) != 0 or size.value <= 4:
        return None
    buf = ctypes.create_string_buffer(size.value)
    if libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) != 0 or size.value <= 4:
        return None
    data = buf.raw[:size.value]
    argc = int.from_bytes(data[:4], "little", signed=True)
    pos = 4

    def nxt():
        nonlocal pos
        if pos >= len(data):
            return None
        end = data.find(b"\0", pos)
        end = len(data) if end < 0 else end
        s = data[pos:end].decode("utf-8", "replace")
        pos = end + 1
        return s
    if nxt() is None:                                              # the executable path
        return None
    while pos < len(data) and data[pos] == 0:                      # padding
        pos += 1
    args = []
    for _ in range(max(0, argc)):
        a = nxt()
        if a is None:
            return None
        args.append(a)
    env = {}
    while True:
        e = nxt()
        if not e:
            break
        if "=" in e:
            k, v = e.split("=", 1)
            env[k] = v
    return args, env


def provides_briglia(folder):
    """What a shell would find for a bare `briglia` there: a file (also through a link) it may execute."""
    f = os.path.join(folder, "briglia")
    return os.path.isfile(f) and os.access(f, os.X_OK)


def path_proof(pid):
    """(passed, evidence lines). Nothing is signalled or written; the scratch shell runs one `command -v`."""
    why = target(pid)
    if why:
        return False, ["NOT the target: " + "; ".join(why)]
    got = started_with(pid)
    if not got or not got[1]:
        return False, ["its start environment cannot be read"]
    return judge(got[1])


def judge(env):
    lines, bad = [], []
    want = {"XDG_CONFIG_HOME": os.path.join(TROOT, "config"), "XDG_DATA_HOME": os.path.join(TROOT, "data")}
    for k, v in want.items():
        lines.append(f"{k}={env.get(k)!r}")
        if env.get(k) != v:
            bad.append(f"{k} is {env.get(k)!r}, not {v!r}")
    path = env.get("PATH")
    lines.append(f"PATH={path!r}")
    if not path:
        bad.append("no PATH")
    local_bin = os.path.realpath(os.path.join(HOME, ".local/bin"))
    for entry in (path or "").split(":"):
        if not entry.startswith("/"):
            bad.append(f"a relative or empty PATH entry {entry!r}")
            continue
        if os.path.normpath(entry) == os.path.join(HOME, ".local/bin") or os.path.realpath(entry) == local_bin:
            bad.append(f"~/.local/bin is on the PATH ({entry})")
        if provides_briglia(entry):
            bad.append(f"{entry} holds an executable briglia")
    # A scratch shell given exactly that environment, in an empty folder: what a bare `briglia` would run.
    if "ENV" in env or "BASH_ENV" in env:
        bad.append("the environment names a shell start-up file (ENV/BASH_ENV): the scratch shell was not run")
    else:
        import tempfile
        with tempfile.TemporaryDirectory(prefix="pathproof-") as scratch:
            r = subprocess.run(["/bin/sh", "-c", "command -v briglia"], env=env, cwd=scratch, capture_output=True, text=True, timeout=10)
        found = r.stdout.strip()
        lines.append(f"command -v briglia: exit {r.returncode}, {found or 'nothing found'}")
        if found and os.path.dirname(found) != os.path.join(TROOT, "bin"):
            bad.append(f"a bare briglia runs {found}")
    lines += [f"FAIL: {b}" for b in bad]
    return not bad, lines


def selftest():
    """The proof's own checks, on made-up environments and on a child started with a known environment."""
    import tempfile
    fails = []
    good = {"PATH": os.path.join(TROOT, "bin") + ":/usr/bin:/bin", "XDG_CONFIG_HOME": os.path.join(TROOT, "config"),
            "XDG_DATA_HOME": os.path.join(TROOT, "data")}
    ok, lines = judge(dict(good))
    if not ok:
        fails.append("a good environment failed: " + " | ".join(lines))
    with tempfile.TemporaryDirectory(prefix="pathproof-self-") as d:
        b = os.path.join(d, "briglia")
        open(b, "w").write("#!/bin/sh\nexit 0\n")
        os.chmod(b, 0o755)
        cases = {
            "the real install's folder": dict(good, PATH=os.path.join(HOME, ".local/bin") + ":/usr/bin"),
            "the same folder written with a trailing slash": dict(good, PATH=os.path.join(HOME, ".local/bin") + "/:/usr/bin"),
            "another folder with an executable briglia": dict(good, PATH=d + ":/usr/bin"),
            "a relative entry": dict(good, PATH="bin:/usr/bin"),
            "an empty entry": dict(good, PATH="/usr/bin::/bin"),
            "the real install's data root": dict(good, XDG_DATA_HOME=os.path.join(HOME, ".local/share")),
            "no config root": {k: v for k, v in good.items() if k != "XDG_CONFIG_HOME"},
            "a shell start-up file": dict(good, ENV=os.path.join(d, "rc")),
        }
        for name, env in cases.items():
            if judge(env)[0]:
                fails.append(f"passed although: {name}")
        # The kernel reader, on a child of this process started with a known environment (not an Apple program,
        # whose environment the kernel hides).
        known = {"PATH": d + ":/usr/bin", "XDG_DATA_HOME": "/q/data", "ODD": "a b=c"}
        child = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(30)"], env=known)
        try:
            for _ in range(50):
                got = started_with(child.pid)
                if got and got[1].get("XDG_DATA_HOME") == "/q/data":
                    break
                time.sleep(0.1)
            if not got or got[1] != known:
                fails.append(f"the kernel reader read {got and got[1]!r}, not {known!r}")
        finally:
            child.kill()
            child.wait()
    print("\n".join(fails) if fails else f"path-proof selftest: {len(cases) + 2} checks passed")
    return 1 if fails else 0


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "bree-snap":
        snap = bree_snapshot()
        json.dump(snap, open(sys.argv[2], "w"), indent=1, sort_keys=True)
        print(f"bree: {len(snap['daemons'])} daemon(s), {len(snap['processes'])} processes in the list")
        return 0 if snap["daemons"] else 1
    if cmd == "bree-compare":
        a, b = (json.load(open(f)) for f in sys.argv[2:4])
        changed = [(k, v) for k, v in a["processes"].items() if b["processes"].get(k, {}).get("start") != v["start"]]
        if a["daemons"] != b["daemons"] or a.get("daemon_starts") != b.get("daemon_starts") or changed:
            print("CHANGED: Bree's daemons", a.get("daemon_starts"), "→", b.get("daemon_starts"))
            for k, v in changed:
                print(f"  gone or replaced: pid {k} started {v['start']}: {v['args']}")
            return 1
        print(f"unchanged: {len(a['processes'])} processes of Bree, the same pids and start times")
        return 0
    if cmd == "target":
        why = target(int(sys.argv[2]))
        print("the hosted test assistant" if not why else "NOT the target: " + "; ".join(why))
        return 0 if not why else 1
    if cmd == "path-proof-selftest":
        return selftest()
    if cmd == "path-proof":
        ok, lines = path_proof(int(sys.argv[2]))
        print("\n".join(lines))
        print("PATH PROOF: " + ("PASS" if ok else "FAIL"))
        return 0 if ok else 1
    print(__doc__)
    return 64


if __name__ == "__main__":
    sys.exit(main())
