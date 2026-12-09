#!/usr/bin/env python3
"""Records every container image update on this host and what it changed.

Runs from cron. For each container whose image changed since the last run it
fetches the release notes from the image's GitHub source (releases between the
old and new version, or the commits between the two revisions), asks the local
caption model for a short summary, and renders www/index.html for the Homepage
iframe widget. If the model is unavailable the page shows the raw notes instead.

The model goes through Keystone's "ollama" proxy, which the GPU gate points at the
CPU copy while Jellyfin transcodes, so this never competes with transcoding.
"""
import html, json, os, re, subprocess, sys, time, urllib.request
from datetime import datetime, timezone
from pathlib import Path

BASE = Path(os.environ.get("UPDATE_NOTES_DIR", Path(__file__).resolve().parent))
STATE, LOG, WWW = BASE / "state.json", BASE / "updates.json", BASE / "www"
KEEP = 40
MODEL = os.environ.get("UPDATE_NOTES_MODEL", "qwen3.5:2b")
OLLAMA_EXEC = ["docker", "exec", "-i", "keystone-ollama-proxy", "wget", "-qO-",
               "--header", "Content-Type: application/json", "--post-file=/dev/stdin",
               "http://127.0.0.1:11434/api/generate"]
LBL = "org.opencontainers.image."
NOISE = re.compile(r"^(chore|ci|docs?|build|style|test)(\(|:|!)|^(Bump|Update) .* (from|to) ", re.I)


def sh(*cmd, inp=None, timeout=60):
    return subprocess.run(cmd, input=inp, capture_output=True, text=True, timeout=timeout,
                          check=True).stdout


def containers():
    """name -> {image, id, version, source, revision} for running containers."""
    out = {}
    for name in sh("docker", "ps", "--format", "{{.Names}}").split():
        d = json.loads(sh("docker", "inspect", name))[0]
        labels = d["Config"].get("Labels") or {}
        out[name] = {"image": d["Config"]["Image"], "id": d["Image"],
                     "version": labels.get(LBL + "version", ""),
                     "source": labels.get(LBL + "source", ""),
                     "revision": labels.get(LBL + "revision", "")}
    return out


def gh(path):
    req = urllib.request.Request("https://api.github.com/" + path,
                                 headers={"User-Agent": "update-notes",
                                          "Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(req, timeout=20) as r:
        return json.load(r)


def tag_candidates(v):
    base = v.split("-")[0] if not re.search(r"-ls\d+$", v) else v  # keep linuxserver tags whole
    return list(dict.fromkeys([v, "v" + v, base, "v" + base]))


def pick_releases(rels, nv, ov):
    """Releases (newest first) from the new version down to, not including, the old one.
    Just the new one if the old isn't in the list; [] if the new one isn't either."""
    idx = {r["tag_name"]: i for i, r in enumerate(rels)}
    ni = next((idx[t] for t in tag_candidates(nv) if t in idx), None)
    if ni is None:
        return []
    oi = next((idx[t] for t in tag_candidates(ov) if t in idx), None) if ov else None
    return rels[ni:oi] if oi is not None and oi > ni else rels[ni:ni + 1]


def release_notes(old, new):
    """(kind, url, text) describing what changed between two container states."""
    m = re.match(r"https://github.com/([^/]+/[^/#?]+)", new["source"] or "")
    if not m:
        return "none", "", "The image doesn't say where its source lives, so no notes were found."
    repo = m.group(1).removesuffix(".git")
    nv, ov = new["version"], (old or {}).get("version", "")
    # linuxserver: "12.4ubu2604-ls63" -> app version "12.4ubu2604", build "ls63"
    if ov and nv and re.sub(r"-ls\d+$", "", ov) == re.sub(r"-ls\d+$", "", nv) and ov != nv:
        return "rebuild", f"https://github.com/{repo}/releases", \
            f"Same app version ({re.sub(r'-ls[0-9]+$', '', nv)}); image rebuilt with base OS/package updates."
    if nv and nv not in ("latest",):
        try:
            picked = pick_releases(gh(f"repos/{repo}/releases?per_page=30"), nv, ov)
            if picked:
                text = "\n\n".join(f"## {r['tag_name']}\n{r.get('body') or ''}" for r in picked)
                return "release", picked[0]["html_url"], text
        except Exception as e:  # rate limit, network
            print(f"releases lookup failed for {repo}: {e}", file=sys.stderr)
    orev, nrev = (old or {}).get("revision", ""), new["revision"]
    if orev and nrev and orev != nrev:
        try:
            c = gh(f"repos/{repo}/compare/{orev}...{nrev}")
            msgs = [x["commit"]["message"].split("\n")[0] for x in c.get("commits", [])]
            return "commits", c.get("html_url", ""), \
                f"{c.get('total_commits', len(msgs))} commits:\n" + "\n".join("- " + s for s in msgs[-60:])
        except Exception as e:
            print(f"compare failed for {repo}: {e}", file=sys.stderr)
    return "none", f"https://github.com/{repo}", "No release notes found for this version."


def summarize(app, old_v, new_v, notes):
    # ponytail: a 2B model invents things from terse input (it once turned a firewall
    # cleanup commit into "Action required"), so the prompt forbids it, short commit
    # lists skip the model entirely (see main), and the page always links the source.
    prompt = (f"Release notes for {app} ({old_v or '?'} -> {new_v or '?'}):\n\n{notes[:8000]}\n\n"
              "Summarize the notes above in at most 4 short bullet points starting with '- '. "
              "Only state what the notes say; do not guess, do not expand abbreviations, do not "
              "add advice. Start a bullet with 'Action needed:' only if the notes explicitly tell "
              "users to do something. Skip CI, docs and dependency bumps. Output only the bullets.")
    body = json.dumps({"model": MODEL, "prompt": prompt, "stream": False, "think": False,
                       "keep_alive": "1h",  # match Keystone's setting so we don't shorten it
                       "options": {"temperature": 0.2, "num_predict": 300}})
    try:
        r = json.loads(sh(*OLLAMA_EXEC, inp=body, timeout=300))
        bullets = [l.strip()[2:].strip().replace("**", "") for l in r.get("response", "").splitlines()
                   if l.strip().startswith(("- ", "* "))]
        return bullets[:4] or None
    except Exception as e:
        print(f"summary failed for {app}: {e}", file=sys.stderr)
        return None


def seed_from_dangling(now):
    """First run: use leftover old images (same source label) as the 'before' state,
    so updates from the last few days show up instead of an empty page."""
    old = {}
    for iid in sh("docker", "images", "-q", "--filter", "dangling=true").split():
        d = json.loads(sh("docker", "image", "inspect", iid))[0]
        created = datetime.fromisoformat(d["Created"][:19]).replace(tzinfo=timezone.utc)
        if (now - created).days > 7:
            continue
        lb = d["Config"].get("Labels") or {}
        src = lb.get(LBL + "source")
        if src and created > old.get(src, {}).get("_created", datetime.min.replace(tzinfo=timezone.utc)):
            old[src] = {"id": d["Id"], "version": lb.get(LBL + "version", ""), "source": src,
                        "revision": lb.get(LBL + "revision", ""), "_created": created}
    return old


def render(entries):
    def esc(s): return html.escape(s or "")
    items = []
    for e in entries:
        when = datetime.fromisoformat(e["when"]).astimezone().strftime("%b %-d, %H:%M")
        ver = f"{esc(e['old_version']) or '?'} → {esc(e['new_version']) or '?'}" \
            if e["old_version"] != e["new_version"] else esc(e["new_version"] or "new image")
        if e.get("summary"):
            body = "<ul>" + "".join(f"<li>{esc(b)}</li>" for b in e["summary"]) + "</ul>"
        else:
            body = f"<p class=raw>{esc(e['notes'][:600])}{'…' if len(e['notes']) > 600 else ''}</p>"
        full = f"<details><summary>Full notes</summary><pre>{esc(e['notes'])}</pre></details>" \
            if e.get("summary") and e["kind"] in ("release", "commits") else ""
        link = f" · <a href='{esc(e['url'])}' target=_blank rel=noopener>source</a>" if e["url"] else ""
        items.append(f"<article><header><b>{esc(e['container'])}</b> <span>{ver}</span>"
                     f"<time>{when}{link}</time></header>{body}{full}</article>")
    page = f"""<!doctype html><html><head><meta charset=utf-8><title>Updates</title>
<meta name=viewport content="width=device-width,initial-scale=1">
<style>
:root{{color-scheme:dark;--fg:#e2e8f0;--mute:#94a3b8;--line:#33415588;--acc:#60a5fa}}
body{{margin:0;padding:6px 8px;background:transparent;color:var(--fg);font:13px/1.4 system-ui,sans-serif}}
article{{padding:6px 0;border-bottom:1px solid var(--line)}} article:last-child{{border:0}}
header{{display:flex;flex-wrap:wrap;gap:6px;align-items:baseline}} header span{{color:var(--mute);font-size:12px}}
time{{margin-left:auto;color:var(--mute);font-size:11px}} a{{color:var(--acc)}}
ul{{margin:3px 0 0;padding-left:18px}} li{{margin:1px 0}} .raw{{margin:3px 0 0;color:var(--mute);white-space:pre-wrap}}
details summary{{cursor:pointer;color:var(--mute);font-size:11px}} pre{{white-space:pre-wrap;font-size:11px;max-height:240px;overflow:auto}}
.empty{{color:var(--mute)}}
</style></head><body>
{''.join(items) or "<p class=empty>No container updates recorded yet.</p>"}
</body></html>"""
    WWW.mkdir(exist_ok=True)
    tmp = WWW / "index.html.tmp"
    tmp.write_text(page)
    tmp.replace(WWW / "index.html")


def main():
    now = datetime.now(timezone.utc)
    cur = containers()
    first = not STATE.exists()
    prev = json.loads(STATE.read_text()) if not first else {}
    entries = json.loads(LOG.read_text()) if LOG.exists() else []
    seeded = seed_from_dangling(now) if first else {}

    by_image = {}  # one entry per new image, even when several containers run it
    for name, c in sorted(cur.items()):
        old = prev.get(name) or seeded.get(c["source"])
        if not old or old["id"] == c["id"]:
            continue
        if c["id"] in by_image:
            by_image[c["id"]]["container"] += ", " + name
            continue
        app = name
        kind, url, notes = release_notes(old, c)
        summary = None
        commits = [l[2:] for l in notes.splitlines() if l.startswith("- ")] if kind == "commits" else []
        if kind == "commits" and len(commits) <= 12:
            # a few commit subjects are already a summary; the model only adds errors here
            summary = [m for m in commits if not NOISE.match(m)] or commits
        elif kind in ("release", "commits"):
            summary = summarize(app, old.get("version"), c["version"], notes)
        elif kind == "rebuild":
            summary = [notes]

        def ver(s):  # images tagged "latest" carry no version; show the git revision
            return s.get("version") if s.get("version") not in ("", "latest") else (s.get("revision") or "")[:7]
        entry = {"container": name, "image": c["image"], "when": now.isoformat(),
                 "old_version": ver(old), "new_version": ver(c),
                 "kind": kind, "url": url, "notes": notes[:6000], "summary": summary}
        by_image[c["id"]] = entry
        entries.insert(0, entry)
        print(f"{now:%F %T} {name}: {old.get('version')} -> {c['version']} ({kind}, "
              f"{'summarized' if summary else 'raw notes'})")

    # keep state for containers that are stopped right now, so their next start isn't "new"
    STATE.write_text(json.dumps({**prev, **cur}, indent=1))
    LOG.write_text(json.dumps(entries[:KEEP], indent=1))
    render(entries[:KEEP])


def selftest():
    rels = [{"tag_name": t, "html_url": t} for t in ["v0.1.13", "v0.1.12", "v0.1.11", "v0.1.9"]]
    assert [r["tag_name"] for r in pick_releases(rels, "0.1.13-cuda", "0.1.11-cuda")] == ["v0.1.13", "v0.1.12"]
    assert [r["tag_name"] for r in pick_releases(rels, "0.1.13-cuda", "0.1.1-cuda")] == ["v0.1.13"]
    assert [r["tag_name"] for r in pick_releases(rels, "0.1.12-cuda", "")] == ["v0.1.12"]
    assert pick_releases(rels, "0.2.0", "0.1.13") == []
    ls = [{"tag_name": t, "html_url": t} for t in ["12.4ubu2604-ls63", "12.4ubu2604-ls62", "12.3ubu2604-ls60"]]
    assert [r["tag_name"] for r in pick_releases(ls, "12.4ubu2604-ls63", "12.3ubu2604-ls60")] == \
        ["12.4ubu2604-ls63", "12.4ubu2604-ls62"]
    src = "https://github.com/linuxserver/docker-jellyfin"
    k, _, t = release_notes({"version": "12.4ubu2604-ls62"}, {"version": "12.4ubu2604-ls63", "source": src, "revision": ""})
    assert k == "rebuild" and "12.4ubu2604" in t, (k, t)
    assert release_notes(None, {"version": "1", "source": "", "revision": ""})[0] == "none"
    assert NOISE.match("chore(dev): migrate to rumdl") and NOISE.match("ci: x") and NOISE.match("Bump foo from 1 to 2")
    assert not NOISE.match("fix(portforward): clean up firewall rules") and not NOISE.match("Changelog fix")
    print("selftest ok")


if __name__ == "__main__":
    selftest() if sys.argv[1:] == ["--test"] else main()
