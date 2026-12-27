#!/usr/bin/env node
/*
 * workflow-rules.js — the agent-checks `workflow-rules` check: six rules every
 * GitHub Actions workflow in the fleet keeps (_agent-guidance#754, owner
 * decision 7). A workflow the change adds or edits is refused when:
 *
 *   double-run    it runs on `pull_request` and on `push` with no branch
 *                 filter on push (no `branches`, or a wildcard in it), so a
 *                 push to a pull request's branch runs it twice;
 *   permissions   it has no top-level `permissions:`;
 *   pin           a `uses:` is neither a full 40-hex SHA nor a tag that
 *                 .github/workflows/actions.lock lists for this workflow. A
 *                 cross-repo reusable workflow takes a full SHA either way.
 *                 Local (`./`, `$/`) and `docker://` refs are not pins; refs to
 *                 Adam-S-Daniel/cms-platform stay on its release tag (the
 *                 fleet's one carve-out);
 *   run-expression  a step's `run:` holds a `${{ }}` expression: GitHub pastes
 *                 it into the script before the shell parses it and echoes the
 *                 rendered command to the log. Pass it through `env:`;
 *   required-check  a job that produces a required status check has a
 *                 `concurrency:` group (its own or the workflow's) or a
 *                 `timeout-minutes`, or its workflow filters `pull_request`,
 *                 `pull_request_target` or `merge_group` with `paths` or
 *                 `paths-ignore`. A cancelled run (a group, or a time limit)
 *                 can win the context, and a skipped one leaves it missing;
 *                 either blocks the merge. No time limit on a required check
 *                 is the owner's ruling on _agent-guidance#754 (decision 4).
 *   schedule      it adds a cron to `on: schedule` (one the base version of
 *                 the file does not have). The fleet's crons run on the AWS
 *                 workflow scheduler (aws-estate docs/scheduler.md), listed in
 *                 .github/scheduler.yml or .github/scheduler.d/, and the
 *                 workflow keeps only `workflow_dispatch`; a cron left in the
 *                 file also fires a second, late run. A repo on
 *                 KEEPS_GITHUB_CRON (aws-estate's EXCLUDED_REPOS) is exempt.
 *
 * Required checks are read from the rules in force on the default branch
 * (GET repos/<repo>/rules/branches/<default>, with GH_TOKEN, else
 * GITHUB_TOKEN). When that cannot be read, from the required_status_checks
 * rules in .github/rulesets/*.json at the head. When neither answers, the
 * required-check rule is not applied, and a NOTE says so.
 *
 * It also reports, never refuses, the audit's other findings on the same
 * files: a job with no `timeout-minutes` (unless it produces a required check,
 * which keeps none on purpose), a schedule on minute 0 or 30, and
 * `continue-on-error`.
 *
 * Managed by _agent-guidance (templates/agent-checks/). The sync overwrites
 * this file in every fleet repo, so change it there, not here.
 *
 * Run by .githooks/agent-checks in its `ci` event as:
 *   node workflow-rules.js --base <rev> --head <rev> --modules <node_modules dir>
 * It needs the `yaml` package (a real YAML parse, never a line scan), which the
 * runner installs from dated-phrasing/package-lock.json. Only the workflow
 * files the change touches (.github/workflows/*.yml|yaml) are read; with no
 * base, every workflow at the head.
 *
 * Output: one line per finding on stdout, `REFUSE <message>` or
 * `NOTE <message>`. Exit 0 when it ran, 2 when it could not start.
 *
 * Tests only: AGENT_CHECKS_WORKFLOW_RULES_API names a JSON file that answers
 * the API instead of the network, {"<path>": {"status": 200, "body": ...}},
 * any other path answering 404.
 */
"use strict";

const { execFileSync } = require("child_process");
const fs = require("fs");
const path = require("path");

const LOCKFILE = ".github/workflows/actions.lock";
const PR_EVENTS = ["pull_request", "pull_request_target", "merge_group"];
const EXPR = /\$\{\{[\s\S]*?\}\}/g;
// Repos whose crons stay in `on: schedule`: aws-estate's EXCLUDED_REPOS
// (scheduler/discovery.py) and repos.yml's `exclude:`. acsi-kit is cloned by
// adopters, and a clone has no scheduler to dispatch its runs.
const KEEPS_GITHUB_CRON = ["acsi-kit"];

function out(kind, msg) {
  process.stdout.write(`${kind} ${String(msg).replace(/[\r\n]+/g, " ")}\n`);
}

function args(argv) {
  const a = {};
  for (let i = 2; i < argv.length; i += 2) a[argv[i].replace(/^--/, "")] = argv[i + 1];
  return a;
}

function git(...a) {
  return execFileSync("git", a, { encoding: "utf8", maxBuffer: 64 * 1024 * 1024, stdio: ["ignore", "pipe", "ignore"] });
}

function isWorkflow(p) {
  return /^\.github\/workflows\/[^/]+\.ya?ml$/.test(p);
}

function blob(rev, file) {
  try {
    return git("cat-file", "blob", `${rev}:${file}`);
  } catch (e) {
    return null;
  }
}

function list(v) {
  if (v === undefined || v === null) return [];
  return Array.isArray(v) ? v : [v];
}

// The `on:` block as {event: config-or-{}}.
function triggers(doc) {
  const on = doc.on;
  if (typeof on === "string") return { [on]: {} };
  if (Array.isArray(on)) return Object.fromEntries(on.map((e) => [String(e), {}]));
  if (on && typeof on === "object") {
    return Object.fromEntries(Object.entries(on).map(([k, v]) => [k, v && typeof v === "object" ? v : {}]));
  }
  return {};
}

// The lockfile's map of workflow path -> Set of "owner/repo[/path]@tag", lowercased.
function lockAt(rev, YAML) {
  const text = blob(rev, LOCKFILE);
  if (text === null) return null;
  let doc;
  try {
    doc = YAML.parse(text);
  } catch (e) {
    return new Map();
  }
  const m = new Map();
  const wfs = (doc && doc.workflows) || {};
  for (const [wf, deps] of Object.entries(wfs)) {
    m.set(wf, new Set(list(deps).map((d) => String(d).toLowerCase())));
  }
  return m;
}

function pinProblem(u, kind, locked, hasLock) {
  if (typeof u !== "string" || u.startsWith("./") || u.startsWith("$/") || u.startsWith("docker://") || !u.includes("@")) return null;
  const at = u.lastIndexOf("@");
  const target = u.slice(0, at).toLowerCase();
  const ref = u.slice(at + 1);
  if (/^[0-9a-f]{40}$/.test(ref)) return null;
  const ownerRepo = target.split("/").slice(0, 2).join("/");
  if (ownerRepo === "adam-s-daniel/cms-platform") return null;
  if (kind === "reusable") return `${u} is a cross-repo reusable workflow on a tag; it takes a full 40-hex SHA`;
  if (locked && (locked.has(`${target}@${ref.toLowerCase()}`) || locked.has(`${ownerRepo}@${ref.toLowerCase()}`))) return null;
  return hasLock
    ? `${u} is on a tag that ${LOCKFILE} does not list for this workflow; run gh actions-lock --no-narrow and commit the lockfile`
    : `${u} is on a tag and this repo has no ${LOCKFILE}; pin it to the full 40-hex commit SHA`;
}

// Does required context `ctx` come from a job shown as `display`?
function produces(display, ctx) {
  if (display.includes("${{")) {
    const rx = new RegExp("^" + display.split(/\$\{\{[\s\S]*?\}\}/).map((p) => p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join(".*") + "( \\(.*\\)| / .*)?$");
    return rx.test(ctx);
  }
  return ctx === display || ctx.startsWith(display + " (") || ctx.startsWith(display + " / ");
}

function makeApi() {
  const fixture = process.env.AGENT_CHECKS_WORKFLOW_RULES_API;
  if (fixture) {
    const table = JSON.parse(fs.readFileSync(fixture, "utf8"));
    return async (p) => (table[p] ? { status: table[p].status, body: table[p].body } : { status: 404, body: null });
  }
  const base = (process.env.GITHUB_API_URL || "https://api.github.com").replace(/\/+$/, "");
  const token = process.env.GH_TOKEN || process.env.GITHUB_TOKEN || "";
  return async (p) => {
    const headers = { Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "agent-checks" };
    if (token) headers.Authorization = `Bearer ${token}`;
    try {
      const res = await fetch(base + p, { headers, signal: AbortSignal.timeout(20000) });
      return { status: res.status, body: res.status === 200 ? await res.json() : null };
    } catch (e) {
      return { status: 0, body: null };
    }
  };
}

function contextsOf(rules) {
  const s = new Set();
  for (const r of list(rules)) {
    if (!r || r.type !== "required_status_checks") continue;
    for (const c of list(r.parameters && r.parameters.required_status_checks)) {
      if (c && typeof c.context === "string") s.add(c.context);
    }
  }
  return s;
}

// The required contexts and where they came from, or null when unknown.
async function requiredChecks(head) {
  let ev = {};
  try {
    ev = process.env.GITHUB_EVENT_PATH ? JSON.parse(fs.readFileSync(process.env.GITHUB_EVENT_PATH, "utf8")) || {} : {};
  } catch (e) {
    ev = {};
  }
  // Both come from outside this script (the runner's env, the event file), so
  // each must look like what GitHub writes there before it reaches a URL.
  const repo = String(process.env.GITHUB_REPOSITORY || "");
  const branch = String((ev.repository && ev.repository.default_branch) || "");
  const repoOk = /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/.test(repo);
  const branchOk = /^[A-Za-z0-9._\/-]{1,255}$/.test(branch) && !branch.includes("..");
  if (repoOk && branchOk) {
    const p = `/repos/${repo.split("/").map(encodeURIComponent).join("/")}/rules/branches/${encodeURIComponent(branch)}`;
    const { status, body } = await makeApi()(p);
    if (status === 200 && Array.isArray(body)) return { set: contextsOf(body), from: `the rules on ${branch}` };
  }
  let files = [];
  try {
    files = git("ls-tree", "-r", "-z", "--name-only", head, "--", ".github/rulesets/").split("\0").filter((f) => /\.json$/.test(f));
  } catch (e) {
    files = [];
  }
  const s = new Set();
  let read = 0;
  for (const f of files) {
    try {
      const doc = JSON.parse(blob(head, f) || "null");
      for (const c of contextsOf(doc && doc.rules)) s.add(c);
      read++;
    } catch (e) {
      /* an unreadable ruleset file is no answer */
    }
  }
  return read ? { set: s, from: ".github/rulesets/" } : null;
}

// The repository's name: GITHUB_REPOSITORY in CI, else the origin remote.
function repoName() {
  let r = String(process.env.GITHUB_REPOSITORY || "");
  if (!r) {
    try {
      r = git("remote", "get-url", "origin").trim();
    } catch (e) {
      r = "";
    }
  }
  return r.replace(/\.git$/, "").split(/[/:]/).pop().toLowerCase();
}

// The crons of a workflow's `on: schedule`, as trimmed strings.
function cronsOf(doc) {
  const on = doc && typeof doc === "object" && !Array.isArray(doc) ? triggers(doc) : {};
  return list(on.schedule).map((s) => (s && typeof s.cron === "string" ? s.cron.trim() : "")).filter(Boolean);
}

function checkWorkflow(file, doc, lock, required, baseCrons, keepsCron) {
  const refuse = (rule, msg) => out("REFUSE", `${file}: ${msg} (workflow-rules: ${rule})`);
  const note = (msg) => out("NOTE", `${file}: ${msg}`);
  const on = triggers(doc);
  const jobs = doc.jobs && typeof doc.jobs === "object" ? doc.jobs : {};

  // double-run
  if ("pull_request" in on && "push" in on) {
    const push = on.push;
    const branches = list(push.branches).map(String);
    const tagsOnly = !branches.length && !("branches-ignore" in push) && ("tags" in push || "tags-ignore" in push);
    if (!tagsOnly && (!branches.length || branches.some((b) => /[*?[]/.test(b)))) {
      refuse("double-run", `it runs on pull_request and on push with ${branches.length ? `push.branches ${JSON.stringify(branches)}` : "no push.branches filter"}, so a push to a pull request's branch runs it twice. Restrict push to the default branch (branches: [main]).`);
    }
  }

  // permissions
  if (!Object.prototype.hasOwnProperty.call(doc, "permissions")) {
    refuse("permissions", "it has no top-level permissions:, so its token falls back to the repository default. Add one (usually permissions: {contents: read}) and widen it per job where a job needs more.");
  }

  const locked = lock ? lock.get(file) : null;
  const filtered = PR_EVENTS.filter((e) => e in on && ("paths" in on[e] || "paths-ignore" in on[e]));
  for (const [id, job] of Object.entries(jobs)) {
    if (!job || typeof job !== "object") continue;
    const steps = list(job.steps).filter((s) => s && typeof s === "object");

    // pin
    const refs = steps.filter((s) => typeof s.uses === "string").map((s) => [s.uses, "step"]);
    if (typeof job.uses === "string") refs.push([job.uses, "reusable"]);
    for (const [u, kind] of refs) {
      const why = pinProblem(u, kind, locked, lock !== null);
      if (why) refuse("pin", `job ${id}: ${why}.`);
    }

    // run-expression
    steps.forEach((s, i) => {
      if (typeof s.run !== "string") return;
      for (const m of s.run.match(EXPR) || []) {
        refuse("run-expression", `job ${id} step ${s.name || s.id || i + 1}: ${m} sits inside run:, where GitHub pastes its value into the script before the shell parses it and echoes it to the log. Pass it through the step's env: (NAME: ${m}) and read "$NAME".`);
      }
    });

    // required-check
    const display = String(job.name !== undefined ? job.name : id);
    const hits = required ? [...required.set].filter((c) => produces(display, c)) : [];
    if (required) {
      if (hits.length) {
        if (job.concurrency !== undefined || doc.concurrency !== undefined) {
          refuse("required-check", `job ${id} produces the required check ${hits.join(", ")} and has a concurrency group (${job.concurrency !== undefined ? "its own" : "the workflow's"}); a cancelled run can win that context and block the merge for good. Remove the group, or make the triggers of runs that can share a head sha disjoint.`);
        }
        if (job["timeout-minutes"] !== undefined) {
          refuse("required-check", `job ${id} produces the required check ${hits.join(", ")} and has timeout-minutes: ${job["timeout-minutes"]}; a job its limit stops reports cancelled, and a cancelled required context blocks the merge until someone re-runs it. Required checks keep no time limit; put limits on the jobs it waits on instead.`);
        }
        if (filtered.length) {
          refuse("required-check", `job ${id} produces the required check ${hits.join(", ")}, but ${filtered.join(", ")} filters on paths, so a pull request outside them leaves the check missing and blocks the merge. Keep the trigger broad and gate the steps on an early salient-change step instead.`);
        }
      }
    }

    // reported only
    // A required check keeps no limit (the owner's correction on
    // _agent-guidance#754): a job its limit stops reports cancelled, and a
    // cancelled required context blocks the merge.
    if (typeof job.uses !== "string" && job["timeout-minutes"] === undefined && !hits.length) {
      note(`job ${id} has no timeout-minutes, so a hang holds a runner for 6 hours (reported, not refused).`);
    }
    const coe = (job["continue-on-error"] ? 1 : 0) + steps.filter((s) => s["continue-on-error"]).length;
    if (coe) note(`job ${id} has ${coe} continue-on-error setting(s); confirm a later step reads each outcome (reported, not refused).`);
  }
  // schedule
  if (!keepsCron) {
    const added = cronsOf(doc).filter((c) => !baseCrons.has(c));
    if (added.length) {
      refuse("schedule", `it adds ${added.map((c) => `cron "${c}"`).join(", ")} to on: schedule. The fleet's crons run on the AWS workflow scheduler (aws-estate docs/scheduler.md): list the schedule under this workflow's file name in .github/scheduler.yml (or a file in .github/scheduler.d/), in exactly this form: ${path.basename(file)}: {schedules: [${added.map((c) => `{cron: "${c}"}`).join(", ")}]}. Keep a workflow_dispatch trigger and leave on: schedule out, or GitHub also starts a second, late run.`);
    }
  }
  for (const s of list(on.schedule)) {
    const cron = s && typeof s.cron === "string" ? s.cron.trim().split(/\s+/)[0] : "";
    if (cron === "0" || cron === "30") note(`schedule "${s.cron}" fires on minute ${cron}, when GitHub's scheduler is busiest; an odd minute is delivered more reliably (reported, not refused).`);
  }
}

async function main() {
  const a = args(process.argv);
  let YAML;
  try {
    YAML = require(path.join(a.modules || "", "yaml"));
  } catch (e) {
    process.stderr.write("workflow-rules: the yaml package could not be loaded\n");
    return 2;
  }
  const head = a.head;
  let base = "";
  try {
    base = a.base ? git("merge-base", a.base, head).trim() : "";
  } catch (e) {
    base = "";
  }
  const changed = base
    ? git("diff", "--name-only", "-z", "--diff-filter=d", base, head).split("\0").filter(Boolean)
    : git("ls-tree", "-r", "-z", "--name-only", head).split("\0").filter(Boolean);
  const files = changed.filter(isWorkflow);
  if (!files.length) return 0;

  const lock = lockAt(head, YAML);
  const keepsCron = KEEPS_GITHUB_CRON.includes(repoName());
  const required = await requiredChecks(head);
  if (!required) {
    out("NOTE", "the required checks could not be read (neither the branch rules API nor .github/rulesets/*.json answered), so the required-check rule (no concurrency group, no paths filter) was not applied.");
  }
  for (const file of files) {
    const text = blob(head, file);
    if (text === null) continue;
    let doc;
    try {
      const d = YAML.parseDocument(text);
      if (d.errors && d.errors.length) throw new Error("parse");
      doc = d.toJS();
    } catch (e) {
      out("REFUSE", `${file}: it is not valid YAML, so its workflow rules could not be checked. Fix the file so it parses. (workflow-rules: parse)`);
      continue;
    }
    if (!doc || typeof doc !== "object" || Array.isArray(doc)) continue;
    let baseCrons = new Set();
    const before = base ? blob(base, file) : null;
    if (before !== null) {
      try {
        baseCrons = new Set(cronsOf(YAML.parse(before)));
      } catch (e) {
        baseCrons = new Set();
      }
    }
    checkWorkflow(file, doc, lock, required, baseCrons, keepsCron);
  }
  return 0;
}

main().then(
  (code) => process.exit(code),
  (e) => {
    process.stderr.write(`workflow-rules: ${e && e.message ? e.message.split("\n")[0] : "failed"}\n`);
    process.exit(2);
  }
);
