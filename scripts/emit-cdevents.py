#!/usr/bin/env python3
"""emit-cdevents.py -- turn mattx-test-run/1 JSON (report-to-json.py) into CDEvents and
optionally POST them to a cdviz-collector.

Per run:  testSuiteRun  started + finished
Per case: testCaseRun   started + finished   (outcome pass|fail; the failing line is the reason)
Plus:     testOutput    published            (only with --report-url-base: the transcript on Pages)
Plus:     pipelineRun   started + finished     (runs that came from a CI run: one pipeline per CI run URL, the
                                                suite runs link to it via customData.links; "finished" is re-sent
                                                with a newer timestamp as more suites of the run arrive, and
                                                cdviz keeps the latest)

Plus, per CI run and environment (DORA, see docs/cdevents.md section 3.1):
          artifact published    one per MattX commit, stamped with the commit's own time (lead time starts here)
          service  deployed     the MattX build running on that environment's cluster, one per CI run
          service  rolledback   only when a suite of that CI run on that environment has a failure that is not
                                listed in ci/known-failures.txt ("change failure")

Event types and versions follow the CDEvents spec 0.4 testing events
(dev.cdevents.testsuiterun.*.0.2.0, dev.cdevents.testcaserun.*.0.2.0, context.version 0.4.1),
the same shapes cdviz's own demo transformers produce. Event ids are uuid5 of
(subject id, type), so re-sending a run is idempotent on the id.

Usage:
  emit-cdevents.py RUN.json [RUN.json ...] [--ndjson FILE] [--post URL] [--api-key-env VAR]
                   [--report-url-base URL] [--source SRC] [--siblings DIR]

  --ndjson FILE    append the events, one per line (the file published next to the JSON)
  --post URL       POST every event as JSON to URL (cdviz-collector: .../webhook/cdevents),
                   header X-Api-Key from $VAR (default CDVIZ_API_KEY)
  --siblings DIR   directory of run JSONs (reports/): the pipelineRun of a CI run is computed from every
                   JSON there with the same ci.run_url, not just the ones named on the command line
  CDVIZ_RESOLVE=name=ip pins the connection address for that name (see pin_host)
  With neither, the events are printed to stdout (a dry run).

Exit status is non-zero if any POST failed.
"""
import argparse
import glob
import json
import os
import sys
import subprocess
import urllib.error
import urllib.request
import uuid
from datetime import datetime, timezone

CDEVENTS_VERSION = "0.4.1"
NS = uuid.UUID("0b0c3e3e-6d61-4474-8e78-7465737473ee")


def eid(*parts):
    return str(uuid.uuid5(NS, "|".join(parts)))


def env_id(run):
    """one environment per (distro, kernel series): what the dashboards group by"""
    k = run["environment"].get("kernel") or "unknown"
    series = ".".join(k.split("-")[0].split(".")[:2]) if k != "unknown" else k
    return f"{run['distro']}-{series}"


def custom(run):
    m, e = run["mattx"], run["environment"]
    cd = {
        "mattx": {k: v for k, v in {
            "commit": m.get("commit"), "source": m.get("source"), "branch": m.get("branch")}.items() if v},
        "environment": {k: v for k, v in {
            "distro": run["distro"], "kernel": e.get("kernel"), "kernels": e.get("kernels") or None,
            "glibc": next(iter(e.get("glibc", {}).values()), None)}.items() if v},
        "suite": run["suite"],
    }
    if run["ci"].get("run_url"):
        cd["ci"] = {k: v for k, v in run["ci"].items() if v}
    return cd


def pipeline_id(run, source):
    return f"{source}/ci/{run['ci']['run_id']}"


def with_link(ev, run, source):
    """suite/case events of a CI run point at their pipelineRun (cdviz reads customData.links[*].subject.id)"""
    if run["ci"].get("run_id"):
        ev["customData"]["links"] = [{"linkkind": "relation",
                                      "subject": {"id": pipeline_id(run, source), "type": "pipelineRun"}}]
    return ev


def event(typ, ts, subject_id, subject_type, content, run, source):
    return with_link({
        "context": {
            "version": CDEVENTS_VERSION,
            "id": eid(subject_id, typ),
            "source": source,
            "type": typ,
            "timestamp": ts,
        },
        "subject": {"id": subject_id, "type": subject_type, "content": content},
        "customData": custom(run),
        "customDataContentType": "application/json",
    }, run, source)


def events_for(run, source, report_url_base=None):
    suite_run = f"{source}/{run['id']}"
    suite_id = f"{source}/suite/{run['suite']}"
    env = {"id": env_id(run)}
    out = []

    suite_ref = {"id": suite_id, "name": run["suite"]}
    out.append(event("dev.cdevents.testsuiterun.started.0.2.0", run["started"], suite_run, "testSuiteRun",
                     {"environment": env, "testSuite": suite_ref}, run, source))

    prev = run["started"]
    seen = {}
    for c in run["cases"]:
        # Several checks of one report share an id (nextflow-3: task migrated, tick count, no oops). The testCaseRun
        # subject id must be unique per check, else the lake keeps only the last one and a FAIL is overwritten by a
        # later PASS. The first check keeps the old id; repeats get "#2", "#3", ...
        seen[c["id"]] = seen.get(c["id"], 0) + 1
        cid = f"{suite_run}/{c['id']}" + (f"#{seen[c['id']]}" if seen[c["id"]] > 1 else "")
        t_end = c.get("finished") or run["finished"]
        content = {"environment": env, "testSuiteRun": {"id": suite_run},
                   "testCase": {"id": f"{suite_id}/{c['id']}", "name": c["name"][:200], "type": "integration"}}
        out.append(event("dev.cdevents.testcaserun.started.0.2.0", prev, cid, "testCaseRun", content, run, source))
        fin = dict(content, outcome=c["outcome"])
        if c["outcome"] == "fail":
            fin["reason"] = c["name"][:500]
            fin["severity"] = "high"
        out.append(event("dev.cdevents.testcaserun.finished.0.2.0", t_end, cid, "testCaseRun", fin, run, source))
        if c.get("finished"):
            prev = c["finished"]

    fin = {"environment": env, "testSuite": suite_ref, "outcome": run["outcome"]}
    if run["outcome"] != "pass":
        bad = [c for c in run["cases"] if c["outcome"] == "fail"]
        fin["reason"] = (f"{len(bad)} of {run['counts']['total']} checks failed: " + "; ".join(c["id"] for c in bad)
                         if bad else "run did not finish (no results tally)")[:500]
        fin["severity"] = "high"
    out.append(event("dev.cdevents.testsuiterun.finished.0.2.0", run["finished"], suite_run, "testSuiteRun",
                     fin, run, source))

    if report_url_base:
        url = report_url_base.rstrip("/") + "/" + run["started"][:10] + "/" + run["report"]
        out.append(event("dev.cdevents.testoutput.published.0.2.0", run["finished"], f"{suite_run}/report",
                         "testOutput",
                         {"outputType": "report", "format": "text/plain", "uri": url,
                          "testCaseRun": {"id": suite_run}}, run, source))
    return out


def pipeline_events(runs, source):
    """pipelineRun started + finished for one CI run, from all the suite runs it produced"""
    first = runs[0]
    pid = pipeline_id(first, source)
    name = first["ci"].get("workflow") or "mattx-ci"
    url = first["ci"]["run_url"]
    start = min(r["started"] for r in runs)
    end = max(r["finished"] for r in runs)
    outs = {r["outcome"] for r in runs}
    outcome = "failure" if "fail" in outs else "error" if "error" in outs else "success"
    bad = sorted(f"{r['suite']}-{r['distro']}" for r in runs if r["outcome"] != "pass")
    ev = lambda typ, ts, content: {  # noqa: E731
        "context": {"version": CDEVENTS_VERSION, "id": eid(pid, typ, ts), "source": source, "type": typ, "timestamp": ts},
        "subject": {"id": pid, "type": "pipelineRun", "content": content},
        "customData": custom(first), "customDataContentType": "application/json"}
    fin = {"pipelineName": name, "url": url, "outcome": outcome}
    if bad:
        fin["errors"] = ("not passing: " + ", ".join(bad))[:500]
    return [ev("dev.cdevents.pipelinerun.started.0.2.0", start, {"pipelineName": name, "url": url}),
            ev("dev.cdevents.pipelinerun.finished.0.2.0", end, fin)]


KNOWN_FAILURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "ci", "known-failures.txt")


def known_failures(path=None):
    """suite names whose failures do not count as a failed change (known upstream bug, documented in the file)"""
    try:
        with open(path or KNOWN_FAILURES) as f:
            return {ln.split("#")[0].strip() for ln in f if ln.split("#")[0].strip()}
    except OSError:
        return set()


def commit_time(source, sha, cache):
    """committer time (UTC, Z) of a MattX commit: a local clone first (MATTX_GIT_DIRS=dir:dir), then the GitHub API
    (GITHUB_TOKEN if set; 60 requests/hour without). Cached in `cache` (dict, persisted by the caller). None if unknown."""
    if not sha:
        return None
    if sha in cache:
        return cache[sha]
    t = None
    for d in filter(None, os.environ.get("MATTX_GIT_DIRS", "").split(":")):
        try:
            t = subprocess.run(["git", "-C", d, "show", "-s", "--format=%cI", sha], capture_output=True, text=True,
                               timeout=20, check=True).stdout.strip()
            break
        except (subprocess.SubprocessError, OSError):
            pass
    if not t and "@" in (source or ""):
        repo = source.split("@")[0]
        req = urllib.request.Request(f"https://api.github.com/repos/{repo}/commits/{sha}",
                                     headers={"Accept": "application/vnd.github+json", "User-Agent": "mattx-testsuite",
                                              **({"Authorization": "Bearer " + os.environ["GITHUB_TOKEN"]}
                                                 if os.environ.get("GITHUB_TOKEN") else {})})
        try:
            with urllib.request.urlopen(req, timeout=15) as r:
                t = json.load(r)["commit"]["committer"]["date"]
        except Exception:  # noqa: BLE001 -- unknown commit time just means no artifact event
            t = None
    if t:
        t = datetime.fromisoformat(t.replace("Z", "+00:00")).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        cache[sha] = t
    return t


def purl(run):
    """artifact id of a MattX build: a package URL, pkg:github/<owner>/<repo>@<commit>"""
    m = run["mattx"]
    repo = (m.get("source") or "brainmatt/mattx@").split("@")[0]
    return f"pkg:github/{repo}@{m['commit']}"


def dora_events(runs, source, cache, known):
    """artifact published + service deployed (+ rolledback) for ONE CI run, from all its suite runs.
    Deployed is stamped with the first suite start of that environment (the deploy happens just before it)."""
    out = []
    first = runs[0]
    if not first["mattx"].get("commit"):
        return out
    art = purl(first)
    ct = commit_time(first["mattx"].get("source"), first["mattx"]["commit"], cache)
    if ct:
        out.append(event("dev.cdevents.artifact.published.0.2.0", ct, art, "artifact", {}, first, source))
    by_env = {}
    for r in runs:
        by_env.setdefault(env_id(r), []).append(r)
    for env, rs in sorted(by_env.items()):
        svc = f"{source}/mattx/{env}/{first['ci']['run_id']}"
        content = {"environment": {"id": env}, "artifactId": art}
        start = min(r["started"] for r in rs)
        out.append(event("dev.cdevents.service.deployed.0.2.0", start, svc, "service", content, rs[0], source))
        bad = sorted(f"{r['suite']}" for r in rs if r["outcome"] in ("fail", "error") and r["suite"] not in known)
        if bad:
            out.append(event("dev.cdevents.service.rolledback.0.2.0", max(r["finished"] for r in rs), svc, "service",
                             content, rs[0], source))
    return out


def pin_host():
    """CDVIZ_RESOLVE=host=ip makes --post connect to that address for that host name (a stand-in for an
    /etc/hosts line, for when the name does not resolve yet); TLS still checks the real host name."""
    spec = os.environ.get("CDVIZ_RESOLVE", "")
    if "=" not in spec:
        return
    import socket
    host, ip = spec.split("=", 1)
    real = socket.getaddrinfo

    def patched(h, *args, **kw):
        return real(ip if h == host else h, *args, **kw)
    socket.getaddrinfo = patched


def post(url, key, ev):
    req = urllib.request.Request(url, data=json.dumps(ev).encode(), method="POST",
                                 headers={"Content-Type": "application/json", **({"X-Api-Key": key} if key else {})})
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return r.status, ""
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")[:300]
    except Exception as e:  # noqa: BLE001 -- network errors: report and carry on
        return 0, str(e)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("runs", nargs="+")
    ap.add_argument("--ndjson")
    ap.add_argument("--post")
    ap.add_argument("--api-key-env", default="CDVIZ_API_KEY")
    ap.add_argument("--report-url-base")
    ap.add_argument("--source", default="/mattx-testsuite")
    ap.add_argument("--siblings")
    ap.add_argument("--no-dora", action="store_true", help="do not emit artifact/service events")
    ap.add_argument("--cases-only", action="store_true",
                    help="only the testCaseRun events (re-sending old reports: no DORA, no pipeline events)")
    ap.add_argument("--commit-times", default=os.environ.get("MATTX_COMMIT_TIMES", ""),
                    help="JSON cache file sha -> commit time (default $MATTX_COMMIT_TIMES; in memory if unset)")
    ap.add_argument("--known-failures", help="file of suite names that do not count as a failed change "
                                             "(default ci/known-failures.txt)")
    a = ap.parse_args()

    key = os.environ.get(a.api_key_env, "")
    pin_host()
    failed = sent = 0
    cache, known = {}, known_failures(a.known_failures)
    if a.commit_times and os.path.exists(a.commit_times):
        try:
            cache = json.load(open(a.commit_times))
        except (OSError, ValueError):
            cache = {}
    for path in a.runs:
        with open(path) as f:
            run = json.load(f)
        evs = events_for(run, a.source, a.report_url_base)
        if a.cases_only:
            evs = [e for e in evs if ".testcaserun." in e["context"]["type"]]
        elif run["ci"].get("run_url"):
            group = [run]
            if a.siblings:
                for sp in sorted(glob.glob(os.path.join(a.siblings, "*.json"))):
                    try:
                        o = json.load(open(sp))
                    except (OSError, ValueError):
                        continue
                    if o.get("id") != run["id"] and o.get("ci", {}).get("run_url") == run["ci"]["run_url"]:
                        group.append(o)
            dora = [] if a.no_dora else dora_events(group, a.source, cache, known)
            evs = pipeline_events(group, a.source)[:1] + dora + evs + pipeline_events(group, a.source)[1:]
        if a.ndjson:
            with open(a.ndjson, "a") as f:
                for e in evs:
                    f.write(json.dumps(e, separators=(",", ":")) + "\n")
        if a.post:
            for e in evs:
                st, body = post(a.post, key, e)
                if 200 <= st < 300:
                    sent += 1
                else:
                    failed += 1
                    print(f"POST {e['context']['type']} {e['subject']['id']}: HTTP {st} {body}", file=sys.stderr)
        elif not a.ndjson:
            for e in evs:
                print(json.dumps(e, indent=2))
    if a.commit_times:
        try:
            json.dump(cache, open(a.commit_times, "w"))
        except OSError:
            pass
    if a.post:
        print(f"cdevents: {sent} sent, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
