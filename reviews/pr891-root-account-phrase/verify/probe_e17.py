"""Supplementary E17 probe (task_b6f9 verification): runs the frozen edge.py's own E17 steps (L247-254) with
edge.py's listing()/run()/phrase_cmd() and prints BOTH snapshots (listing + st_mtime_ns + full sha256) before and
after verify-phrase. Usage: probe_e17.py BINARY VECTORS_JSON"""
import hashlib, json, os, sys, tempfile
sys.path.insert(0, "/b")
import edge  # frozen edge.py at the pin; main() is not run on import

edge.BIN = sys.argv[1]
v0 = json.load(open(sys.argv[2], encoding="utf-8"))["cases"][0]
os.umask(0o022)
print("binary sha256=%s" % edge.sha(open(edge.BIN, "rb").read()))
d = tempfile.mkdtemp(prefix="e-")
open(os.path.join(d, "w"), "w").write(v0["phrase"])          # = edge.py L248
w = os.path.join(d, "w")
def snap(tag):
    st = os.stat(w)
    print("%s listing=%r w_mtime_ns=%d w_size=%d w_sha256=%s" % (
        tag, edge.listing(d), st.st_mtime_ns, st.st_size, hashlib.sha256(open(w, "rb").read()).hexdigest()))
    return edge.listing(d), st.st_mtime_ns
before = snap("BEFORE")
rc, out, err = edge.run(d, edge.phrase_cmd("verify-phrase", "w", [v0["address"]]))   # = edge.py L251
print("VERIFY rc=%d stdout=%r stderr=%r expected_address=%r" % (rc, out.strip(), err.strip(), v0["address"]))
after = snap("AFTER ")
same = before == after
print("COMPARE listing_equal=%s mtime_equal=%s -> %s" % (before[0] == after[0], before[1] == after[1],
      "ok (nothing written)" if same and rc == 0 and out.strip() == v0["address"] else "FAIL"))
sys.exit(0 if same and rc == 0 else 1)
