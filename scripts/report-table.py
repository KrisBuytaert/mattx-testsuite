#!/usr/bin/env python3
"""report-table.py -- build a per-run summary table from test/reports/*.txt
transcripts, keyed by kernel version and mattx commit.

One row per report (one test run), sorted by kernel version, then mattx
commit, then date -- so runs against the same environment sit together and
you can see at a glance whether a given (kernel, commit) combination is
solid or flaky across repeated runs. Columns: kernel(s), mattx commit,
date, and a compact pass/fail test summary.

Reports from before the version banner existed (see CHANGELOG.md, added to
auto_report_wrap() in lib.sh) show "unknown" for kernel/commit rather than
being dropped -- they still carry real pass/fail evidence.

Usage:
  scripts/report-table.py [--format md|html|both] [--out FILE] [reports...]

With no report files given, scans test/reports/*.txt (non-recursive --
reports moved into a dated archive subdirectory are intentionally excluded
unless passed explicitly, e.g. reports/2026-09/*.txt).
"""
import argparse
import glob
import os
import re
import sys
from datetime import datetime
from html import escape

TAG_RE = re.compile(r"^\[(PASS|FAIL)\]\s+(.*)$")
COMMIT_RE = re.compile(r"^mattx commit:\s*(\S+)\s*$")
# "mattx source: owner/repo@branch" -- written by the CI so a run on a fork branch is
# told apart from one on upstream 1.9-dev/main (absent in older reports).
SOURCE_RE = re.compile(r"^mattx source:\s*(\S+)\s*$")
# ssh to a node failed (hung / overloaded / rebooting node)
UNREACHABLE_RE = re.compile(r"Connection timed out during banner exchange|ssh: connect to host .* (timed out|refused)|No route to host")
KERNEL_RE = re.compile(r"^(\S+)\s+kernel:\s*(\S+)\s*$")
# Printed by every test script's own final tally line ("Results: N passed, M
# failed", "DSM Results: ...", "Stale-Link Results: ..."). Its absence means
# the run was killed/crashed/interrupted before finishing -- distinct from a
# genuinely clean pass, which must not be reported the same way.
RESULTS_RE = re.compile(r"Results:\s*\d+\s*passed,\s*\d+\s*failed")
# label-distro-YYYYMMDD-HHMMSS.txt
NAME_RE = re.compile(r"^(?P<label>.+)-(?P<distro>alma|deb|ubu|fed)-(?P<ts>\d{8}-\d{6})\.txt$")


def commit_url(source, commit):
    """GitHub URL of the commit in the repo the run was built from ("owner/repo@branch"), or None."""
    if not source or not commit or "@" not in source:
        return None
    repo = source.split("@", 1)[0]
    sha = commit.split("-", 1)[0]
    if not re.fullmatch(r"[0-9a-f]{7,40}", sha) or not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
        return None
    return f"https://github.com/{repo}/commit/{sha}"


def parse_report(path):
    commit = None
    source = None
    kernels = {}
    unreachable = 0
    assertions = []  # (status, message) in file order
    completed = False
    with open(path, "r", errors="replace") as f:
        for line in f:
            line = line.rstrip("\n")
            # a banner is printed again by every suite of a combined run; when a node stops answering
            # in between, the later banners say "unknown" -- the first known value stays
            m = COMMIT_RE.match(line)
            if m:
                if m.group(1) != "unknown" or commit is None:
                    commit = m.group(1)
                continue
            m = SOURCE_RE.match(line)
            if m:
                if m.group(1) != "unknown" or source is None:
                    source = m.group(1)
                continue
            m = KERNEL_RE.match(line)
            if m:
                if m.group(2) != "unknown" or m.group(1) not in kernels:
                    kernels[m.group(1)] = m.group(2)
                continue
            if UNREACHABLE_RE.search(line):
                unreachable += 1
            m = TAG_RE.match(line)
            if m:
                assertions.append((m.group(1), m.group(2)))
                continue
            if RESULTS_RE.search(line):
                completed = True
    basename = os.path.basename(path)
    m = NAME_RE.match(basename)
    label = m.group("label") if m else basename
    distro = m.group("distro") if m else "?"
    ts_raw = m.group("ts") if m else None
    if ts_raw:
        date_str = datetime.strptime(ts_raw, "%Y%m%d-%H%M%S").strftime("%Y-%m-%d %H:%M")
    else:
        date_str = datetime.fromtimestamp(os.path.getmtime(path)).strftime("%Y-%m-%d %H:%M")
    mtime = os.path.getmtime(path)
    return {
        "path": path,
        "label": label,
        "distro": distro,
        "date": date_str,
        "mtime": mtime,
        "commit": commit,
        "source": source,
        "kernels": kernels,
        "unreachable": unreachable,
        "assertions": assertions,
        "completed": completed,
    }


def kernel_summary(kernels):
    if not kernels:
        return "unknown"
    unique = sorted(set(kernels.values()))
    if len(unique) == 1:
        return unique[0]
    # different kernels across nodes -- show which node has which
    return ", ".join(f"{n}={v}" for n, v in sorted(kernels.items()))


def test_summary(assertions, completed):
    """Returns (kind, header, fails) -- kind is 'pass', 'fail', or 'incomplete',
    used by the renderers to pick a color independently of the fails list."""
    total = len(assertions)
    fails = [msg for status, msg in assertions if status == "FAIL"]
    passed = total - len(fails)
    if not completed:
        prefix = f"{passed} passed, {len(fails)} failed so far" if total else "no checks reached"
        return "incomplete", f"⚠️ incomplete run (stopped early) — {prefix}", fails
    if not fails:
        header = f"✅ all {total} passed" if total else "(no assertions found)"
        return "pass", header, []
    return "fail", f"❌ {len(fails)} failed, {passed} passed", fails


def sort_key(r):
    return (kernel_summary(r["kernels"]), r["commit"] or "", r["date"])


def render_markdown(reports):
    out = ["## mattx test run summary\n"]
    out.append("| Kernel | mattx commit | Branch | Label | Date | Result |")
    out.append("|---|---|---|---|---|---|")
    for r in sorted(reports, key=sort_key):
        kernel = kernel_summary(r["kernels"])
        commit = (r["commit"] or "unknown")[:12]
        _url = commit_url(r["source"], r["commit"])
        if _url:
            commit = f"[{commit}]({_url})"
        _kind, header, fails = test_summary(r["assertions"], r["completed"])
        result = f"{header} — FAIL: {'; '.join(fails)}" if fails else header
        out.append(f"| {kernel} | {commit} | {r['source'] or 'unknown'} | {r['label']} ({r['distro']}) | {r['date']} | {result} |")
    return "\n".join(out) + "\n"


HTML_PAGE_TEMPLATE = """<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>__TITLE__</title>
<style>
  body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; margin: 2em; color: #1a1a1a; }
  h1 { font-size: 1.3em; }
  .controls { margin-bottom: 1em; display: flex; gap: 2em; align-items: flex-start; flex-wrap: wrap; }
  .controls fieldset { border: 1px solid #ccc; border-radius: 6px; padding: 0.4em 1em; }
  .controls legend { font-size: 0.85em; color: #555; padding: 0 0.4em; }
  .controls label { font-size: 0.9em; white-space: nowrap; }
  .controls .opt { display: flex; gap: 0.6em; align-items: baseline; margin: 2px 0; }
  .controls .bulk { margin: 0 0 4px 0; font-size: 0.8em; }
  .controls .bulk button { font-size: 0.95em; padding: 1px 8px; cursor: pointer; }
  .controls a.only { font-size: 0.75em; color: #06c; text-decoration: none; cursor: pointer; }
  .controls a.only:hover { text-decoration: underline; }
  #search { padding: 4px 8px; font-size: 0.9em; }
  table { border-collapse: collapse; width: 100%; }
  th, td { border: 1px solid #ccc; padding: 6px 10px; text-align: left; vertical-align: top; font-size: 0.9em; }
  th { background: #f5f5f5; cursor: pointer; user-select: none; white-space: nowrap; }
  th.sorted-asc::after { content: " \\25B2"; }
  th.sorted-desc::after { content: " \\25BC"; }
  ul { margin: 4px 0 0 0; padding-left: 1.2em; }
  tr.row-hidden { display: none; }
  #count { font-size: 0.85em; color: #555; margin-bottom: 0.5em; }
  nav.pager { margin: 0 0 1em 0; font-size: 0.9em; display: flex; gap: 1em; flex-wrap: wrap; }
  nav.pager a { color: #06c; text-decoration: none; }
  nav.pager a:hover { text-decoration: underline; }
  nav.pager .cur { font-weight: bold; }
  @media (max-width: 700px) { body { margin: 0.8em; } th, td { padding: 4px 6px; } }
</style>
</head>
<body>
<h1>__TITLE__</h1>
__NAV__
<div class="controls">
  <fieldset>
    <legend>Run type</legend>
    <div class="bulk"><button type="button" data-group="label" data-action="all">All</button> <button type="button" data-group="label" data-action="none">None</button></div>
    __LABEL_CHECKBOXES__
  </fieldset>
  <fieldset>
    <legend>Result</legend>
    <div class="bulk"><button type="button" data-group="status" data-action="all">All</button> <button type="button" data-group="status" data-action="none">None</button></div>
    <div class="opt"><label><input type="checkbox" class="status-filter" value="pass" checked> Pass</label> <a class="only" data-group="status">only</a></div>
    <div class="opt"><label><input type="checkbox" class="status-filter" value="fail" checked> Fail</label> <a class="only" data-group="status">only</a></div>
    <div class="opt"><label><input type="checkbox" class="status-filter" value="incomplete" checked> Incomplete</label> <a class="only" data-group="status">only</a></div>
  </fieldset>
  <fieldset>
    <legend>Search (kernel / commit / branch)</legend>
    <input id="search" type="text" placeholder="filter...">
  </fieldset>
</div>
<div id="count"></div>
<table id="summary">
<thead>
<tr>
  <th data-key="kernel">Kernel</th>
  <th data-key="commit">mattx commit</th>
  <th data-key="branch">Branch</th>
  <th data-key="label">Label</th>
  <th data-key="date">Date</th>
  <th data-key="status">Result</th>
</tr>
</thead>
<tbody>
__ROWS__
</tbody>
</table>
<script>
(function() {
  var table = document.getElementById('summary');
  var tbody = table.tBodies[0];
  var headers = Array.prototype.slice.call(table.querySelectorAll('th[data-key]'));

  function getRows() { return Array.prototype.slice.call(tbody.rows); }

  function applySort(key, dir) {
    var rows = getRows();
    rows.sort(function(a, b) {
      var av = a.getAttribute('data-' + key) || '';
      var bv = b.getAttribute('data-' + key) || '';
      if (av < bv) return -1 * dir;
      if (av > bv) return 1 * dir;
      return 0;
    });
    rows.forEach(function(r) { tbody.appendChild(r); });
    headers.forEach(function(h) { h.classList.remove('sorted-asc', 'sorted-desc'); });
    headers.filter(function(h) { return h.getAttribute('data-key') === key; })
      .forEach(function(h) { h.classList.add(dir === 1 ? 'sorted-asc' : 'sorted-desc'); });
  }

  var sortState = { key: null, dir: 1 };
  headers.forEach(function(h) {
    h.addEventListener('click', function() {
      var key = h.getAttribute('data-key');
      sortState.dir = (sortState.key === key) ? -sortState.dir : -1;
      sortState.key = key;
      applySort(key, sortState.dir);
    });
  });

  // Default view: most recent run first.
  sortState.key = 'date'; sortState.dir = -1;
  applySort('date', -1);

  function applyFilters() {
    var activeLabels = Array.prototype.map.call(
      document.querySelectorAll('.label-filter:checked'), function(cb) { return cb.value; }
    );
    var activeStatuses = Array.prototype.map.call(
      document.querySelectorAll('.status-filter:checked'), function(cb) { return cb.value; }
    );
    var search = document.getElementById('search').value.trim().toLowerCase();
    var visible = 0;
    getRows().forEach(function(row) {
      var label = row.getAttribute('data-label');
      var status = row.getAttribute('data-status');
      var haystack = (row.getAttribute('data-kernel') + ' ' + row.getAttribute('data-commit') + ' ' + row.getAttribute('data-branch')).toLowerCase();
      var show = activeLabels.indexOf(label) !== -1 &&
                 activeStatuses.indexOf(status) !== -1 &&
                 (search === '' || haystack.indexOf(search) !== -1);
      row.classList.toggle('row-hidden', !show);
      if (show) visible++;
    });
    document.getElementById('count').textContent = visible + ' / ' + getRows().length + ' runs shown';
  }

  Array.prototype.forEach.call(document.querySelectorAll('.label-filter, .status-filter'), function(cb) {
    cb.addEventListener('change', applyFilters);
  });
  document.getElementById('search').addEventListener('input', applyFilters);
  // A link like .../#q=fix/mattxfs shows the table already filtered (for pointing at specific runs)
  var m = /[#&]q=([^&]*)/.exec(location.hash);
  if (m) { document.getElementById('search').value = decodeURIComponent(m[1]); }

  // All / None buttons, and an "only" link next to each option: tick just that one.
  function groupBoxes(group) {
    return Array.prototype.slice.call(document.querySelectorAll('.' + group + '-filter'));
  }
  Array.prototype.forEach.call(document.querySelectorAll('.bulk button'), function(btn) {
    btn.addEventListener('click', function() {
      var on = btn.getAttribute('data-action') === 'all';
      groupBoxes(btn.getAttribute('data-group')).forEach(function(cb) { cb.checked = on; });
      applyFilters();
    });
  });
  Array.prototype.forEach.call(document.querySelectorAll('a.only'), function(a) {
    a.addEventListener('click', function(ev) {
      ev.preventDefault();
      var mine = a.parentNode.querySelector('input');
      groupBoxes(a.getAttribute('data-group')).forEach(function(cb) { cb.checked = (cb === mine); });
      applyFilters();
    });
  });

  applyFilters();
})();
</script>
</body>
</html>
"""


def render_html(reports, title="mattx test run summary", nav=""):
    """Self-contained, sortable, filterable page -- no external dependencies,
    works fine opened directly via file://. Default view sorts by date,
    most recent run first; click any column header to re-sort by it."""
    rows = []
    labels = sorted({r["label"] for r in reports})
    for r in sorted(reports, key=sort_key):
        kernel = escape(kernel_summary(r["kernels"]))
        commit = escape((r["commit"] or "unknown")[:12])
        commit_cell = commit
        _url = commit_url(r["source"], r["commit"])
        if _url:
            commit_cell = f'<a href="{escape(_url)}">{commit}</a>'
        branch = escape(r["source"] or "unknown")
        label_raw = escape(r["label"])
        label_full = escape(f"{r['label']} ({r['distro']})")
        date = escape(r["date"])
        kind, header, fails = test_summary(r["assertions"], r["completed"])
        bg = {
            "pass": "#e6ffed",
            "fail": "#ffeef0",
            "incomplete": "#fff8e1",
        }[kind]
        if fails:
            fail_items = "".join(f"<li>{escape(f)}</li>" for f in fails)
            result_html = f"{escape(header)}<ul>{fail_items}</ul>"
        else:
            result_html = escape(header)
        rows.append(
            f'<tr data-kernel="{kernel}" data-commit="{commit}" data-branch="{branch}" data-label="{label_raw}" '
            f'data-date="{date}" data-status="{kind}" style="background:{bg}">'
            f"<td>{kernel}</td><td>{commit_cell}</td><td>{branch}</td><td>{label_full}</td><td>{date}</td>"
            f"<td>{result_html}</td></tr>"
        )

    label_checkboxes = "\n    ".join(
        f'<div class="opt"><label><input type="checkbox" class="label-filter" value="{escape(l)}" checked> {escape(l)}</label> <a class="only" data-group="label">only</a></div>'
        for l in labels
    )

    page = HTML_PAGE_TEMPLATE.replace("__LABEL_CHECKBOXES__", label_checkboxes)
    page = page.replace("__TITLE__", escape(title)).replace("__NAV__", nav)
    page = page.replace("__ROWS__", "\n".join(rows))
    return page


def render_paginated(reports, recent, page_size, archive_dir, index_out):
    """index.html = the newest <recent> runs (by date); the older ones go to <archive_dir>/page-N.html,
    <page_size> runs each, newest first, with prev/next links. Every page keeps the sorting and filters."""
    by_date = sorted(reports, key=lambda r: r["date"], reverse=True)
    head, tail = by_date[:recent], by_date[recent:]
    pages = [tail[i:i + page_size] for i in range(0, len(tail), page_size)]
    os.makedirs(archive_dir, exist_ok=True)
    for old in glob.glob(os.path.join(archive_dir, "page-*.html")):
        os.remove(old)                      # a shrinking archive must not leave stale pages behind
    arch = os.path.basename(os.path.normpath(archive_dir))

    def nav(cur, prefix_index, prefix_pages):
        links = [f'<a href="{prefix_index}index.html">Latest {recent} runs</a>' if cur != 0 else '<span class="cur">Latest %d runs</span>' % recent]
        for n in range(1, len(pages) + 1):
            links.append('<span class="cur">Archive %d</span>' % n if n == cur else f'<a href="{prefix_pages}page-{n}.html">Archive {n}</a>')
        total = f'<span>{len(reports)} runs in all, newest first; raw reports under runs/&lt;date&gt;/, data in <a href="{prefix_index}run-summary.json">run-summary.json</a></span>'
        return '<nav class="pager">' + " ".join(links) + " " + total + "</nav>"

    with open(index_out, "w") as f:
        f.write(render_html(head, "mattx test run summary", nav(0, "", f"{arch}/")))
    for n, chunk in enumerate(pages, 1):
        with open(os.path.join(archive_dir, f"page-{n}.html"), "w") as f:
            f.write(render_html(chunk, f"mattx test run summary, archive {n} of {len(pages)}", nav(n, "../", "")))
    print(f"wrote {index_out} ({len(head)} runs) and {len(pages)} archive page(s) in {archive_dir}", file=sys.stderr)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("reports", nargs="*", help="report .txt files (default: reports/*.txt)")
    ap.add_argument("--format", choices=["md", "html", "both"], default="md")
    ap.add_argument("--out", help="write to this file instead of stdout (with --format both, used as a base name)")
    ap.add_argument("--archive-dir", help="paginate: write the newest --recent runs to --out (html), the rest to DIR/page-N.html")
    ap.add_argument("--recent", type=int, default=20, help="runs kept on the index page when paginating (default 20)")
    ap.add_argument("--page-size", type=int, default=50, help="runs per archive page (default 50)")
    args = ap.parse_args()

    script_dir = os.path.dirname(os.path.abspath(__file__))
    default_dir = os.path.join(script_dir, "..", "reports")
    paths = args.reports or sorted(glob.glob(os.path.join(default_dir, "*.txt")))
    if not paths:
        print("no report files found", file=sys.stderr)
        sys.exit(1)

    reports = [parse_report(p) for p in paths]

    if args.archive_dir:
        if not args.out:
            ap.error("--archive-dir needs --out FILE (the index page)")
        render_paginated(reports, args.recent, args.page_size, args.archive_dir, args.out)
        return

    def write(text, suffix):
        if args.out:
            base = args.out
            if args.format == "both":
                root, _ = os.path.splitext(base)
                base = f"{root}.{suffix}"
            with open(base, "w") as f:
                f.write(text)
            print(f"wrote {base}", file=sys.stderr)
        else:
            print(text)

    if args.format in ("md", "both"):
        write(render_markdown(reports), "md")
    if args.format in ("html", "both"):
        write(render_html(reports), "html")


if __name__ == "__main__":
    main()
