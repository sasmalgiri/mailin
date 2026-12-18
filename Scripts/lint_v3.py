#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
3.0 audit-lesson lints (SCALE_TODO_3_0.md §F9 / R2).

The rules here MUST match `maxmailinTests/V3LintTests.swift` (the test is
what fails the suite; this script reports and writes the old-file baseline).

  python3 Scripts/lint_v3.py            report violations (exit 1 if any new)
  python3 Scripts/lint_v3.py --baseline rewrite Scripts/lint_v3_baseline.json

Files that existed before the 3.0 engines pass (commit 21679da) are "old":
their per-rule counts are a ceiling that may only go down (allow-listed until
R1). Every other file is "new" and must have zero violations. A line holding
`lint:allow` is skipped (state the reason on the line).
"""
import json, os, re, subprocess, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DIRS = ["maxmailin", "Packages/ArchiveCore/Sources/ArchiveCore"]
BASELINE = os.path.join(ROOT, "Scripts", "lint_v3_baseline.json")
OLD_COMMIT = "21679da"

LINE_RULES = {
    "discardedSaveOutcome": r"_\s*=\s*(?:await\s+)?(?:PlatformFileSaver|PlatformExport)\.",
    "workingSetCap":        r"workingSet\(query:[^)]*cap:",
    "countBreakCap":        r"count\s*>=?\s*[0-9][0-9_]*\s*\{\s*break",
    "forceCast":            r"\bas!\s",
    "forceTry":             r"\btry!\s",
    "silentUserWrite":      r"try\?\s+[^\n]*\.write\(to:\s*url\b",
    "unmanagedSavePanel":   r"\bNSSavePanel\(\)",
    "fixedFontSize":        r"\.system\(size:",
    "lowContrastForeground": r"\.foreground(?:Color|Style)\([^)\n]*(?<![\w.])(?:Color)?\.(?:orange|green|yellow|teal|cyan|mint)\b",
    "fadedText":            r"\.foreground(?:Color|Style)\([^\n]*(?:secondary|primary)\.opacity\(",
    "unsafeMotionTransition": r"\.transition\([^\n]*(?:\.move\(edge:|\.slide\b|\.push\(from:)",
    "bareTapGesture":       r"\.onTapGesture\b",
}
# Pair rules: a line matching `first` with a line matching `second` within N lines after it.
PAIR_RULES = {
    "documentBeforeSave": (r"DocumentRegistry\.(?:capture|post)", r"PlatformExport\.save|PlatformFileSaver\.", 30),
}
# Near rules: a line matching `a` within N lines (either side) of a line matching `b`.
NEAR_RULES = {
    "allNextToCap": (r"(?:Text\(|String\(localized:\s*)\"All\b", r"\.prefix\(\s*[0-9]{2,}", 15),
}


def code_lines(text):
    out = []
    for line in text.split("\n"):
        t = line.strip()
        if t.startswith("//") or t.startswith("*") or t.startswith("/*") or "lint:allow" in line:
            out.append("")
        else:
            out.append(line)
    return out


def lint_file(path):
    lines = code_lines(open(path, encoding="utf-8").read())
    counts = {}
    for rule, pat in LINE_RULES.items():
        rx = re.compile(pat)
        n = sum(1 for l in lines if rx.search(l))
        if n: counts[rule] = n
    for rule, (a, b, span) in PAIR_RULES.items():
        ra, rb = re.compile(a), re.compile(b)
        n = 0
        for i, l in enumerate(lines):
            if ra.search(l) and any(rb.search(x) for x in lines[i + 1:i + 1 + span]):
                n += 1
        if n: counts[rule] = n
    for rule, (a, b, span) in NEAR_RULES.items():
        ra, rb = re.compile(a), re.compile(b)
        n = 0
        for i, l in enumerate(lines):
            if ra.search(l) and any(rb.search(x) for x in lines[max(0, i - span):i + span + 1]):
                n += 1
        if n: counts[rule] = n
    n = task_on_empty_group(lines)
    if n: counts["taskOnEmptyGroup"] = n
    n = len(unlabeled_icon_buttons(open(path, encoding="utf-8").read()))
    if n: counts["unlabeledIconButton"] = n
    return counts


def task_on_empty_group(lines):
    """`Group { if ... }` + `.task`/`.onAppear`, no else: the task never runs while empty."""
    ind = lambda l: len(l) - len(l.lstrip(" "))
    n = 0
    for i, l in enumerate(lines):
        if l.strip() != "Group {":
            continue
        rest = [x for x in lines[i + 1:] if x.strip()]
        if not rest or not rest[0].strip().startswith("if "):
            continue
        close = next((k for k in range(i + 1, len(lines)) if ind(lines[k]) == ind(l) and lines[k].strip().startswith("}")), None)
        if close is None or close + 1 >= len(lines):
            continue
        if any(ind(x) == ind(l) + 4 and x.strip().startswith("} else") for x in lines[i + 1:close]):
            continue
        if lines[close + 1].strip().startswith((".task", ".onAppear")):
            n += 1
    return n


# Icon-only buttons need a name (VoiceOver, Voice Control); .help does not count.
def blank_comments(s):
    out=[];i=0;n=len(s)
    while i<n:
        if s.startswith("//",i):
            j=s.find("\n",i); j=n if j<0 else j; out.append(" "*(j-i)); i=j
        elif s.startswith("/*",i):
            j=s.find("*/",i); j=n if j<0 else j+2; out.append(re.sub(r"[^\n]"," ",s[i:j])); i=j
        elif s[i]=='"':
            # string literal (simple, handles \" and multiline """)
            if s.startswith('"""',i):
                j=s.find('"""',i+3); j=n if j<0 else j+3
            else:
                j=i+1
                while j<n and s[j]!='"' and s[j]!="\n":
                    j+= 2 if s[j]=="\\" else 1
                j+=1
            out.append(s[i:j]); i=j
        else:
            out.append(s[i]); i+=1
    return "".join(out)
def match(s,i,o,c):
    d=0
    while i<len(s):
        ch=s[i]
        if ch=='"':
            j=i+1
            while j<len(s) and s[j]!='"' and s[j]!="\n": j+=2 if s[j]=="\\" else 1
            i=j+1; continue
        if ch==o: d+=1
        elif ch==c:
            d-=1
            if d==0: return i
        i+=1
    return -1
def unlabeled_icon_buttons(text):
    """Lines of icon-only Buttons with no accessibility label (V3LintTests.unlabeledIconButtonLines)."""
    s=blank_comments(text); res=[]
    for m in re.finditer(r"\bButton\s*(\(|\{)",s):
        p=m.end()-1
        label=None; end=None
        if s[p]=="(":
            q=match(s,p,"(",")")
            if q<0: continue
            args=s[p:q+1]
            if re.match(r"\(\s*\"",args) or re.match(r"\(\s*(LocalizedStringKey|String\(localized)",args) or "systemImage:" in args or re.match(r"\(\s*[a-zA-Z_.]+\s*,\s*(systemImage|image|role)",args):
                continue
            lm=re.search(r"\blabel:\s*\{",args)
            if lm:
                a=p+lm.end()-1; b=match(s,a,"{","}"); label=s[a:b+1]; end=q
            else:
                r=re.match(r"\s*\{",s[q+1:])
                if not r: continue
                a=q+1+r.end()-1; b=match(s,a,"{","}")
                if b<0: continue
                # Button(action:) { label }  or Button(role:..) {action} label: {}
                after=re.match(r"\s*label:\s*\{",s[b+1:])
                if after and "action:" not in args:
                    a2=b+1+after.end()-1; b2=match(s,a2,"{","}"); label=s[a2:b2+1]; end=b2
                else:
                    label=s[a:b+1]; end=b
        else:
            b=match(s,p,"{","}")
            if b<0: continue
            after=re.match(r"\s*label:\s*\{",s[b+1:])
            if not after: continue
            a2=b+1+after.end()-1; b2=match(s,a2,"{","}"); label=s[a2:b2+1]; end=b2
        if label is None or end is None or end<0: continue
        if "Image(systemName:" not in label and "Image(" not in label: continue
        if re.search(r"\b(Text|Label|accessibilityLabel)\s*\(",label) or "accessibilityLabel" in label: continue
        # modifier chain after the button
        k=end+1; chain=""
        while True:
            r=re.match(r"(\s*\n?\s*)(\.[A-Za-z_]+)",s[k:])
            if not r: break
            st=k+r.start(2); 
            pm=re.match(r"\.[A-Za-z_]+\s*(\(|\{)",s[st:])
            if pm:
                o=s[st+pm.end()-1]; e=match(s,st+pm.end()-1,o,")" if o=="(" else "}")
                if e<0: break
                # trailing closure after (...)
                k=e+1
                tc=re.match(r"\s*\{",s[k:])
                if o=="(" and tc and not re.match(r"\s*\{\s*$",s[k:k+3]) and False: pass
            else:
                e=st+len(re.match(r"\.[A-Za-z_]+",s[st:]).group(0))-1; k=e+1
            chain+=s[st:k]
        if re.search(r"\.accessibility(Label|Element\(children:\s*\.combine)|\.accessibilityRepresentation",chain): continue
        line=s.count("\n",0,m.start())+1
        res.append(line)
    return res


def swift_files():
    for d in DIRS:
        base = os.path.join(ROOT, d)
        for name in sorted(os.listdir(base)):
            if name.endswith(".swift"):
                yield f"{d}/{name}"


def old_files():
    out = subprocess.check_output(["git", "-C", ROOT, "ls-tree", "-r", "--name-only", OLD_COMMIT, "--"] + DIRS, text=True)
    return {p for p in out.split("\n") if p.endswith(".swift")}


def main():
    old = old_files()
    current = {rel: lint_file(os.path.join(ROOT, rel)) for rel in swift_files()}
    if "--baseline" in sys.argv:
        baseline = {rel: c for rel, c in current.items() if rel in old and c}
        with open(BASELINE, "w", encoding="utf-8") as f:
            json.dump({"oldCommit": OLD_COMMIT, "oldFiles": sorted(old), "ceilings": baseline}, f, indent=1, sort_keys=True)
            f.write("\n")
        print(f"baseline: {sum(sum(c.values()) for c in baseline.values())} old-file sites in {len(baseline)} files")
        return 0
    data = json.load(open(BASELINE, encoding="utf-8"))
    ceilings = data["ceilings"]
    bad = []
    for rel, c in current.items():
        for rule, n in c.items():
            allowed = ceilings.get(rel, {}).get(rule, 0) if rel in old else 0
            if n > allowed:
                bad.append(f"{rel}: {rule} {n} (allowed {allowed})")
    print("\n".join(bad) if bad else "clean")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
