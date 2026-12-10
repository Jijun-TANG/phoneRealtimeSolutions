#!/usr/bin/env python3
"""apple-doc.py [-m] path...   path like 'swiftui/view/task(id:priority:_:)' (quote it: parentheses)
Reads Apple's documentation (the JSON behind developer.apple.com/documentation/<path>) and prints the
iOS version that introduced the symbol, DEPRECATED if it is, its full declaration and its overloads.
-m also lists the members of a type. A page that does not exist prints the candidates of its parent.
The pages describe the NEWEST SDK: read README.md ("Reading Apple's pages") before copying a declaration."""
import sys, os, json, subprocess, hashlib, tempfile
CACHE = os.environ.get("UICHECK_DOCS", os.path.join(tempfile.gettempdir(), "uicheck-docs"))
os.makedirs(CACHE, exist_ok=True)
def fetch(path):
    path = path.lower()
    key = os.path.join(CACHE, hashlib.sha1(path.encode()).hexdigest() + ".json")
    if not os.path.exists(key):
        url = "https://developer.apple.com/tutorials/data/documentation/" + path + ".json"
        r = subprocess.run(["curl", "-sS", "-m", "40", "-g", "-o", key + ".tmp", "-w", "%{http_code}", url], capture_output=True, text=True)
        if r.stdout.strip() != "200":
            if os.path.exists(key + ".tmp"): os.remove(key + ".tmp")
            return None
        os.rename(key + ".tmp", key)
    try:
        return json.load(open(key))
    except Exception:
        os.remove(key); return None
def ios(d):
    for p in d.get("metadata", {}).get("platforms", []) or []:
        if p.get("name") == "iOS":
            s = "iOS " + str(p.get("introducedAt"))
            if p.get("deprecatedAt") or p.get("deprecated"): s += " DEPRECATED " + str(p.get("deprecatedAt", ""))
            if p.get("beta"): s += " BETA"
            return s
    return "iOS ?"
def decls(d):
    out = []
    for sec in d.get("primaryContentSections", []):
        if sec.get("kind") == "declarations":
            for dd in sec["declarations"]:
                if "iOS" in dd.get("platforms", ["iOS"]) or not dd.get("platforms"):
                    out.append("".join(t["text"] for t in dd["tokens"]))
                    for od in dd.get("otherDeclarations", {}).get("declarations", []):
                        out.append("  OVERLOAD " + od["identifier"].split("/documentation/")[-1] + " :: " + "".join(t["text"] for t in od["tokens"]).strip())
    return out
def frag(ref):
    return "".join(t["text"] for t in ref.get("fragments", []))
def show(path, members):
    d = fetch(path)
    if d is None:
        # try the parent page for children that start with this name
        parent, _, leaf = path.rpartition("/")
        pd = fetch(parent) if parent else None
        print("## %s  -- NOT FOUND" % path)
        if pd:
            for k, ref in pd.get("references", {}).items():
                u = ref.get("url", "")
                if u.lower().startswith("/documentation/" + parent.lower() + "/" + leaf.lower().split("(")[0]):
                    print("   candidate:", u[len("/documentation/"):], "|", frag(ref))
        return
    conf = []
    for rs in d.get("relationshipsSections", []):
        if rs.get("type") in ("conformsTo", "inheritsFrom"):
            conf = conf + [d["references"].get(i, {}).get("title", i) for i in rs["identifiers"]]
    print("## %s — %s%s" % (path, ios(d), ("  : " + ", ".join(conf)) if conf else ""))
    for x in decls(d): print("   " + x.replace("\n", "\n   "))
    if members:
        for ts in d.get("topicSections", []):
            print("  [%s]" % ts.get("title"))
            for i in ts["identifiers"]:
                ref = d["references"].get(i, {})
                dep = " DEPRECATED" if ref.get("deprecated") else ""
                print("    %s | %s%s" % (ref.get("url", i)[len("/documentation/"):], frag(ref) or ref.get("title"), dep))
if __name__ == "__main__":
    args = sys.argv[1:]
    m = False
    if args and args[0] == "-m": m = True; args = args[1:]
    if not args: args = [l.strip() for l in sys.stdin if l.strip() and not l.startswith("#")]
    for a in args: show(a, m)
