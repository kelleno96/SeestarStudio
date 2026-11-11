#!/usr/bin/env python3
"""Download public star / deep-sky catalogues once and pack them for Seestar Studio.

Sources (credited in the app's About box):
  * Tycho-2 (Høg et al. 2000), CDS I/259 — positions, BT/VT magnitudes
  * OpenNGC (Mattia Verga, CC-BY-SA-4.0) — NGC/IC/Messier objects
  * d3-celestial (Olaf Frohn, BSD-3) — constellation lines & names, star names
"""
import gzip, json, os, struct, sys, urllib.request
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
CACHE = os.path.join(HERE, ".cache")
OUT = os.path.join(HERE, "..", "Packages", "StudioCore", "Sources", "StudioCore", "Resources")
os.makedirs(CACHE, exist_ok=True)

def fetch(url, name):
    p = os.path.join(CACHE, name)
    if not os.path.exists(p):
        print("downloading", url, flush=True)
        urllib.request.urlretrieve(url, p + ".tmp")
        os.rename(p + ".tmp", p)
    return p

def f(s):
    s = s.strip()
    return float(s) if s else None

def tycho():
    rows = []
    YEARS = 2026.9 - 2000.0
    for i in range(20):
        p = fetch(f"https://vizier.cfa.harvard.edu/ftp/cats/I/259/tyc2.dat.{i:02d}.gz", f"tyc2.dat.{i:02d}.gz")
        with gzip.open(p, "rt", encoding="ascii", errors="replace") as fh:
            for line in fh:
                c = line.split("|")
                ra, de = f(c[2]), f(c[3])
                pmra, pmde = f(c[4]) or 0.0, f(c[5]) or 0.0
                if ra is None:
                    ra, de = f(c[24]), f(c[25]); pmra = pmde = 0.0
                if ra is None: continue
                bt, vt = f(c[17]), f(c[19])
                if vt is None and bt is None: continue
                hip = c[23].strip()[:6].strip()
                hip = int(hip) if hip.isdigit() else 0
                cosd = max(1e-6, np.cos(np.radians(de)))
                ra = (ra + pmra * YEARS / 3.6e6 / cosd) % 360
                de = de + pmde * YEARS / 3.6e6
                rows.append((ra, de, vt if vt is not None else bt, bt if bt is not None else vt, hip))
    p = fetch("https://vizier.cfa.harvard.edu/ftp/cats/I/259/suppl_1.dat.gz", "suppl_1.dat.gz")
    with gzip.open(p, "rt", encoding="ascii", errors="replace") as fh:
        for line in fh:
            c = line.split("|")
            try:
                ra, de = float(c[2]), float(c[3])
            except ValueError:
                continue
            bt, vt = f(c[11]), f(c[13])
            if vt is None and bt is None: continue
            hip = c[14].strip() if len(c) > 14 else ""
            hip = c[-1].strip()[:6].strip()
            hip = int(hip) if hip.isdigit() else 0
            rows.append((ra, de, vt if vt is not None else bt, bt if bt is not None else vt, hip))
    a = np.array(rows, dtype=np.float64)
    order = np.argsort(a[:, 1])
    a = a[order]
    print("tycho stars:", len(a))
    with open(os.path.join(OUT, "tycho2.bin"), "wb") as out:
        out.write(b"TYC2")
        out.write(struct.pack("<I", len(a)))
        rec = np.zeros(len(a), dtype=[("ra", "<f4"), ("dec", "<f4"), ("vt", "<i2"), ("bt", "<i2"), ("hip", "<i4")])
        rec["ra"], rec["dec"] = a[:, 0], a[:, 1]
        rec["vt"] = np.round(a[:, 2] * 1000).astype(np.int16)
        rec["bt"] = np.round(a[:, 3] * 1000).astype(np.int16)
        rec["hip"] = a[:, 4].astype(np.int32)
        out.write(rec.tobytes())

def sexa(s, hours):
    s = s.strip()
    if not s: return None
    sign = -1 if s.startswith("-") else 1
    s = s.lstrip("+-")
    h, m, sec = (float(x) for x in s.split(":"))
    v = h + m / 60 + sec / 3600
    return sign * v * (15 if hours else 1)

def openngc():
    objs = []
    for fn, url in [("NGC.csv", "https://raw.githubusercontent.com/mattiaverga/OpenNGC/master/database_files/NGC.csv"),
                    ("addendum.csv", "https://raw.githubusercontent.com/mattiaverga/OpenNGC/master/database_files/addendum.csv")]:
        p = fetch(url, fn)
        with open(p, encoding="utf-8") as fh:
            header = fh.readline().strip().split(";")
            idx = {h: i for i, h in enumerate(header)}
            for line in fh:
                c = line.rstrip("\n").split(";")
                typ = c[idx["Type"]]
                if typ in ("Dup", "NonEx", "*", "**", "Other"): continue
                ra, de = sexa(c[idx["RA"]], True), sexa(c[idx["Dec"]], False)
                if ra is None or de is None: continue
                def num(k):
                    try: return float(c[idx[k]])
                    except (ValueError, KeyError): return None
                mag = num("V-Mag") or num("B-Mag")
                m = c[idx["M"]].strip() if "M" in idx else ""
                common = c[idx["Common names"]].split(",")[0].strip() if "Common names" in idx else ""
                name = c[idx["Name"]]
                if name.startswith("NGC") or name.startswith("IC"):
                    name = name.replace("NGC0", "NGC").replace("NGC0", "NGC").replace("NGC0", "NGC")
                    name = name.replace("IC0", "IC").replace("IC0", "IC").replace("IC0", "IC")
                    name = name.replace("NGC", "NGC ").replace("IC", "IC ")
                objs.append({"n": name, "t": typ, "ra": round(ra, 5), "de": round(de, 5),
                             "a": num("MajAx"), "b": num("MinAx"), "pa": num("PosAng"), "m": mag,
                             "M": int(m) if m.isdigit() else None, "c": common or None})
    print("deep-sky objects:", len(objs))
    with open(os.path.join(OUT, "deepsky.json"), "w") as out:
        json.dump(objs, out, separators=(",", ":"))

def d3():
    base = "https://raw.githubusercontent.com/ofrohn/d3-celestial/master/data/"
    for fn in ["constellations.lines.json", "constellations.json", "starnames.json"]:
        p = fetch(base + fn, fn)
        data = json.load(open(p, encoding="utf-8"))
        if fn == "starnames.json":
            data = {k: v.get("name", "") for k, v in data.items() if v.get("name")}
        if fn == "constellations.json":
            data = [{"id": f_["id"], "name": f_["properties"].get("en") or f_["properties"].get("name"),
                     "c": f_["geometry"]["coordinates"]} for f_ in data["features"]]
        if fn == "constellations.lines.json":
            data = [{"id": f_["id"], "l": f_["geometry"]["coordinates"]} for f_ in data["features"]]
        with open(os.path.join(OUT, fn.replace(".json", ".min.json")), "w") as out:
            json.dump(data, out, separators=(",", ":"))

if __name__ == "__main__":
    which = sys.argv[1:] or ["d3", "openngc", "tycho"]
    if "d3" in which: d3()
    if "openngc" in which: openngc()
    if "tycho" in which: tycho()
    print("done")
