#!/usr/bin/env python3
"""apple-doc.py [-m] path...   path like 'swiftui/view/task(id:priority:_:)' (quote it: parentheses)
Without a path it reads them from standard input, one a line; a line that starts with # is skipped.
Reads Apple's documentation (the JSON behind developer.apple.com/documentation/<path>) and prints the
iOS version that introduced the symbol, DEPRECATED if it is, its full declaration and its overloads.
-m also lists the members of a type. A page that does not exist prints the candidates of its parent.
Each page is fetched once and kept in $UICHECK_DOCS, by default uicheck-docs in the temporary folder: empty
that folder to see a newer page.
The pages describe the NEWEST SDK: read README.md ("Reading Apple's pages") before copying a declaration."""
import sys, os, json, subprocess, hashlib, tempfile
CACHE = os.environ.get("UICHECK_DOCS", os.path.join(tempfile.gettempdir(), "uicheck-docs"))
os.makedirs(CACHE, exist_ok=True)
def fetch(path):
    """Get one page of the documentation, from the cache when it is there.

    The page takes its name in the cache only once Apple has answered 200: an error page is never kept.
    One that is not JSON (a download cut halfway) is deleted, and the next call fetches it again.

    Args:
        path (str): The symbol, as in the address of its page. Capitals do not matter.

    Returns:
        dict | None: The page as Apple's JSON. None when there is no such page, no network, no answer within
            40 s, or no JSON in it.
    """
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
    """Say since when iOS has a symbol.

    Args:
        d (dict): The page of the symbol.

    Returns:
        str: "iOS 17.0", then DEPRECATED with the version, then BETA. "iOS ?" when the page does not say.
    """
    for p in d.get("metadata", {}).get("platforms", []) or []:
        if p.get("name") == "iOS":
            s = "iOS " + str(p.get("introducedAt"))
            if p.get("deprecatedAt") or p.get("deprecated"): s += " DEPRECATED " + str(p.get("deprecatedAt", ""))
            if p.get("beta"): s += " BETA"
            return s
    return "iOS ?"
def decls(d):
    """List the declarations of a symbol for iOS.

    Args:
        d (dict): The page of the symbol.

    Returns:
        list[str]: Each declaration in full, followed by its overloads: the word OVERLOAD, the path, the text.
    """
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
    """Join the short declaration that a page gives for a symbol it links to.

    Args:
        ref (dict): One entry of the page's `references`.

    Returns:
        str: The declaration on one line, empty when there is none.
    """
    return "".join(t["text"] for t in ref.get("fragments", []))
def show(path, members):
    """Print one symbol, or the candidates when its page does not exist.

    Args:
        path (str): The symbol, as given on the command line.
        members (bool): Also list the members of a type, by topic.
    """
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
