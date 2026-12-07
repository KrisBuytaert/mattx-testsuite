# CDEvents and cdviz in the MattX test suite

How a MattX test run turns into events, how those events reach a dashboard, what that buys us, and how to
set it up (locally in five minutes, or the way it is deployed on the lab).

Repo links point at the public repo: <https://github.com/KrisBuytaert/mattx-testsuite> (branch `master`).
The lab deployment (Puppet, OpenTofu) lives in internal repos; those parts are described by file path and
quoted inline, not linked.

---

## 1. The idea in one minute

The MattX suite runs on real VMs (Alma, Debian, Ubuntu, Fedora; several kernels) and produces a plain-text
transcript per run. A transcript is good for a human reading one failure, and poor at answering questions like:

* Which suite has been flaky on kernel 6.12 over the last month?
* Which commit made `dsm` go red, and in which CI run?
* How long does each check take, and is it getting slower?

So every run is also emitted as **[CDEvents](https://cdevents.dev/)**, the CNCF/CDF vendor-neutral event format for
CI/CD ("a test suite run finished with outcome *fail*, reason ..."). A
**[cdviz-collector](https://github.com/cdviz-dev/cdviz-collector)** receives them and stores them in PostgreSQL,
and **Grafana** shows the **[cdviz dashboards](https://github.com/cdviz-dev/cdviz)** on top.

Why events and not "just parse the logs in Grafana":

* **One standard vocabulary.** `testSuiteRun`, `testCaseRun`, `pipelineRun` mean the same thing for every tool;
  any CDEvents-aware tool can consume them, not just our dashboards.
* **Decoupled.** The test code knows nothing about Grafana or Postgres. It POSTs JSON; swap the backend freely.
* **Validated at the door.** The collector rejects anything that is not spec-valid CDEvents (HTTP 400), so
  bad data does not silently rot in the database.
* **Idempotent.** Event ids are deterministic, so re-sending a run is harmless.
* **Failure-proof for CI.** If the collector is down, the job does not fail; the next publish retries.

## 2. Architecture

```
 Forgejo runner (VM host)
 +---------------------------------------------------------------+
 |  make test-alma ...                                           |
 |    scripts/lib.sh  auto_report_wrap                           |
 |      reports/<suite>-<distro>-<ts>.txt     transcript         |
 |      reports/<suite>-<distro>-<ts>.times   per-check epochs   |
 |      reports/<suite>-<distro>-<ts>.json    mattx-test-run/1   |  <- scripts/report-to-json.py
 |                                                               |
 |  scripts/publish-pages.sh                                     |
 |    scripts/send-cdevents.sh                                   |
 |      scripts/emit-cdevents.py  --post $CDVIZ_URL              |  <- JSON -> CDEvents
 |    (same events also as <name>.cdevents.ndjson on Pages)      |
 +-------------------------------+-------------------------------+
                                 | POST /webhook/cdevents
                                 | X-Api-Key: ...
                                 v
                    +---------------------------+
                    |  cdviz-collector          |   validates against the CDEvents spec
                    +-------------+-------------+
                                  | SQL insert
                                  v
                    +---------------------------+        +----------------------------+
                    |  PostgreSQL (cdviz DB)    | <------|  Grafana + cdviz dashboards |
                    +---------------------------+  read  +----------------------------+
                                  ^
                                  | POST /webhook/forgejo   (lab only, second source)
                    Forgejo workflow_run_* / workflow_job_* webhooks
                    -> VRL transformer -> pipelineRun / taskRun events
```

There are **two independent event sources** feeding the same collector:

| Source | What it says | Emitted by |
|---|---|---|
| **The test suite** (`/webhook/cdevents`) | rich *test* events: suites, individual checks, outcomes, reasons, kernel, glibc, mattx commit | this repo: `scripts/emit-cdevents.py` |
| **Forgejo itself** (`/webhook/forgejo`, lab only) | generic *CI* events: workflow run/job started and finished | Forgejo webhooks, translated by a VRL transformer in the collector |

The mattx repos are deliberately excluded from the generic Forgejo hook (they emit their own, richer
events); the other repos (`build-*`, `puppetry`, ...) use the generic hook.

## 3. What gets emitted

One test run (= one transcript = one *suite run*) produces:

| CDEvent type | When | Notable fields |
|---|---|---|
| `dev.cdevents.testsuiterun.started.0.2.0` / `.finished.0.2.0` | once per run | `outcome` pass/fail/error, `reason` (e.g. `2 of 31 checks failed: dsm-4; dsm-9`) |
| `dev.cdevents.testcaserun.started.0.2.0` / `.finished.0.2.0` | once per `[PASS]`/`[FAIL]` line | `testCase.name`, `outcome`, failing line as `reason`, per-check timing |
| `dev.cdevents.testoutput.published.0.2.0` | once per run | `uri` = link to the scrubbed transcript on GitHub Pages |
| `dev.cdevents.pipelinerun.started/finished.0.2.0` | once per *CI run* (only for runs that came from CI) | links all suite runs of that CI run; `outcome` success/failure/error, `url` of the Forgejo run |
| `dev.cdevents.artifact.published.0.2.0` | once per MattX commit tested by a CI run | `subject.id` = `pkg:github/<owner>/<repo>@<commit>`; stamped with the commit's own time (section 3.1) |
| `dev.cdevents.service.deployed.0.2.0` | once per CI run and environment | the MattX build running on that environment's cluster; `artifactId` points at the artifact above |
| `dev.cdevents.service.rolledback.0.2.0` | same subject, only if that CI run had a failing suite on that environment (minus `ci/known-failures.txt`) | "change failure" for the DORA view |

Not emitted by us, but in the same database (the Forgejo webhooks of other repos, e.g. `vox/puppetry`):
`pipelinerun started/finished/queued` and `taskrun started/finished`. Section 5.2 describes that path.

Every event also carries `customData` with the context a dashboard wants to slice by: mattx commit / source /
branch, distro, kernel(s), glibc, suite, CI run URL. The "environment" a run belongs to is `<distro>-<kernel
series>`, e.g. `alma-6.12`.

Spec: CDEvents 0.4 testing events, `context.version` `0.4.1`. They validate against the
[cdevents/spec](https://github.com/cdevents/spec) JSON schemas.

A trimmed `testSuiteRun finished` event, to make it concrete:

```json
{
  "context": {
    "version": "0.4.1",
    "id": "<uuid5 of subject id + type>",
    "source": "/mattx-testsuite",
    "type": "dev.cdevents.testsuiterun.finished.0.2.0",
    "timestamp": "2026-10-25T10:42:17Z"
  },
  "subject": {
    "id": "/mattx-testsuite/run-tests-alma-20261025-100000",
    "type": "testSuiteRun",
    "content": {
      "environment": { "id": "alma-6.12" },
      "testSuite": { "id": "/mattx-testsuite/suite/run-tests", "name": "run-tests" },
      "outcome": "fail",
      "reason": "1 of 31 checks failed: mpi-3",
      "severity": "high"
    }
  },
  "customData": {
    "mattx": { "commit": "abc1234", "branch": "master" },
    "environment": { "distro": "alma", "kernel": "6.12.0-124.el10", "glibc": "2.39" },
    "suite": "run-tests",
    "ci": { "run_url": "https://forgejo.lab.kribu.be/vox/mattx-testsuite/actions/runs/7" }
  },
  "customDataContentType": "application/json"
}
```

### 3.1 The DORA events

The stock `DORA Metrics` dashboard reads three kinds of events that a plain test run does not produce, so
`emit-cdevents.py` derives them **per CI run and environment** (`dora_events()`):

| DORA metric | Event(s) it reads | What it means for MattX |
|---|---|---|
| Deployment frequency | `service deployed` (environment id from `environment.id`) | a CI run deployed a MattX build to that cluster (`make upgrade-*`) |
| Lead time (artifact to deploy) | `artifact published` joined to `service deployed` on `artifactId` | MattX commit time to "running and tested on the cluster" |
| Change failure rate | `service rolledback` / `service deployed` | share of CI runs where a suite went red |
| Time to restore | the `incident` table | **not available**: we have no incident source |

Choices that shape the numbers, so they are written down here and not hidden in code:

* **Deploy time** is the start of the first suite run of that environment in the CI run (the deploy happens just
  before it). We do not measure the deploy step itself.
* **Commit time** comes from a local clone (`MATTX_GIT_DIRS=dir:dir`) or the GitHub API (`GITHUB_TOKEN` raises the
  60 requests/hour limit), cached in `reports/.commit-times.json`. If it cannot be found there is no artifact event
  and no lead time for that commit.
* **A change failed** when a suite run of that CI run and environment has outcome `fail` or `error` and the suite is
  not listed in `ci/known-failures.txt` (today `eessi-tensorflow`, the MAX_VMAS refusal, mattx#86). Failing checks
  in listed suites still show in the test dashboards. Empty the file to count everything.
* **Not counted:** deploys that broke before any suite ran leave no events (beads `test-1y9`), so the failure
  rate is understated until that is fixed. Manual runs (no CI run URL) emit no DORA events.
* `deployed` and `rolledback` share the subject id `/mattx-testsuite/mattx/<environment>/<ci run id>`, so
  the `cdviz.service` view shows one row per deployment with `deployed_at` and, if it failed, `rolledback_at`.
* A CI run's long (EESSI) suites arrive later than its fast suites. The emitter recomputes the CI run from all its
  reports each time, so a late failing suite adds the `rolledback` event then.

## 4. The pieces, with exact locations

All paths relative to the repo root,
[`KrisBuytaert/mattx-testsuite`](https://github.com/KrisBuytaert/mattx-testsuite).

### 4.1 Step 1: the transcript becomes JSON

| | |
|---|---|
| Hook | [`scripts/lib.sh`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/scripts/lib.sh) `auto_report_wrap` |
| Converter | [`scripts/report-to-json.py`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/scripts/report-to-json.py) |
| Output | `reports/<label>-<distro>-<YYYYMMDD-HHMMSS>.json`, schema `mattx-test-run/1` |

`auto_report_wrap` tees every suite's output into `reports/*.txt` and, for each `[PASS]`/`[FAIL]` line, appends
`epoch<TAB>line` to a `.times` sidecar. That is where per-check timestamps and durations come from; the
transcript itself has no timing. After the suite finishes it calls `report-to-json.py`, which writes:

```json
{
  "schema": "mattx-test-run/1",
  "id": "run-tests-alma-20261025-100000",
  "suite": "run-tests", "distro": "alma",
  "outcome": "fail",
  "counts": { "total": 31, "passed": 30, "failed": 1 },
  "mattx": { "commit": "abc1234", "source": "...@master", "branch": "master" },
  "environment": { "kernel": "6.12.0-124.el10", "kernels": {"n1": "..."}, "glibc": {"n1": "2.39"} },
  "ci": { "run_url": "https://forgejo.lab.kribu.be/vox/mattx-testsuite/actions/runs/7", "run_id": "42", "run_number": "7", "workflow": "mattx-ci" },
  "cases": [ { "id": "mpi-3", "name": "counting continued ...", "outcome": "fail", "finished": "2026-10-25T10:12:01Z", "duration_s": 4.2 } ]
}
```

Outcome rules: any failed check => `fail`; no failures but no final `Results:` tally (killed, crashed) => `error`;
otherwise `pass`. A case id is the text before the first `:` (`mpi-3: counting ...` => `mpi-3`).

The CI run link is built from the runner environment. Two settings matter, both documented in the script:

* `GITHUB_REPOSITORY`, `GITHUB_RUN_ID`, `GITHUB_RUN_NUMBER`, `GITHUB_WORKFLOW` are provided by the Forgejo runner.
* `CDVIZ_FORGE_URL` (default `https://forgejo.lab.kribu.be`): the **public** Forgejo URL. The runner's own
  `GITHUB_SERVER_URL` is the internal `http://127.0.0.1:3020`, which is useless as a link.

### 4.2 Step 2: JSON becomes CDEvents

[`scripts/emit-cdevents.py`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/scripts/emit-cdevents.py)
is a stand-alone Python 3 script (stdlib only).

```bash
# dry run: print the events
scripts/emit-cdevents.py reports/run-tests-alma-20261025-100000.json

# write them to a file (this is what ends up on GitHub Pages)
scripts/emit-cdevents.py reports/X.json --ndjson X.cdevents.ndjson --report-url-base https://krisbuytaert.be/mattx-test-reports/runs

# send them to a collector
CDVIZ_API_KEY=... scripts/emit-cdevents.py reports/X.json --post https://cdviz.lab.kribu.be/webhook/cdevents
```

Options worth knowing:

| Option / env | Purpose |
|---|---|
| `--post URL` | POST each event; header `X-Api-Key` from `$CDVIZ_API_KEY` (`--api-key-env` to change the variable) |
| `--ndjson FILE` | append events, one per line |
| `--report-url-base URL` | also emit `testOutput.published` pointing at the transcript |
| `--siblings DIR` | compute the CI-run `pipelineRun` from *all* JSONs in `DIR` with the same `ci.run_url` |
| `CDVIZ_RESOLVE=name=ip` | connect to `ip` for host `name` (a stand-in for an `/etc/hosts` line when DNS is not ready; TLS still checks the real name) |

Design details that make the data behave:

* **Deterministic ids**: `uuid5(namespace, subject id | event type)`. Re-sending changes nothing.
* **`pipelineRun` is re-sent**: one CI run produces several suite runs over time; each time, `pipelineRun
  finished` is re-sent with a newer timestamp and cdviz keeps the latest, so the pipeline's outcome and end
  time grow as suites arrive. Suite and case events link to their pipeline via `customData.links`.
* **Failures carry a reason**: the failing check's line, so a dashboard row explains itself.

### 4.3 Step 3: sending, with state

[`scripts/send-cdevents.sh`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/scripts/send-cdevents.sh),
called from
[`scripts/publish-pages.sh`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/scripts/publish-pages.sh)
(`scripts/send-cdevents.sh || true`).

| Env | Meaning |
|---|---|
| `CDVIZ_URL` | collector endpoint, e.g. `https://cdviz.lab.kribu.be/webhook/cdevents`. **Unset = the step is skipped.** |
| `CDVIZ_API_KEY` | value for the `X-Api-Key` header; never printed |
| `CDVIZ_REPORT_URL_BASE` | Pages base for the transcript links (default `https://krisbuytaert.be/mattx-test-reports/runs`) |
| `CDVIZ_BACKFILL=1` | on the very first run, also send already-existing reports |

Behaviour:

* State file: `reports/.cdevents-sent` (one report name per line).
* **First run only marks existing reports as sent**; it does not replay months of history unless
  `CDVIZ_BACKFILL=1`.
* A run still being written (not completed and nothing failed yet) is left for the next call.
* A failed POST is not recorded as sent, so the next publish retries; it never fails the CI job.

### 4.4 Step 4: wiring into CI

The two workflows
[`.forgejo/workflows/mattx-ci.yml`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/.forgejo/workflows/mattx-ci.yml)
and
[`.forgejo/workflows/mattx-ci-other-distros.yml`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/.forgejo/workflows/mattx-ci-other-distros.yml)
have a "Publish reports" step per job. The only cdviz-specific part is two optional repo secrets:

```yaml
      - name: Publish reports (functional)
        if: always()
        # CDVIZ_* are optional repo secrets: unset = the CDEvents step is skipped (scripts/send-cdevents.sh)
        env:
          CDVIZ_URL: ${{ secrets.CDVIZ_URL }}
          CDVIZ_API_KEY: ${{ secrets.CDVIZ_API_KEY }}
        run: cd "$H" && scripts/publish-pages.sh
```

Set them in Forgejo: repo **Settings -> Actions -> Secrets**:

| Secret | Value |
|---|---|
| `CDVIZ_URL` | `https://cdviz.lab.kribu.be/webhook/cdevents` |
| `CDVIZ_API_KEY` | the collector's `X-Api-Key` (see 5.2) |

`if: always()` matters: a red run is exactly the one you want in the dashboard.

## 5. Setting up the receiving side

### 5.1 Try it locally (recommended first)

[`ci/cdviz-dev/compose.yaml`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/ci/cdviz-dev/compose.yaml)
and [`ci/cdviz-dev/collector.toml`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/ci/cdviz-dev/collector.toml)
are a throwaway, localhost-only stack: Timescale/Postgres + DB migrations + collector + Grafana with the cdviz dashboards.

```bash
git clone https://github.com/cdviz-dev/cdviz.git /home/src/cdviz     # dashboards + datasource provisioning
cd mattx-testsuite
CDVIZ_SRC=/home/src/cdviz podman-compose -f ci/cdviz-dev/compose.yaml -p cdvizdev up -d

# Grafana  http://127.0.0.1:13000   (anonymous admin)
# Collector http://127.0.0.1:18090

CDVIZ_BACKFILL=1 \
CDVIZ_URL=http://127.0.0.1:18090/webhook/cdevents \
CDVIZ_API_KEY=localdevkey-0123456789 \
scripts/send-cdevents.sh
```

The collector config is the heart of it, and is tiny:

```toml
# ci/cdviz-dev/collector.toml
[http]
host = "0.0.0.0"
port = 8090

[sinks.database]
enabled = true
type = "db"
url = "postgresql://cdviz:postgres-password@postgres:5432/cdviz"

[sources.cdevents]
enabled = true

[sources.cdevents.extractor]
type = "webhook"
id = "cdevents"

[sources.cdevents.extractor.headers]
"X-Api-Key" = { type = "equals", value = "localdevkey-0123456789", case_sensitive = true }
```

Read it as: *listen on 8090; accept webhooks at `/webhook/cdevents` only with the right key; write what
arrives into the database.* The `localdevkey` value is a local-only placeholder.

No collector at hand? Check the JSON and event code offline:
[`scripts/selftest-reporting.sh`](https://github.com/KrisBuytaert/mattx-testsuite/blob/master/scripts/selftest-reporting.sh)
builds a fixture report and asserts the generated events.

### 5.2 The lab deployment

On `fedora-lab`, deployed with Puppet and OpenTofu (internal repos, paths below are relative to those repos).
Decision record: `puppetry/docs/adr/0024-cdviz-plain-postgres.md`.

| Component | How it is deployed | Where |
|---|---|---|
| Node | three roles on one box, each independently placeable | `puppetry/manifests/nodes/fedora-lab.pp` (`role::cdviz_db`, `role::cdviz_collector`, `role::grafana`) |
| PostgreSQL | **plain PostgreSQL, no TimescaleDB, no containers**; upstream migrations with the three Timescale lines stripped plus a SQL compat layer (`last()`, `drop_chunks()`, `time_bucket`) | `puppetry/modules/internal/profile_cdviz_db`, RPM from `build-cdviz-db` |
| Collector | self-built RPM of upstream's static release; config rendered by Puppet | `puppetry/modules/internal/profile_cdviz_collector` (`templates/cdviz-collector.toml.epp`), RPM from `build-cdviz-collector` |
| Config on disk | `/etc/cdviz-collector/cdviz-collector.toml`, mode `0640 root:cdviz-collector` (holds the API key and DB password) | rendered by Puppet |
| TLS / URL | HAProxy fronts the collector as `https://cdviz.lab.kribu.be` | `profile_haproxy::haproxy_backend` in the collector profile |
| Grafana | Grafana 12.4.13 from rpm.grafana.com, panel plugins via `grafana-cli` (`volkovlabs-echarts/form/table-panel`, plus cdviz's unsigned `cdviz-executiontable-panel` from its release zip), upstream dashboards as an RPM, datasource provisioned read-only | `puppetry/modules/internal/profile_grafana`, RPM from `build-cdviz-grafana` |
| DB roles | `cdviz_owner` (owns), `cdviz_writer` (collector), `cdviz_reader` (Grafana) | `profile_cdviz_db` |
| Forgejo hooks | per-repo webhooks to `/webhook/forgejo` | `tofu-forgejo/cdviz_webhooks.tf`, `scripts/ensure-webhook.sh` |

Why plain Postgres: discrete events belong in a relational store; time-series aggregates belong in a TSDB
(Prometheus). Upstream only uses Timescale in a handful of places, so the build strips them and *fails* if any
other Timescale reference appears in a new upstream release, so an upstream change is a conscious decision.

The collector config the lab renders is the local one plus a second source for Forgejo's own webhooks:

```toml
[http]
host = "<bind ip>"
port = 8090

[sinks.database]
enabled = true
type = "db"
url = "postgresql://cdviz_writer:<password>@127.0.0.1:5432/cdviz"

# the MattX suite: POST /webhook/cdevents, header X-Api-Key
[sources.cdevents]
enabled = true
[sources.cdevents.extractor]
type = "webhook"
id = "cdevents"
[sources.cdevents.extractor.headers]
"X-Api-Key" = { type = "equals", value = "<api key>", case_sensitive = true }

# Forgejo workflow webhooks: POST /webhook/forgejo, "Authorization: Bearer <api key>"
[transformers]
forgejo = { type = "vrl", template_file = "/etc/cdviz-collector/transformers/forgejo.vrl" }

[sources.forgejo]
enabled = true
transformer_refs = ["forgejo"]
[sources.forgejo.extractor]
type = "webhook"
id = "forgejo"
headers_to_keep = ["x-forgejo-event", "x-forgejo-delivery"]
[sources.forgejo.extractor.headers]
"Authorization" = { type = "equals", value = "Bearer <api key>", case_sensitive = true }
```

The Forgejo transformer (`profile_cdviz_collector/files/transformers/forgejo.vrl`) maps `workflow_run_*` to
`pipelineRun` and `workflow_job_*` to `taskRun`: running => started, success/failure => finished, cancelled =>
finished with outcome `error` (the spec has no "cancelled"); waiting/blocked/skipped emit nothing.

Gotchas learned the hard way (from the ADR):

* The collector's webhook source hides headers from the transformer unless `headers_to_keep` lists them.
* Forgejo refuses webhooks to private addresses; the collector's hostname must be in Forgejo's
  `[webhook] ALLOWED_HOST_LIST` (Puppet: `profile_forgejo::webhook_allowed_hosts`).
* Collector 0.53.1 has no env-var/secret header rule, hence the key in a mode-0640 config file.
* Webhook hooks are created by script because the Forgejo tofu provider only knows the deprecated event names.

## 6. What you get

The collector fills the cdviz schema; the stock dashboards from
[`cdviz-dev/cdviz`](https://github.com/cdviz-dev/cdviz/tree/main/cdviz-grafana/dashboards) work unmodified:

| Dashboard (file in `cdviz-grafana/dashboards/`) | What it answers for us |
|---|---|
| `testsuiterun_executions.json` | every suite run: outcome, duration, environment, reason; filter by suite or `alma-6.12` |
| `testcaserun_executions.json` | every individual check: which fail most, which are slow |
| `pipelinerun_executions.json` | whole CI runs (ours and the generic Forgejo ones), with outcome and link to the run |
| `taskrun_executions.json` | Forgejo jobs |
| `cdevents_activity.json` | raw event stream; first place to look when "nothing shows up" |
| `dora_metrics.json` | deployment frequency, lead time, change failure rate (needs the events of section 3.1) and pipeline duration; filter by `environment`, e.g. `alma-6.12` |

Concrete wins over reading transcripts:

* **Trend per environment**: a kernel/distro combination going red shows as a pattern, not an anecdote.
* **Failure to cause in two clicks**: row -> `reason` (the failing check) -> `testOutput` link to the full
  transcript on GitHub Pages -> CI run URL in Forgejo.
* **Commit correlation**: the mattx commit/branch is on every event.
* **Reusable**: because it is CDEvents, any other consumer can read the same stream (or the `.cdevents.ndjson`
  files published next to each transcript on Pages) without touching our code.

### Screenshots

The lab Grafana needs no login, so these are taken with headless Chrome:
`google-chrome --headless=new --window-size=1600,1100 --virtual-time-budget=25000 --screenshot=out.png
"https://grafana.lab.kribu.be/d/<uid>/x?orgId=1&from=now-30d&to=now&kiosk"`. The "Latest 20 Executions" rows are
collapsed by default and cannot be opened that way. Suggested set:

| # | Page | URL |
|---|---|---|
| 1 | Test suite runs | `<grafana>/d/<uid>/testsuiterun-executions` |
| 2 | Test case runs, filtered to a failing suite | `<grafana>/d/<uid>/testcaserun-executions` |
| 3 | Pipeline runs | `<grafana>/d/<uid>/pipelinerun-executions` |
| 4 | Event activity | `<grafana>/d/<uid>/cdevents-activity` |
| 5 | A transcript on Pages (the `testOutput` link target) | <https://krisbuytaert.be/mattx-test-reports/> |

Dashboard uids are stable (`testsuiterun_executions`, `testcaserun_executions`, `pipelinerun_executions`,
`cdevents_activity`, `dora_metrics`). The images are in `docs/img/`:

![suite runs](img/lab-testsuiterun_executions.png)
![test case runs](img/lab-testcaserun_executions.png)
![event stream](img/lab-cdevents_activity.png)

## 6.1 Querying the events

Everything is in PostgreSQL, schema `cdviz`. Three ways to ask it questions, from easiest:

1. **Grafana Explore** (lab Grafana has no login): *Explore*, pick the datasource `cdviz-db`, switch the editor to
   *Code* and run SQL. The same SQL can go in a new panel of your own dashboard.
2. **The Grafana API**, for scripts (this is how the numbers in our notes were produced):

   ```bash
   curl -s -H 'Content-Type: application/json' https://grafana.lab.kribu.be/api/ds/query -d '{
     "queries":[{"refId":"A","datasource":{"uid":"cdviz-db","type":"grafana-postgresql-datasource"},
       "rawSql":"select subject, predicate, count(*) from cdviz.cdevents_lake group by 1,2 order by 1,2","format":"table"}],
     "from":"now-30d","to":"now"}'
   ```

   The reply has `results.A.frames[0].data.values` (one array per column).
3. **psql** against the database with the read-only role `cdviz_reader` (password in the Puppet-managed
   `/etc/grafana/secrets.env` on fedora-lab, as `CDVIZ_RO_POSTGRES_PASSWORD`; never paste it into issues or chat).

What is there:

| Relation | What it is |
|---|---|
| `cdviz.cdevents_lake` | **every event**, one row each: `timestamp`, `subject` (e.g. `testcaserun`), `predicate` (`finished`), `payload` (the full CDEvent as jsonb), `context_id`, `imported_at` |
| views `testsuiterun`, `testcaserun`, `pipelinerun`, `taskrun`, `service`, `artifact`, `build`, `incident`, `ticket` | one row per *subject* with the lifecycle folded in: `queued_at`, `started_at`, `finished_at`, `last_payload`; `pipelinerun` also has `outcome`; `service` has `deployed_at`, `rolledback_at`, ...; `artifact` has `published_at` |

Fields live inside `payload`: `payload -> 'subject' -> 'content' ->> 'outcome'`, the environment at
`payload -> 'subject' -> 'content' -> 'environment' ->> 'id'`, our context (commit, distro, kernel, CI run) at
`payload -> 'customData'`. Always filter on `$__timeFilter(timestamp)` in Grafana, or a `timestamp > now() - interval '30 days'`
in psql, because the lake is large (22 000+ test case events).

Examples:

```sql
-- how many events of each kind
select subject, predicate, count(*) from cdviz.cdevents_lake group by 1,2 order by 1,2;

-- the checks that fail most often in the last 30 days
select payload -> 'subject' -> 'content' -> 'testCase' ->> 'id' as check_id, count(*) as failures
from cdviz.cdevents_lake
where subject = 'testcaserun' and predicate = 'finished'
  and payload -> 'subject' -> 'content' ->> 'outcome' = 'fail'
  and timestamp > now() - interval '30 days'
group by 1 order by 2 desc limit 20;

-- suite failure rate per environment
select payload -> 'subject' -> 'content' -> 'environment' ->> 'id' as environment,
       round(100.0 * count(*) filter (where payload -> 'subject' -> 'content' ->> 'outcome' <> 'pass') / count(*), 1) as failed_pct,
       count(*) as runs
from cdviz.cdevents_lake
where subject = 'testsuiterun' and predicate = 'finished' and timestamp > now() - interval '30 days'
group by 1 order by 2 desc;

-- DORA: one row per MattX deployment, with the commit and whether it failed
select subject_id, deployed_at, rolledback_at is not null as failed,
       last_payload -> 'subject' -> 'content' ->> 'artifactId' as artifact
from cdviz.service where deployed_at > now() - interval '30 days' order by deployed_at desc;

-- the last CI runs and their outcome (ours and the other repos')
select subject_id, started_at, finished_at, outcome from cdviz.pipelinerun order by started_at desc nulls last limit 20;
```

## 7. Troubleshooting

| Symptom | Check |
|---|---|
| Nothing arrives | `CDVIZ_URL` unset => `[cdevents] CDVIZ_URL not set -- skipping` in the publish log |
| No DORA panels fill | the events only exist for CI runs after the DORA change; check `select * from cdviz.service` and that `reports/.commit-times.json` got filled (GitHub API limit) |
| Old runs missing | first run only marks them sent; `CDVIZ_BACKFILL=1` with `reports/.cdevents-sent` removed |
| `POST ...: HTTP 400` | the event is not spec-valid; run `emit-cdevents.py X.json` (dry run) and compare with the cdevents/spec schema; run `scripts/selftest-reporting.sh` |
| `HTTP 401/403/404` | wrong `X-Api-Key`, or the URL is not the `/webhook/cdevents` path |
| `HTTP 0` | cannot connect (DNS/TLS); try `CDVIZ_RESOLVE=cdviz.lab.kribu.be=<ip>` |
| A run is there twice | not possible by design: same run => same event ids |
| Run link in the dashboard is `127.0.0.1:3020` | `CDVIZ_FORGE_URL` unset on the runner that wrote the JSON |
| Re-send one run | delete its line in `reports/.cdevents-sent`, run `scripts/send-cdevents.sh` |

## 8. Where to read more

* In this repo: [`docs/ci.md`](ci.md) section 9 (short reference), `scripts/emit-cdevents.py` docstring.
* [CDEvents spec](https://github.com/cdevents/spec), [cdviz-collector](https://github.com/cdviz-dev/cdviz-collector),
  [cdviz](https://github.com/cdviz-dev/cdviz) (dashboards, DB schema), [cdviz docs](https://cdviz.dev/).
* Lab decision record (internal): `puppetry/docs/adr/0024-cdviz-plain-postgres.md`.
