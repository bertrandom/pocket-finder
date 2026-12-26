#!/usr/bin/env python3
"""Fuzzes FatCore on throwaway disk images. Never touches a physical disk.

usage: fuzz.py SEED [SECONDS]      (build first: swift build -c release --product fattool)

Random operations are checked against an in-memory model; Apple's fsck_msdos checks the
volume after every batch, simulated cable pulls included, and at the end macOS's own FAT
driver must read back exactly what the model expects."""
import json, os, random, re, shutil, subprocess, sys, tempfile, time, unicodedata

seed = int(sys.argv[1]); budget = float(sys.argv[2]) if len(sys.argv) > 2 else 40
rnd = random.Random(seed)
tool = os.path.join(os.path.dirname(__file__), "../.build/release/fattool")
size, spc = [("40m", 1), ("300m", 8), ("2200m", 64), ("5g", 128)][seed % 4]
tmp = tempfile.mkdtemp(prefix="fatfuzz")
stats = dict(ops=0, pulls=0, fsck=0, full=0, cancelled=0)

def sh(*a, ok=True):
    p = subprocess.run(a, capture_output=True, text=True, errors="replace")
    if ok and p.returncode: raise SystemExit(f"{a}: {p.stdout}{p.stderr}")
    return p

class Tool:
    def __init__(self):
        Tool.latest = self
        self.p = subprocess.Popen([tool, raw], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    def __call__(self, op, **k):
        self.p.stdin.write(json.dumps(dict(op=op, **k)) + "\n"); self.p.stdin.flush()
        line = self.p.stdout.readline()
        assert line.startswith("{"), f"tool died on {op} {k}: {line!r}"
        return json.loads(line)
    def close(self):
        self.p.stdin.close(); assert self.p.wait() == 0

def key(n): return unicodedata.normalize("NFC", n).upper()
def fresh():
    stem = rnd.choice(["Game (USA) [!]", "Pokémon [b1]", "SAVE", "readme", "日本語ゲーム", "emoji 🎮", ".hidden", "a.b.c",
                       "x" * rnd.randint(1, 240), "Same long prefix here", "CORE~1", "Ünï"])
    return f"{stem}{rnd.choice(['', ' ', '-'])}{rnd.randint(0, 60)}{rnd.choice(['', '.gb', '.GBA', '.sav', '.json'])}"

# Model: folders are {KEY: (name, dict | bytes)}
def folders(t, path=()):
    yield list(path), t
    for n, v in t.values():
        if isinstance(v, dict): yield from folders(v, path + (n,))

def verify(t, model, path=()):
    got = {e["name"]: e for e in t("ls", dir=list(path))["entries"]}
    want = {n: v for n, v in model.values()}
    assert set(got) == set(want), f"{path}: extra {set(got)-set(want)} missing {set(want)-set(got)}"
    for n, v in want.items():
        assert got[n]["dir"] == isinstance(v, dict), n
        if isinstance(v, dict): verify(t, v, path + (n,))
        else:
            r = t("get", dir=list(path), name=n, dst=tmp + "/out"); assert not r, r
            assert open(tmp + "/out", "rb").read() == v, f"contents differ: {path} {n}"

def complaints(out):
    return [l for l in out.splitlines() if l.strip() and not re.match(r"\*\* |\d+ files|Warning: \d+ files", l)]

def fsck(pulled=None):
    """`pulled` names the operation a simulated cable pull interrupted, if any."""
    stats["fsck"] += 1
    p = sh("/sbin/fsck_msdos", "-n", raw, ok=False); out = p.stdout + p.stderr
    if not pulled:
        assert p.returncode == 0 and not complaints(out), out
        return
    # Acceptable: unreferenced space, stale counters, leftover long-name slots, the dirty flag.
    ok = r"orphan|lost cluster|fsinfo|next free|FATs? differ|dirty|reclaim|mark(ing)? file system clean|warning: $|fix(ed)?\b|found \d+|invalid long filename|remove|marked \d+ clusters as free|file system was modified"
    if pulled not in ("rm", "nothing"): ok += "|entries after end of directory|truncate\\?|extend\\?"   # invisible slots
    if pulled in ("mv", "case"): ok += "|cross-linked|truncate|should at most be"   # both names present
    # With -n, fsck gives up at a leftover name slot because it can't write; repair() checks the rest.
    def check(text, extra=""):
        bad = [l for l in complaints(text) if not re.search(ok + extra, l, re.I)]
        assert not bad, f"after interrupted {pulled}: {text}"
    check(out, "|unable to write directory \\(bad file")
    return check

def repair(check):
    for _ in range(2):
        p = sh("/sbin/fsck_msdos", "-y", raw, ok=False); check(p.stdout + p.stderr)
    fsck()

def step(t, model, pull):
    """Applies one random operation. Returns alternatives the card may hold if it was cut short."""
    path, d = rnd.choice(list(folders(model)))
    op = rnd.choices(["put", "replace", "mkdir", "rm", "mv", "case"], [10, 5, 2, 4, 3, 1])[0]
    names = [n for n, _ in d.values()]; files = [n for n, v in d.values() if not isinstance(v, dict)]
    apply = None
    if op == "put" or (op == "replace" and files):
        n = rnd.choice(files) if op == "replace" else fresh()
        old = d.get(key(n))
        if old and isinstance(old[1], dict): return
        data = rnd.randbytes(rnd.choice([0, 1, 511, 512, 513, rnd.randint(0, 9000), rnd.randint(0, 700_000), rnd.randint(0, 3_000_000)]))
        open(tmp + "/in", "wb").write(data)
        k = dict(dir=path, name=n, src=tmp + "/in")
        if not pull and data and rnd.random() < .1:
            r = t("put", cancelAt=rnd.randrange(len(data)), **k); assert not r or "error" in r
            if r: stats["cancelled"] += 1; return
        else: r = t("put", **k)
        apply = lambda: d.__setitem__(key(n), (old[0] if old else n, data))
    elif op == "mkdir":
        n = fresh()
        if key(n) in d: return
        r = t("mkdir", dir=path, name=n); apply = lambda: d.__setitem__(key(n), (n, {}))
    elif op == "rm" and names:
        n = rnd.choice(names)
        if isinstance(d[key(n)][1], dict) and rnd.random() < .6: return
        r = t("rm", dir=path, name=n); apply = lambda: d.pop(key(n))
    elif op in ("mv", "case") and names:
        n = rnd.choice(names); to = fresh() if op == "mv" else n.swapcase()
        if key(to) in d and key(to) != key(n) or len(to.swapcase()) != len(n) and op == "case" or "ß" in to: return
        r = t("mv", dir=path, name=n, to=to)
        def apply():
            v = d.pop(key(n))[1]; d[key(to)] = (to, v)
    else: return
    stats["ops"] += 1
    if "error" in r:
        if "space" in r["error"]:
            stats["full"] += 1
            for p2, d2 in list(folders(model))[:1]:   # make room and carry on
                for n2 in [n for n, _ in list(d2.values())[:len(d2)//2 + 1]]:
                    x = t("rm", dir=p2, name=n2); assert not x or pull, x
                    if x: return
                    d2.pop(key(n2))
            return
        assert pull, r
        return ("cut", op, path, n, locals().get("to"), apply)
    apply()

dev = None
try:
    sh("hdiutil", "create", "-size", size, "-layout", "NONE", "-type", "UDIF", "-fs", "MS-DOS FAT32", tmp + "/i.dmg")
    dev = sh("hdiutil", "attach", "-nomount", tmp + "/i.dmg").stdout.split()[0]; raw = dev.replace("/dev/disk", "/dev/rdisk")
    info = sh("diskutil", "info", dev).stdout
    assert "Disk Image" in info, "refusing: not a disk image"
    sh("/sbin/newfs_msdos", "-F", "32", "-c", str(spc), "-v", "FUZZ", raw)
    model, end = {}, time.time() + budget
    while time.time() < end:
        t = Tool()
        for _ in range(rnd.randint(5, 60)): step(t, model, False)
        if rnd.random() < .3: verify(t, model)
        r = t("finish"); assert not r, r
        if rnd.random() < .5:
            t.close(); fsck(); t = Tool(); verify(t, model)
        # Cable pull part-way through an operation
        t("failAfter", n=rnd.randint(0, 14)); cut = None
        for _ in range(12):
            cut = step(t, model, True)
            if cut: break
        t.close(); stats["pulls"] += 1
        check = fsck(pulled=cut[1] if cut else "nothing")
        if cut:   # the card must hold exactly the old state or exactly the new one, before any repair
            _, op, path, n, to, apply = cut
            t = Tool(); d = model
            for part in path: d = d[key(part)][1]
            r = t("ls", dir=path); assert "entries" in r, (op, path, n, r)
            have = [e["name"] for e in r["entries"]]
            if op == "case" or op == "mv" and n in have and to in have:
                stats["bothnames"] = stats.get("bothnames", 0) + (op == "mv")
                if op == "mv":
                    v = d[key(n)][1]; d[key(to)] = (to, v)
                    verify(t, model)
                model = None   # repair picks a name; start over
            else:
                try: verify(t, model)
                except AssertionError: apply(); verify(t, model)
            t.close()
        if model is None:
            sh("/sbin/newfs_msdos", "-F", "32", "-c", str(spc), "-v", "FUZZ", raw); model = {}
        else:
            repair(check); t = Tool(); verify(t, model); t.close()
    fsck()
    mnt = tmp + "/mnt"; os.mkdir(mnt)
    sh("diskutil", "mount", "readOnly", "nobrowse", "-mountPoint", mnt, dev)
    def native(p, m):
        got = {unicodedata.normalize("NFC", x) for x in os.listdir(p)} - {".fseventsd", ".Spotlight-V100", ".Trashes"}
        assert got == {n for n, _ in m.values()}, (p, got ^ {n for n, _ in m.values()})
        for n, v in m.values():
            q = os.path.join(p, n)
            if isinstance(v, dict): native(q, v)
            else: assert open(q, "rb").read() == v, q
    native(mnt, model)
    sh("diskutil", "unmount", dev)
    print(f"seed {seed} ({size}, {spc} sectors/cluster): OK {stats}, {sum(1 for _ in folders(model))} folders at end")
finally:
    if hasattr(Tool, "latest"): Tool.latest.p.kill(); Tool.latest.p.wait()   # it would keep the image busy
    if dev: sh("hdiutil", "detach", "-force", dev, ok=False)
    shutil.rmtree(tmp, ignore_errors=True)
