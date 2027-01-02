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
 * required-check rule is not applied, and a NOTE says so. A job counts as the
 * producer when it can report that exact context on a pull request, not when it
 * only shares the name (see contextMatcher).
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
 * files the change touches (.github/workflows/*.yml|yaml) are checked; with no
 * base, every workflow at the head. The others are read to see who calls
 * whom, and one that calls or is called by a changed file keeps the
 * required-check rule too.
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

// Which required contexts does a job produce? Its name alone does not say
// (cms-platform#1426: a plain job `scan` was taken for the required
// `scan / scan`, which a job calling a reusable workflow produces). Three more
// things decide it:
//   - `name / inner` comes only from a job that calls a reusable workflow, and
//     `name (value)` only from one with a strategy;
//   - a workflow_call workflow's jobs report as `<calling job> / <job>`, so its
//     callers in this repo decide the prefix, and with none it produces nothing
//     here;
//   - a run reports on its own commit. Runs of the events below, and of a push
//     to the default branch alone, sit on that branch, never on a pull
//     request's head. An event not listed counts as able to reach one
//     (workflow_dispatch can: it runs on any branch).
const DEFAULT_BRANCH_EVENTS = new Set([
  "branch_protection_rule", "check_run", "check_suite", "delete", "discussion", "discussion_comment", "fork", "gollum",
  "issue_comment", "issues", "label", "milestone", "page_build", "public", "repository_dispatch", "schedule", "status",
  "watch", "workflow_run",
]);

function reachesPullRequest(doc, branch) {
  return Object.entries(triggers(doc)).some(([event, cfg]) => {
    if (event === "workflow_call" || DEFAULT_BRANCH_EVENTS.has(event)) return false;
    if (event !== "push") return true;
    const branches = list(cfg.branches).map(String);
    if (branches.length) return branches.some((b) => b !== branch);
    return "branches-ignore" in cfg || !("tags" in cfg || "tags-ignore" in cfg);
  });
}

function jobsOf(doc) {
  const jobs = doc && doc.jobs && typeof doc.jobs === "object" ? doc.jobs : {};
  return Object.entries(jobs).filter(([, job]) => job && typeof job === "object");
}

// A job's own part of its context, as regex source; an expression matches anything.
function shownAs(id, job) {
  const name = String(job.name !== undefined && job.name !== null ? job.name : id);
  const text = name.split(/\$\{\{[\s\S]*?\}\}/).map((p) => p.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join(".*");
  return text + (job.strategy !== undefined ? "(?: \\(.*\\))?" : "");
}

// `workflows` is a Map of path -> parsed document, every workflow at the head.
// Returns `produced` (file, id, job) -> the required contexts that job produces,
// and `linked` (files) -> the other workflows here that call them or that they
// call, at any depth: a change to one end decides what the other end reports.
function contextMatcher(workflows, required) {
  const repo = String(process.env.GITHUB_REPOSITORY || "").toLowerCase();
  const localCallee = (uses) => {
    const m = /^(?:\.|\$)\/(\.github\/workflows\/[^/@]+\.ya?ml)$/.exec(String(uses));
    return m ? m[1] : null;
  };
  // This repo's own workflow, called locally or by its full owner/repo path.
  const calls = (uses, file) => {
    if (typeof uses !== "string") return false;
    if (localCallee(uses) === file) return true;
    return repo !== "" && uses.toLowerCase().startsWith(`${repo}/${file.toLowerCase()}@`);
  };
  // What follows the job's own part: nothing for a job with steps, the called
  // workflow's jobs for a call. A callee this checkout does not hold may have
  // any job in it.
  const tail = (job, seen) => {
    if (typeof job.uses !== "string") return "";
    const callee = localCallee(job.uses);
    const inner = callee && !seen.includes(callee) ? jobsOf(workflows.get(callee)) : [];
    if (!inner.length) return " / .*";
    return ` / (?:${inner.map(([id, j]) => shownAs(id, j) + tail(j, [...seen, callee])).join("|")})`;
  };
  // What precedes it: "" when an event starts the workflow on a pull request's
  // head, and one prefix per job in this repo that calls it.
  const prefixes = (file, seen) => {
    const doc = workflows.get(file);
    const found = reachesPullRequest(doc, required.branch) ? [""] : [];
    if (!("workflow_call" in triggers(doc))) return found;
    for (const [caller, callerDoc] of workflows) {
      if (seen.includes(caller)) continue;
      for (const [id, job] of jobsOf(callerDoc)) {
        if (!calls(job.uses, file)) continue;
        for (const p of prefixes(caller, [...seen, caller])) found.push(`${p}${shownAs(id, job)} / `);
      }
    }
    return found;
  };
  const produced = (file, id, job) => {
    const rest = shownAs(id, job) + tail(job, [file]);
    const rxs = prefixes(file, [file]).map((p) => new RegExp(`^${p}${rest}$`));
    return [...required.set].filter((ctx) => rxs.some((rx) => rx.test(ctx)));
  };
  const linked = (files) => {
    const callsTo = (from, to) => jobsOf(workflows.get(from)).some(([, job]) => calls(job.uses, to));
    const reach = (next) => {
      const seen = new Set(files);
      for (const f of seen) for (const g of workflows.keys()) if (next(f, g)) seen.add(g);
      return seen;
    };
    // Up and down apart, so a callee's other callers are not pulled in.
    const all = new Set([...reach((f, g) => callsTo(g, f)), ...reach(callsTo)]);
    return [...all].filter((f) => !files.includes(f));
  };
  return { produced, linked };
}

// required-check, for one job that produces the contexts `hits`.
function checkRequired(refuse, doc, id, job, hits) {
  if (!hits.length) return;
  const on = triggers(doc);
  const filtered = PR_EVENTS.filter((e) => e in on && ("paths" in on[e] || "paths-ignore" in on[e]));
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

// The required contexts and the default branch's name ("" when unknown), or
// null when the contexts are unknown.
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
    if (status === 200 && Array.isArray(body)) return { set: contextsOf(body), branch };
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
  return read ? { set: s, branch } : null;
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

function checkWorkflow(file, doc, lock, produced, baseCrons, keepsCron) {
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
    const hits = produced(file, id, job);
    checkRequired(refuse, doc, id, job, hits);

    // reported only
    // A required check keeps no limit (the owner's correction on
    // _agent-guidance#754): a job its limit stops reports cancelled, and a
    // cancelled required context blocks the merge.
    if (typeof job.uses !== "string" && job["timeout-minutes"] === undefined && !hits.length) {
      note(`job ${id} has no timeout-minutes, so a hang holds a runner for 6 hours${"workflow_call" in on ? "; leave it so if a repo that calls this workflow requires the job's check" : ""} (reported, not refused).`);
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
  // Every workflow at the head, not only the changed ones: which context a job
  // reports depends on who calls it.
  let produced = () => [];
  let linked = [];
  const workflows = new Map();
  if (required) {
    for (const f of git("ls-tree", "-r", "-z", "--name-only", head, "--", ".github/workflows/").split("\0").filter(isWorkflow)) {
      try {
        const doc = YAML.parse(blob(head, f) || "");
        if (doc && typeof doc === "object" && !Array.isArray(doc)) workflows.set(f, doc);
      } catch (e) {
        /* reported below when the change touches it */
      }
    }
    const matcher = contextMatcher(workflows, required);
    produced = matcher.produced;
    linked = matcher.linked(files);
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
    checkWorkflow(file, doc, lock, produced, baseCrons, keepsCron);
  }
  // A workflow the change leaves alone, but calls or is called by, can become
  // (or stop being) a required check's producer, so it keeps that one rule.
  for (const file of linked) {
    const doc = workflows.get(file);
    const refuse = (rule, msg) => out("REFUSE", `${file} (not edited here, but it calls or is called by a workflow that is): ${msg} (workflow-rules: ${rule})`);
    for (const [id, job] of jobsOf(doc)) checkRequired(refuse, doc, id, job, produced(file, id, job));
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
