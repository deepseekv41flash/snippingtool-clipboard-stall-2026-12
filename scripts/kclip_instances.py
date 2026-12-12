"""Re-derive per-instance clipboard write/read counts from Kernel-Clipboard/Operational.

Input: CSV (TimeCreated,Id,Message) exported by PowerShell.
Goal: independently check the claims
  * how many SnippingTool process instances exist in the retention window
  * how many of them show 2+ Id=705 (write) events for the same owner process
  * what the owner-self read -> external read sequence delta normally is
"""
import csv
import datetime
import re
import sys

M705 = re.compile(r"(\d+)\s*\((.*?)\)[、,]\s*线程\s*(\d+)")
M706 = re.compile(r"(\d+)\s*\((.*?)\)[、,]\s*线程\s*(\d+).*?所有者进程\s*(\d+).*?剪贴板序列\s*(\d+)")
TIME = re.compile(r"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})\.(\d+)")


def parse_ts(s):
    m = re.match(r"(\d{4})[-/](\d{2})[-/](\d{2})[\sT](\d{2}):(\d{2}):(\d{2})\.?(\d*)", s.strip())
    if not m:
        return None
    y, mo, d, h, mi, sec, frac = m.groups()
    frac = (frac + "000000")[:6]
    return datetime.datetime(int(y), int(mo), int(d), int(h), int(mi), int(sec), int(frac))


def strip_marks(s):
    # the event text embeds U+200E between date fields
    return "".join(ch for ch in s if ch not in "\u200e\u200f\u202a\u202b\u202c\u202d\u202e")


def main(path):
    inst = {}
    total = 0
    with open(path, encoding="utf-8-sig") as f:
        for row in csv.DictReader(f):
            total += 1
            msg = " ".join(strip_marks(row.get("Message") or "").split())
            t = parse_ts(row.get("TimeCreated") or "")
            try:
                eid = int(row.get("Id"))
            except (TypeError, ValueError):
                continue
            if t is None or "SnippingTool" not in msg:
                continue
            if eid == 705:
                m = M705.search(msg)
                if not m:
                    continue
                owner, name, tid = int(m.group(1)), m.group(2), int(m.group(3))
            elif eid == 706:
                m = M706.search(msg)
                if not m:
                    continue
                caller, cname, tid, owner, seq = (
                    int(m.group(1)), m.group(2), int(m.group(3)), int(m.group(4)), int(m.group(5)))
                if "SnippingTool" not in cname and "SnippingTool" not in msg:
                    pass
            else:
                continue
            ct = TIME.search(msg)
            ct = ct.group(0) if ct else ""
            key = (owner, ct)
            inst.setdefault(key, {"w705": [], "r706": []})
            if eid == 705:
                inst[key]["w705"].append((t, tid))
            else:
                inst[key]["r706"].append((t, tid, caller, seq))

    for d in inst.values():
        d["w705"].sort(key=lambda x: x[0])
        d["r706"].sort(key=lambda x: x[0])

    print("events in CSV:", total)
    print("SnippingTool instances (owner pid + creation time):", len(inst))

    multi = []
    deltas = []
    for key, d in inst.items():
        if len(d["w705"]) >= 2:
            multi.append((key, d))
        # normal pattern: first 705, then owner self-read, then first external read
        if len(d["w705"]) == 1:
            owner = key[0]
            w = d["w705"][0][0]
            self_read = [r for r in d["r706"] if r[2] == owner and r[0] >= w]
            ext = [r for r in d["r706"] if r[2] != owner and r[0] >= w]
            if self_read and ext:
                deltas.append(ext[0][3] - self_read[0][3])

    print("instances with >=2 write(705) events:", len(multi))
    for key, d in multi:
        owner, ct = key
        ws = d["w705"]
        self_reads = [r for r in d["r706"] if r[2] == owner]
        print("  pid=%d created=%s  writes=%d" % (owner, ct, len(ws)))
        for i, (t, tid) in enumerate(ws):
            print("     705 #%d at %s tid=%d" % (i + 1, t.time(), tid))
            nxt = next((r for r in self_reads if r[0] >= t), None)
            if nxt:
                print("        self-read %s seq=%d" % (nxt[0].time(), nxt[3]))
        if len(ws) >= 2:
            print("     gap between writes: %.3f s" % (ws[1][0] - ws[0][0]).total_seconds())

    if deltas:
        import collections
        c = collections.Counter(deltas)
        print("normal instances: external-read minus owner-self-read sequence delta histogram:")
        for k, v in sorted(c.items()):
            print("   delta %+d : %d" % (k, v))


if __name__ == "__main__":
    main(sys.argv[1])
