"""Plan (default) or apply (--apply) the merge of fragmented Kindle highlights.
A merge is written as the Kindle app writes its own: in `local_edit`, the first piece upserted
(action 1, dirty 1) with its end stretched over the group, every other piece deleted (action 3, dirty 0).
--apply refuses to run while Kindle is open or its queue is not empty, and backs the database up first."""
import sqlite3, json, sys, os, re, time, glob, shutil, subprocess, collections, datetime
home = os.path.expanduser("~")
dbs = glob.glob(home + "/Library/Containers/com.amazon.Lassen/Data/Library/KSDK/amzn1.account.*/ksdk_annotation_v1.db")
assert len(dbs) == 1, dbs
DB = dbs[0]
notes = home + "/Library/Mobile Documents/com~apple~CloudDocs/Foolscap"
state = json.load(open(home + "/Library/Application Support/Foolscap/Highlights/state.json"))
apply = "--apply" in sys.argv
T = 40
dump = lambda j: json.dumps(j, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
ENDS = tuple('.?!”"’)…:')
def texts(path):
    out = {}
    try: lines = open(os.path.join(notes, path), encoding="utf-8").read().split("\n")
    except OSError: return out
    block = []
    for l in lines:
        m = re.match(r"> — pos (\d+)(.*)", l)
        if m: out[int(m.group(1))] = (" ¶ ".join(block), m.group(2)); block = []
        elif l.startswith("> "): block.append(l[2:])
        elif not l.startswith(">"): block = []
    return out
def joins(a, b, tx):
    """Whether piece b continues piece a: touching, made in the same second, or broken mid-sentence."""
    gap = b["s"] - a["e"]
    if gap <= 2: return True
    if gap > T: return False
    if abs(b["created"] - a["created"]) < 2000: return True
    # A piece with a typed note is often a word or two marked to hang the note on: never joined across missing text.
    if "*Note:*" in tx.get(a["s"], ("", ""))[0] or "*Note:*" in tx.get(b["s"], ("", ""))[0]: return False
    p = tx.get(a["s"], ("", ""))[0].rstrip(); n = tx.get(b["s"], ("", ""))[0].lstrip("“\"‘ ")
    return bool((p and not p.endswith(ENDS)) or (n and n[0].islower()))
def plan(con):
    by = collections.defaultdict(list); skipped = collections.Counter()
    for ds, dsid, aid, payload, created in con.execute("select dataset, dataset_id, annotation_id, serialized_payload, created_time from server_view where dataset in (1, 12)"):
        j = json.loads(payload)
        by[dsid].append(dict(ds=ds, dsid=dsid, aid=aid, payload=payload, j=j, created=created,
                             s=int(j["start_position"]["shortPosition"]), e=int(j["end_position"]["shortPosition"])))
    groups = []
    for dsid, l in by.items():
        l.sort(key=lambda h: (h["s"], h["e"])); rec = state["books"].get(dsid.split("-")[0]); tx = texts(rec["path"]) if rec else {}
        cur = [l[0]]; runs = []
        for h in l[1:]:
            last = max(cur, key=lambda x: x["e"])
            if joins(last, h, tx): cur.append(h)
            else: runs.append(cur); cur = [h]
        runs.append(cur)
        for g in runs:
            if len(g) < 2: continue
            why = None
            if any(h["ds"] != 1 for h in g): why = "has an underline"
            elif any(dump(h["j"]) != h["payload"] for h in g): why = "payload does not round-trip"
            elif any(h["j"].get("type") != "HIGHLIGHT" or h["j"].get("position_type") != 0 for h in g): why = "unexpected payload type"
            elif len({h["aid"] for h in g}) != len(g): why = "duplicate ids"
            if why: skipped[why] += 1; continue
            groups.append(dict(title=rec["title"] if rec else dsid, group=g, tx=tx))
    return groups, skipped
def rows_for(g, now):
    g = sorted(g, key=lambda h: (h["s"], h["e"])); out = []
    for h in g[1:]:
        j = json.loads(h["payload"]); j["last_modified"] = now
        out.append((h["aid"], 3, h["dsid"], dump(j), 0, h["created"], now))
    h = g[0]; j = json.loads(h["payload"])
    j["created_time"] = now - 1; j["last_modified"] = now; j["end_position"]["shortPosition"] = max(x["e"] for x in g)
    meta = json.loads(j["json_metadata"]); meta.setdefault("mchl_color", "yellow"); j["json_metadata"] = json.dumps(meta, separators=(",", ":"))
    out.append((h["aid"], 1, h["dsid"], dump(j), 1, h["created"], now))
    return out
con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
groups, skipped = plan(con)
queue = con.execute("select count(*) from local_edit").fetchone()[0]
con.close()
per = collections.Counter(); pieces = 0; flagged = []; colours = 0
for g in groups:
    per[g["title"]] += 1; pieces += len(g["group"])
    for h in g["group"][1:]:
        m = g["tx"].get(h["s"], ("", ""))[1]
        if "#" in m or "♥" in m: flagged.append((g["title"], h["s"], m.strip()))
    if len({json.loads(h["j"]["json_metadata"]).get("mchl_color", "yellow") for h in g["group"]}) > 1: colours += 1
print(f"{len(groups)} groups, {pieces} highlights → {len(groups)} ({pieces - len(groups)} rows deleted), in {len(per)} books; queue now {queue}")
for t, n in per.most_common(): print(f"  {n:3}  {t}")
print("skipped:", dict(skipped) or "none"); print("groups mixing colours:", colours)
print("pieces after the first that carry tags or ♥ in Foolscap:", flagged or "none")
if not apply:
    if "--list" in sys.argv:
        for g in groups: print(g["title"][:40], [(h["s"], h["e"]) for h in g["group"]])
    sys.exit(0)
if subprocess.run(["pgrep", "-x", "Kindle"], capture_output=True).returncode == 0: sys.exit("Kindle is running: quit it first")
if queue: sys.exit("Kindle's edit queue is not empty")
bdir = home + "/Library/Application Support/Foolscap/KindleMergeBackups"; os.makedirs(bdir, exist_ok=True)
backup = f"{bdir}/ksdk_annotation_v1.{datetime.datetime.now():%Y%m%d-%H%M%S}.before-batch.db"; shutil.copy2(DB, backup)
json.dump([[dict(aid=h["aid"], dsid=h["dsid"], payload=h["payload"], created=h["created"]) for h in g["group"]] for g in groups],
          open(backup.replace(".db", ".groups.json"), "w"), ensure_ascii=False)
con = sqlite3.connect(DB, isolation_level=None)
now = int(time.time() * 1000); n = 0
con.execute("begin immediate")
for g in groups:
    for r in rows_for(g["group"], now):
        con.execute("insert into local_edit (annotation_id, action, dataset, dataset_id, serialized_payload, dirty_flag, created_time, modified_time, retry_count, expiration_timestamp, sync_behavior) values (?,?,1,?,?,?,?,?,0,'',0)", r); n += 1
con.execute("commit")
print(f"queued {n} rows; backup {backup}; integrity {con.execute('pragma integrity_check').fetchone()[0]}")
