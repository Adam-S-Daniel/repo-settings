#!/usr/bin/env node
/*
 * action-release-age.js — the agent-checks `action-release-age` check: a pull
 * request may not pin a third-party GitHub Action to a release that is less
 * than 7 days old (_agent-guidance#712). Dependabot's cooldown holds back only
 * Dependabot's own bumps, and verify-actions-lock checks that pins match the
 * lockfile, not how old a release is; this catches a pin bumped by hand.
 *
 * Managed by _agent-guidance (templates/agent-checks/). The sync overwrites
 * this file in every fleet repo, so change it there, not here.
 *
 * Run by .githooks/agent-checks in its `ci` event, for a pull_request or
 * pull_request_target run only (a push to the default branch re-reads what its
 * pull request already passed), as:
 *   node action-release-age.js --base <rev> --head <rev> --modules <node_modules dir>
 * It needs the `yaml` package (a real YAML parse, never a line scan), which the
 * runner installs from dated-phrasing/package-lock.json.
 *
 * Scope. It does nothing, and passes, unless the change touches a path under
 * .github/workflows/ or .github/actions/, an action.yml or action.yaml, or
 * actions.lock. It reads the pins at the merge base and at the head, and
 * checks only the pins the head adds or changes:
 *   - lockfile pins: each `owner/repo[/path]@<tag>` entry of
 *     .github/workflows/actions.lock;
 *   - legacy pins: each `uses: owner/repo[/path]@<40-hex sha>` in a workflow
 *     (.github/workflows/*.yml|yaml) or an action.yml|yaml.
 * A tag in a workflow's `uses:` is the lockfile's to pin, so it is read there.
 *
 * Age. A tag's age is its release's published_at, else its commit's committer
 * date. A sha's age is that of a release under 7 days old (among the repo's
 * newest 100) whose tag points at it, else the commit's committer date: only a
 * young release can refuse, so older releases need no lookup.
 * Under 7 days (7 x 24 hours) refuses; exactly 7 days passes.
 *
 * Exempt, as in the fleet's action-bump policy:
 *   - the fleet's own actions: owners Adam-S-Daniel and jodidaniel;
 *   - a pull request opened by dependabot[bot]: Dependabot applies the
 *     fleet's 7-day cooldown itself and skips it only for a security update,
 *     which the policy takes at once;
 *   - a pull request whose description holds a line
 *       Release-age-exempt: <GHSA id, CVE id or GitHub advisory URL>
 *     for a hand-made bump that fixes a security advisory. The workflow's
 *     `edited` trigger re-runs the check after the line is added.
 *
 * API. GitHub's REST API, with GH_TOKEN (else GITHUB_TOKEN) from the step's
 * env; the delivered workflow passes the job's own token. Without one it asks
 * unauthenticated and says so. Any answer it cannot use (a status other than
 * the 200 or the 404 it expects, no response, a body it cannot read) refuses
 * as "could not check" with the status code only, never the body: it never
 * passes a pin it did not check.
 *
 * Output: one line per finding on stdout, `REFUSE <message>` or
 * `NOTE <message>`; the runner turns each REFUSE into a refusal. Exit 0 when
 * it ran (with or without findings), 2 when it could not start.
 *
 * Tests only: AGENT_CHECKS_NOW fixes the clock (an ISO time), and
 * AGENT_CHECKS_RELEASE_AGE_API names a JSON file that answers the API instead
 * of the network: {"<path?query>": {"status": 200, "body": ...}}, any other
 * path answering 404.
 */
"use strict";

const { execFileSync } = require("child_process");
const fs = require("fs");
const path = require("path");

const MIN_AGE_DAYS = 7;
const DAY_MS = 24 * 60 * 60 * 1000;
const OWN_OWNERS = new Set(["adam-s-daniel", "jodidaniel"]);
const LOCKFILE = ".github/workflows/actions.lock";
const EXEMPT_RE =
  /^[ \t]*Release-age-exempt:[ \t]*(GHSA(?:-[23456789cfghjmpqrvwx]{4}){3}|CVE-\d{4}-\d{4,}|https:\/\/github\.com\/[^\s]*advisories\/GHSA-[^\s]+)[ \t]*$/im;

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

function inScope(p) {
  return (
    p.startsWith(".github/workflows/") ||
    p.startsWith(".github/actions/") ||
    /(^|\/)action\.ya?ml$/.test(p) ||
    /(^|\/)actions\.lock$/.test(p)
  );
}

function isWorkflow(p) {
  return /^\.github\/workflows\/[^/]+\.ya?ml$/.test(p);
}

function isAction(p) {
  return /(^|\/)action\.ya?ml$/.test(p);
}

// parsePin("owner/repo/sub@ref") -> {repo: "owner/repo", ref} or null.
function parsePin(s) {
  if (typeof s !== "string") return null;
  const m = /^([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)(\/[^@\s]*)?@([^@\s]+)$/.exec(s.trim());
  if (!m) return null;
  return { repo: `${m[1]}/${m[2]}`, owner: m[1].toLowerCase(), ref: m[4] };
}

// Every value of a `uses` key anywhere in the parsed document.
function usesValues(node, acc) {
  if (Array.isArray(node)) {
    for (const v of node) usesValues(v, acc);
  } else if (node && typeof node === "object") {
    for (const [k, v] of Object.entries(node)) {
      if (k === "uses" && typeof v === "string") acc.push(v);
      else usesValues(v, acc);
    }
  }
  return acc;
}

// Every string in the lockfile's `workflows` map (and any sibling map of
// lists, should the format add one), never its version.
function lockEntries(node, acc) {
  if (Array.isArray(node)) {
    for (const v of node) {
      if (typeof v === "string") acc.push(v);
      else lockEntries(v, acc);
    }
  } else if (node && typeof node === "object") {
    for (const v of Object.values(node)) lockEntries(v, acc);
  }
  return acc;
}

// pinsAt(rev, YAML, strict) -> Map key "owner/repo@ref" -> {repo, owner, ref, file}.
// strict: a Set of the paths this change touches; one of them that does not
// parse throws. A file the change does not touch has the same pins at the
// base, so it is skipped when it does not parse.
function pinsAt(rev, YAML, strict) {
  const pins = new Map();
  if (!rev) return pins;
  const files = git("ls-tree", "-r", "-z", "--name-only", rev)
    .split("\0")
    .filter((p) => p && (isWorkflow(p) || isAction(p) || p === LOCKFILE));
  for (const file of files) {
    const text = git("cat-file", "blob", `${rev}:${file}`);
    let docs;
    try {
      docs = YAML.parseAllDocuments(text).map((d) => {
        if (d.errors && d.errors.length) throw new Error("parse");
        return d.toJS();
      });
    } catch (e) {
      if (strict && strict.has(file)) throw new Error(`${file} is not valid YAML`);
      continue;
    }
    const raw = [];
    for (const doc of docs) {
      if (file === LOCKFILE) lockEntries(doc, raw);
      else usesValues(doc, raw);
    }
    for (const s of raw) {
      const pin = parsePin(s);
      if (!pin) continue; // ./local, $/local, docker://, a malformed value
      if (file !== LOCKFILE && !/^[0-9a-f]{40}$/.test(pin.ref)) continue;
      const key = `${pin.repo.toLowerCase()}@${pin.ref}`;
      if (!pins.has(key)) pins.set(key, { ...pin, file });
    }
  }
  return pins;
}

class ApiError extends Error {
  constructor(status) {
    super(String(status));
    this.status = status;
  }
}

function makeApi() {
  const fixture = process.env.AGENT_CHECKS_RELEASE_AGE_API;
  if (fixture) {
    const table = JSON.parse(fs.readFileSync(fixture, "utf8"));
    return async (p) => {
      const hit = table[p];
      if (!hit) return { status: 404, body: null };
      return { status: hit.status, body: hit.body === undefined ? null : hit.body };
    };
  }
  const base = (process.env.GITHUB_API_URL || "https://api.github.com").replace(/\/+$/, "");
  const token = process.env.GH_TOKEN || process.env.GITHUB_TOKEN || "";
  if (!token) out("NOTE", "no GH_TOKEN or GITHUB_TOKEN in the step's env, so the GitHub API is asked without one (60 requests an hour). Pass the job's token: GH_TOKEN: ${{ github.token }}.");
  return async (p) => {
    const headers = { Accept: "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "agent-checks" };
    if (token) headers.Authorization = `Bearer ${token}`;
    let res;
    try {
      res = await fetch(base + p, { headers, signal: AbortSignal.timeout(20000) });
    } catch (e) {
      throw new ApiError("no response");
    }
    let body = null;
    if (res.status === 200) {
      try {
        body = await res.json();
      } catch (e) {
        throw new ApiError("200 with a body that is not JSON");
      }
    }
    return { status: res.status, body };
  };
}

function enc(s) {
  return encodeURIComponent(s);
}

// get(api, p, allow404) -> body, or null on an allowed 404; else ApiError.
async function get(api, p, allow404) {
  const { status, body } = await api(p);
  if (status === 200 && body && typeof body === "object") return body;
  if (status === 404 && allow404) return null;
  throw new ApiError(status === 200 ? "200 with an empty body" : status);
}

function dateOf(s) {
  const t = Date.parse(s);
  return Number.isFinite(t) ? t : null;
}

async function releaseDate(api, repo, tag) {
  const rel = await get(api, `/repos/${repo}/releases/tags/${enc(tag)}`, true);
  if (rel && dateOf(rel.published_at) !== null) return { at: dateOf(rel.published_at), what: `release ${tag}` };
  return null;
}

async function commitDate(api, repo, ref, label) {
  const c = await get(api, `/repos/${repo}/commits/${enc(ref)}`, false);
  const at = dateOf(c && c.commit && c.commit.committer && c.commit.committer.date);
  if (at === null) throw new ApiError("200 with no commit date");
  return { at, what: label };
}

async function ageOf(api, pin, now) {
  const repo = pin.repo;
  if (!/^[0-9a-f]{40}$/.test(pin.ref)) {
    return (await releaseDate(api, repo, pin.ref)) || commitDate(api, repo, pin.ref, `tag ${pin.ref}'s commit`);
  }
  // Releases come newest first; only one under 7 days old can refuse.
  const rels = await get(api, `/repos/${repo}/releases?per_page=100`, false);
  if (!Array.isArray(rels)) throw new ApiError("200 with a body that is not a list");
  for (const r of rels) {
    const at = r && dateOf(r.published_at);
    if (at === null || now - at >= MIN_AGE_DAYS * DAY_MS || typeof r.tag_name !== "string") continue;
    const c = await get(api, `/repos/${repo}/commits/${enc(r.tag_name)}`, true);
    if (c && c.sha === pin.ref) return { at, what: `release ${r.tag_name}` };
  }
  return commitDate(api, repo, pin.ref, "its commit");
}

function event() {
  const p = process.env.GITHUB_EVENT_PATH;
  if (!p) return {};
  try {
    return JSON.parse(fs.readFileSync(p, "utf8")) || {};
  } catch (e) {
    return {};
  }
}

function day(ms) {
  return new Date(ms).toISOString().slice(0, 10);
}

async function main() {
  const a = args(process.argv);
  let YAML;
  try {
    YAML = require(path.join(a.modules || "", "yaml"));
  } catch (e) {
    process.stderr.write("action-release-age: the yaml package could not be loaded\n");
    return 2;
  }
  const head = a.head;
  let base = "";
  try {
    base = git("merge-base", a.base, head).trim();
  } catch (e) {
    base = "";
  }
  const changed = base
    ? git("diff", "--name-only", "-z", base, head).split("\0").filter(Boolean)
    : git("ls-tree", "-r", "-z", "--name-only", head).split("\0").filter(Boolean);
  if (!changed.some(inScope)) return 0;

  let after;
  try {
    after = pinsAt(head, YAML, new Set(changed));
  } catch (e) {
    out("REFUSE", `could not check action release ages: ${e.message} at the head of this change. Fix the file so it parses.`);
    return 0;
  }
  const before = pinsAt(base, YAML, false);
  const fresh = [...after.entries()].filter(([k]) => !before.has(k)).map(([, v]) => v);
  const third = fresh.filter((p) => !OWN_OWNERS.has(p.owner));
  if (third.length === 0) return 0;

  const ev = event();
  const pr = ev.pull_request || {};
  if (pr.user && pr.user.login === "dependabot[bot]") {
    out("NOTE", `skipped ${third.length} third-party pin(s): Dependabot opened this pull request and applies the 7-day cooldown itself (security updates excepted).`);
    return 0;
  }
  const m = EXEMPT_RE.exec(typeof pr.body === "string" ? pr.body : "");
  if (m) {
    out("NOTE", `skipped ${third.length} third-party pin(s): the description marks this as a security fix (${m[1]}).`);
    return 0;
  }

  const now = process.env.AGENT_CHECKS_NOW ? dateOf(process.env.AGENT_CHECKS_NOW) : Date.now();
  const api = makeApi();
  for (const pin of third) {
    const name = `${pin.repo}@${pin.ref}`;
    let age;
    try {
      age = await ageOf(api, pin, now);
    } catch (e) {
      const status = e instanceof ApiError ? e.status : "an error reading the answer";
      out("REFUSE", `${pin.file}: could not check the release age of ${name}: the GitHub API answered ${typeof status === "number" ? `HTTP ${status}` : status}. A pin is never passed unchecked. Re-run the job; if it keeps failing, check the step's GH_TOKEN.`);
      continue;
    }
    const days = (now - age.at) / DAY_MS;
    if (days < MIN_AGE_DAYS) {
      out("REFUSE", `${pin.file}: ${name} pins a third-party action whose ${age.what} is from ${day(age.at)}, ${(Math.floor(Math.max(0, days) * 10) / 10).toFixed(1)} days ago; the fleet waits ${MIN_AGE_DAYS} days after a third-party release before pinning it. Pin the newest release that is at least ${MIN_AGE_DAYS} days old, or wait until ${day(age.at + MIN_AGE_DAYS * DAY_MS)}. If this bump fixes a security advisory, add a line 'Release-age-exempt: <GHSA id or advisory URL>' to the pull request description.`);
    }
  }
  return 0;
}

main().then(
  (code) => process.exit(code),
  (e) => {
    process.stderr.write(`action-release-age: ${e && e.message ? e.message.split("\n")[0] : "failed"}\n`);
    process.exit(2);
  }
);
