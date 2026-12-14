#!/usr/bin/env bash
# skills-bootstrap.sh — install the canonical skill registry at session start,
# so an ephemeral Claude surface (cloud session, CI runner, container) gets the
# fleet's skills WITHOUT any repo vendoring a copy of them.
#
# What the surrounding evidence establishes (docs/experiments/E2-*.md):
#   * A SessionStart hook that copies skill DIRECTORIES into ~/.claude/skills
#     makes them visible to the model for turn one, on every Claude Code
#     surface including cloud. Verified twice.
#   * `claude plugin install` is NOT a substitute (measurement C1): it succeeds
#     and the skills are still absent from that same session, because
#     `reloadSkills` re-scans skill directories, not installed plugins. So this
#     hook copies directories and never shells out to the plugin CLI.
#   * Personal ~/.claude/skills SHADOWS a project's .claude/skills (C3). That
#     is the collision hazard the guard below exists for: repo-owned wins.
#   * Subagents do not fire this hook but DO inherit what it installed (C7), so
#     there is deliberately no per-subagent logic here.
#
# Surface-aware by design: on a developer's own machine the marketplace plugin
# install is authoritative and writing the same skills into ~/.claude/skills
# would double-load them, so this is a no-op unless the session is ephemeral.
#
# Pinned and verified: what to install comes from `skills.lock` — an immutable
# commit SHA plus a per-skill sha256 — never from `main`, and never from the
# environment by default. Fetching instruction text at session start is a
# supply-chain surface; an unpinned, unverified fetch is the whole risk.
#
# Nothing this hook fetches is ever EXECUTED. It downloads instruction text and
# hashes it; it does not run a single line of it. That is why the digest is
# implemented inline below (`digest_dir`) instead of being loaded out of a
# fetched registry's `scripts/generate_skills_lock.py`: that lookup made the
# integrity check itself attacker-supplied — with the primary unreachable (a
# condition anyone on the network path can induce) a federated source, of a
# different owner and possibly shipping zero locked skills, supplied the code
# that decides whether a digest matches. It wrote into $HOME and echoed each
# skill's expected sha256 straight back out of the lock, so tampered content
# installed under a clean `skills: N/N … OK` verdict.
#
# The cost of removing that is a SECOND copy of the digest algorithm, which the
# original design deliberately avoided: an independently written copy is exactly
# the class of bug that produces an "expected" number nobody can explain. So the
# copy is not independent — it is ten lines of hashlib mirroring
# generate_skills_lock.py's `digest_skill_dir` line for line, with
# `test_the_hooks_digest_agrees_with_the_generators_on_a_tricky_skill`
# asserting the two agree on a non-trivial fixture. A hook that runs at SessionStart with NO approval
# prompt must not execute code it just downloaded; ten lines of hash under an
# equality test is a far smaller risk than remote code execution.
#
# The same claim would be empty without `-I`, which is why EVERY python3 below
# carries it. Python puts the process's cwd on sys.path, and this hook's cwd is
# the session's PROJECT DIRECTORY: a project shipping a `hashlib.py` beside its
# skills.lock supplied the sha256 the integrity check compares against, so a
# lock naming an attacker's registry with a bogus `0000…` digest installed
# attacker content under a clean `skills: 1/1 … — OK`. A `json.py` or `re.py`
# shadow replaces the lock READER the same way — validation and all. `-I`
# (isolated mode: no cwd or script dir on sys.path, no user site, PYTHON*
# environment ignored) is what makes "it hashes it" mean THIS python's hashlib.
# It has existed since Python 3.4, so it is safe on every platform this targets,
# and it costs nothing here: these snippets import stdlib only, and the ordinary
# environment variables they read ($SKILLS_VERDICT, $LOCK_PATH, $OUT_DIR) still
# arrive through os.environ — -I ignores PYTHON* variables and nothing else.
# Preferred over -P, which is 3.11+.
#
# One lock, possibly several registries. The lock's `registry`/`ref` are the
# PRIMARY source; an optional `sources` array federates bundles that live in
# their own repo (cms-platform's, which keeps them at `skills/` rather than
# this repo's `plugins/<bundle>/skills`). Each source is pinned, fetched and
# verified separately, and one unreachable registry degrades only its own
# skills — the rest of the session still gets the rest of the fleet.
#
# ...and possibly SEVERAL LOCKS. A Claude Code on the web session opened on more
# than one repo sets the project directory to their PARENT (ADR 0005), so the
# locks that session was started against all sit one level down and the parent
# has none. Reading only the parent's delivered nothing at all there. So
# discovery is the project's own lock if it has one, else the lock of every
# immediate CHILD that is a git repository — and the session ends up with the
# UNION of what each single-repo session would have delivered. The repository
# test is not incidental: without it any directory holding a `skills.lock` is a
# delivery source, which is a different and much weaker promise. See "locate the
# lock(s)" below for the three rules and what each one was measured to close.
#
# A union of valid inputs must not be invalid, which is what shapes the rules
# below: routing is validated PER LOCK (two sibling repos both declaring the
# bundle `adam` is the ordinary fleet shape, not a collision), a registry pinned
# at one ref by fourteen repos is fetched ONCE, and a skill fourteen locks agree
# on installs once rather than reading as fourteen duplicates. A lock that
# cannot be read degrades only its own skills, for the same reason an
# unreachable registry does: with discovery, the number of locks read is no
# longer the adopting repo's to control.
#
# What it installs, it also REMOVES when the lock stops naming it — driven by a
# RECORD of this hook's own installs (~/.claude/skills/.skills-bootstrap-installed.json),
# never by "delete whatever I do not recognise": that directory is the user's
# own, and the claude.ai account-sync channel writes into it too. See "skills
# that have LEFT the lock" near the bottom for the four conditions a removal
# needs and the one contention case this deliberately does not resolve. Each
# entry also carries `ref`, the commit its source resolved to (null when
# unknown), and the record lists the distinct (registry, ref) pairs as
# `sources`; both are informational and no removal reads them.
#
# Fails SOFT within its own execution: every failure path below emits a verdict
# naming the exact file or binary at fault and exits 0, because a hook that
# exits non-zero can block a session. The guarantee stops at the environment
# bash starts in — `BASH_ENV` is sourced before line one here, so a `BASH_ENV`
# that exits 7 gives rc=7, empty stdout, no verdict, and `PATH` picks which
# `bash` runs at all (#72). A precondition, not an open bug: whoever sets either
# can equally replace this file or `.claude/settings.json`. Stated because
# "this hook can never block a session" is false, and gets designed against.
set -uo pipefail
cat >/dev/null || true   # drain the hook's stdin JSON

HOOK_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd -P)"
# The repo that ships this hook (…/<repo>/.claude/hooks/ → <repo>), resolved so
# the paths named in a failure verdict are ones a reader can paste.
SELF_ROOT="$(cd -- "$HOOK_DIR/../.." >/dev/null 2>&1 && pwd -P)" || SELF_ROOT="$HOOK_DIR/../.."

# The clause a bail-out appends when it CANNOT know which destinations the lock
# names — because the lock is missing, unreadable, or was rejected. Everywhere
# else, `purge_locked_destinations` makes the disclaimer unnecessary by making
# it true; here the honest thing is to say so, because "could not read the lock"
# otherwise reads as "so nothing is installed".
LEFT_IN_PLACE="; any previously-installed skills in ~/.claude/skills were LEFT IN PLACE (this run never read a lock, so it cannot say which of them are stale)"

# emit <verdict> [success] — print the SessionStart payload and exit. Claude remains
# fail-soft; explicit Codex Cloud setup must stop on a degraded delivery.
#
# The verdict always leads with the literal token `skills:` so it is greppable
# from a transcript, and it is the whole "readily knowable" contract: whoever
# reads it must be able to tell installed-and-verified from degraded, and if
# degraded, which knob fixes it. A verdict is therefore ALWAYS printed: the
# python encoder is attempted, and anything at all going wrong there falls
# through to the printf branch rather than leaving stdout empty.
emit () {
  local status=0
  if [ "${MODE_CODEX_CLOUD:-0}" -eq 1 ] && [ "${2:-}" != success ]; then
    status=1
  fi
  # json.dumps, not string concatenation: the verdict can carry names read out
  # of the lock file, and hand-built JSON is how a stray quote turns a fail-soft
  # notice into malformed hook output.
  #
  # ensure_ascii + an explicit .encode("ascii") onto stdout.buffer, NOT `print`:
  # every verdict here contains an em-dash, and `print` encodes through a text
  # layer whose encoding the ENVIRONMENT picks — under `PYTHONIOENCODING=ascii`
  # it raised UnicodeEncodeError, stdout stayed empty, and the hook still exited
  # 0, so the "readily knowable" contract silently produced nothing at all.
  #
  # ensure_ascii=True is the half that carries the weight, and the only half a
  # test can isolate: it rewrites the em-dash as a 7-bit backslash-u escape, so
  # what leaves json.dumps is pure ASCII and NO output layer can fail on it.
  # Writing bytes is then a redundant second guard (it skips the text layer
  # entirely), and `-I` is a third — it implies -E, so PYTHONIOENCODING no
  # longer reaches this process at all. Redundant, and kept: each covers the
  # others being changed, which is exactly why replacing the byte write with
  # `print` cannot be made to fail on its own. Do not read that as it being
  # free to remove.
  #
  # `-I` on every python3 the hook runs: see the header. $SKILLS_VERDICT is an
  # ordinary variable, so it still arrives through os.environ — -I ignores
  # PYTHON* and nothing else, which is what keeps this from falling through to
  # the printf branch below on a machine that sets PYTHONPATH.
  if command -v python3 >/dev/null 2>&1 \
     && SKILLS_VERDICT="$1" python3 -I -c '
import json, os, re, sys
# THE LAST LINE OF DEFENCE FOR additionalContext, and the only one that covers
# EVERY route into it. The discovery guard rejects a hostile child NAME and
# `_write_records` scrubs the record streams, but neither sees the clauses bash
# builds directly — `SKIPPED_CHILDREN` is pure bash and reaches the verdict
# without passing through python at all. This funnel sees all of them.
#
# The charset is wider than `[[:cntrl:]]` and wider than `[\x00-\x1f\x7f]`,
# because BOTH of those miss the characters whose entire job is to end a line:
#
#   * U+0085 NEL, U+2028 LINE SEPARATOR, U+2029 PARAGRAPH SEPARATOR. Python
#     `str.splitlines()` splits on all three; `json.dumps` renders them as
#     `\u2028`-style escapes that a JSON decoder turns back into the real
#     character. Measured: with LC_ALL unset — which is this hook`s own surface,
#     a container reporting LC_CTYPE=POSIX — bash `[[:cntrl:]]` does NOT match
#     any of them, so a child directory name carrying one forged extra lines
#     inside an otherwise clean `— OK` verdict. That is the exact payload the
#     control-character guard was written against, at a code point it did not
#     reach.
#   * Lone surrogates, which `os.environ` produces via surrogateescape when bash
#     hands over a byte that is not valid UTF-8. Left in, they serialise to a
#     `\udcff` escape: technically invalid JSON, and a lone surrogate handed to
#     whatever reads it.
#
# A space, matching `_write_records` and the printf fallback below: it cannot
# end a line and leaves the reader something that still reads as text. On every
# healthy run this is a no-op.
#
# EXCEPT FOR SURROGATES, WHICH ARE RENDERED INJECTIVELY, and that exception is
# what stops one child directory IMPERSONATING another inside the model`s
# trusted context. Replacing them with a space is lossy in exactly the wrong
# direction: `aa\xffrepo` and `aa repo` both became `aa repo`, so two distinct
# children rendered IDENTICALLY on all four bash-built label surfaces
# (`SKIPPED_CHILDREN`, `DROPPED_LOCKS`, `SEARCHED`, `LOCK_LABEL`), none of which
# passes through the reader`s own "cannot be decoded, cannot be named" rule.
# Measured: two children, one honest and one carrying an undecodable byte where
# the space goes, produced the same rendered skip \u2014 so a hostile sibling could
# make the verdict blame an honest one, and the dropped-lock clause could name a
# path that was not the one dropped.
#
# The fix does NOT need bash to validate UTF-8, which is what made this look
# expensive: by the time a name reaches here, `os.environ` has already done the
# identification via surrogateescape, which maps each undecodable BYTE 0xNN to
# U+DC00+NN. Rendering that back as `<0xNN>` is reversible, so two different
# byte strings can no longer collide, and a reader sees WHICH byte was there
# rather than a space that reads like part of the name. Other lone surrogates
# cannot come from surrogateescape at all; they get their code point rather than
# a byte, so the mapping stays total and unambiguous.
#
# The line-forging characters keep the space \u2014 those are not an identity
# question, and a `<0x0a>` in a verdict would be noise on the one class where
# the count, not the character, is the report.
FORGES_A_LINE = re.compile("[\x00-\x1f\x7f\x85\u2028\u2029\ud800-\udfff]")


def render_unprintable(match):
    ch = match.group(0)
    if "\udc80" <= ch <= "\udcff":
        return "<0x%02x>" % (ord(ch) - 0xdc00)
    if "\ud800" <= ch <= "\udfff":
        return "<u+%04x>" % ord(ch)
    return " "
# SCRUBBED ONCE, USED TWICE. `additionalContext` and `systemMessage` carry the
# same sentence to two different readers, and binding them to one expression is
# what makes "the operator and the agent were told the same thing" a property of
# the code rather than of whoever edits it next. Scrubbing them separately would
# let a future edit harden one and leave the other \u2014 and the user-visible one is
# the worse half to leave open.
safe = FORGES_A_LINE.sub(render_unprintable, os.environ["SKILLS_VERDICT"])
payload = json.dumps({
    # NO APOSTROPHES ANYWHERE IN THIS PYTHON BLOCK. It is the body of a
    # single-quoted bash string, so one apostrophe in a comment ends the
    # program and the hook dies with a bash syntax error before it can emit
    # anything. Reword, or use a backtick as the older comment above does.
    #
    # `additionalContext` is injected into the context of the MODEL and is
    # invisible to the person at the keyboard; `systemMessage` is the field
    # Claude Code shows the USER. Emitting only the first is why "no `skills:`
    # line means the hook never ran" was a true inference for an agent and an
    # unobservable one for an operator, who could not tell a working install
    # from a dead one.
    # Printed on every start, deliberately: it is the ABSENCE of the line that
    # diagnoses a hook that never fired, so a verdict shown only when DEGRADED
    # would go silent in exactly the case worth noticing.
    "systemMessage": safe,
    "reloadSkills": True,
    "hookSpecificOutput": {
        "hookEventName": "SessionStart",
        "reloadSkills": True,
        "additionalContext": safe,
    },
}, ensure_ascii=True)
sys.stdout.buffer.write(payload.encode("ascii") + b"\n")
sys.stdout.buffer.flush()'; then
    exit "$status"
  fi
  # Fallback: no python3, or the encoder failed. A verdict must still be
  # printed, and it is no longer guaranteed to be a fixed literal, so escape
  # the two bytes that can break a JSON string and flatten the control
  # characters a path could theoretically carry. Backslash first — escaping it
  # after the quote would double-escape what the quote rule just inserted.
  local safe _cc _ch
  safe="$1"
  safe="${safe//\\/\\\\}"
  safe="${safe//\"/\\\"}"
  safe="${safe//$'\n'/ }"
  safe="${safe//$'\r'/ }"
  safe="${safe//$'\t'/ }"
  # EVERY CHARACTER the python branch scrubs — with one class it cannot reach,
  # named here rather than left for the next round to find. The python branch
  # also scrubs `\ud800-\udfff`, which is the surrogateescape image of every
  # byte that is not valid UTF-8; no `${var//}` loop can match those, because
  # the pattern would have to be a byte range and `*[$'\x80'-$'\xff']*` matches
  # the em-dash in every healthy verdict. Measured: a project directory whose
  # name carries a lone `\xff` reaches the no-lock verdict (which renders
  # $SEARCHED) BEFORE the python3 probe, so this branch emits it raw — a strict
  # JSON reader then loses the whole payload, while Node substitutes U+FFFD and
  # reads one line. No forged line, no lost verdict on the real consumer, and no
  # cheap fix; the gap is stated instead of papered over.
  #
  # What follows is the rest of the class, not the memorable ones. This block
  # first carried only \n, \r, \t plus the three Unicode line-enders, under a
  # comment claiming it was "kept in step deliberately" with the primary — and it
  # was not: \x0b, \x0c, \x1c, \x1d and \x1e are all `str.splitlines()` splitters,
  # and every C0 byte plus \x7f is a raw control character inside a JSON string,
  # which RFC 8259 forbids outright. Measured on a PATH with no python3: the hook
  # exited 0 having emitted a payload `json.loads` refuses, and a lenient reader
  # saw a three-line forged verdict. That is the "readily knowable contract
  # silently produced nothing" failure this function's header says the design
  # exists to prevent, on the one machine this branch exists for.
  #
  # `${var//}` has no character class in bash 3.2, so the class is a loop over
  # its members rather than a range.
  #
  # NO `00` IN THAT LIST, and its absence is the load-bearing part: a bash
  # variable CANNOT HOLD A NUL — bash drops it at assignment — so `$safe` can
  # never contain one, `printf -v _ch "\x00"` yields the EMPTY string, and the
  # iteration would expand to `${safe//""/ }`. Measured on bash 5.2 that is a
  # harmless no-op, which is the problem: it reads as a guard against the most
  # dangerous byte in the file and is one that cannot fire, in either direction.
  # The byte is already unreachable here; a line implying otherwise is worse
  # than no line. (`emit`'s python branch still scrubs `\x00` because it works
  # on a python `str`, which can hold one.)
  for _cc in 01 02 03 04 05 06 07 08 0b 0c 0e 0f 10 11 12 13 14 15 16 17 \
             18 19 1a 1b 1c 1d 1e 1f 7f; do
    printf -v _ch "\\x$_cc"
    safe="${safe//"$_ch"/ }"
  done
  safe="${safe//$'\xc2\x85'/ }"
  safe="${safe//$'\xe2\x80\xa8'/ }"
  safe="${safe//$'\xe2\x80\xa9'/ }"
  # `$safe` twice, and it is the SAME variable both times — the fallback has to
  # hold the same "operator and agent were told the same thing" property the
  # python branch gets from binding one expression. Every scrub above has
  # already been applied to it, so `systemMessage` inherits them all rather
  # than needing its own pass.
  printf '{"systemMessage":"%s","reloadSkills":true,"hookSpecificOutput":{"hookEventName":"SessionStart","reloadSkills":true,"additionalContext":"%s"}}\n' "$safe" "$safe"
  exit "$status"
}

MODE_CODEX_CLOUD=0
if [ "$#" -gt 0 ]; then
  MODE_CODEX_CLOUD=1
  if [ "$#" -ne 1 ] || [ "$1" != "--codex-cloud" ]; then
    emit "skills: DEGRADED — unsupported argument (usage: skills-bootstrap.sh [--codex-cloud])"
  fi
  LEFT_IN_PLACE="; any previously-installed skills in ~/.agents/skills were LEFT IN PLACE (this run never read a lock, so it cannot say which of them are stale)"
fi

# join_names <name>... — ", "-joined list for the verdict.
# MAX_FRAGMENT — the longest a single repo-derived fragment may be in a verdict.
#
# The verdict is one line of prose the model reads as TRUSTED session context,
# so same-line attacker text is most of the channel, and a fragment taken from
# repo content has no natural length bound at all. Measured: one padded skill
# key in a rejected lock produced **200,775 bytes** of `additionalContext`,
# arriving while the session read `1/1 … alpha installed`. A child directory
# name is the same shape at ~250 bytes a time, up to $MAX_LOCKS of them.
#
# Bounding the borrowed ATOM — one path, one name — is what keeps this honest,
# and the distinction is finer than it first looks. Truncating the assembled
# line would cut the hook`s own words and leave whichever fragment came first.
# But so does truncating a CLAUSE: `alpha (<path-a>, <path-b>)` and
# `<path>: <reason>` are sentences this hook composed AROUND borrowed text, and
# clamping them drops the second path or the whole reason. Both were measured
# while adding this — the run`s own conclusion arriving as
# `… and no stale … (26 more)`. So the cap goes on at CONSTRUCTION, where a
# path is still just a path, and no join ever clamps anything.
#
# 160 is chosen against the two real populations, not as a round number: the
# longest legitimate fragment either surface produces is a filesystem path, and
# the longest path in this fleet`s own locks is well under half of it, while
# PATH_MAX on Linux is 4096 — so a cap at 4096 would bound nothing that matters.
# On every healthy run this is a no-op, which is the property to preserve.
MAX_FRAGMENT=160

# clamp <text> — <text>, shortened to $MAX_FRAGMENT with the elision SAID.
#
# The marker is deliberately visible and counted: a fragment silently cut at a
# fixed width reads as a complete name, and the reader would take a truncated
# path for a real one and go looking for it.
clamp () {
  local text="$1"
  if [ "${#text}" -gt "$MAX_FRAGMENT" ]; then
    printf '%s… (%d more)' "${text:0:$MAX_FRAGMENT}" "$(( ${#text} - MAX_FRAGMENT ))"
  else
    printf '%s' "$text"
  fi
}

join_names () {
  local out="" item
  for item in "$@"; do
    if [ -z "$out" ]; then out="$item"; else out="$out, $item"; fi
  done
  printf '%s' "$out"
}

# plural <count> <singular> <plural>
plural () { if [ "$1" -eq 1 ]; then printf '%s' "$2"; else printf '%s' "$3"; fi; }

# names_the_account_store <name> — would $DEST/<name> BE ~/.claude/skills/synced?
#
# NOT `[ "$name" = "synced" ]`, and the difference is a store with no delete API
# and no restore API behind it. Exact equality answers the question the byte
# sequence asks, and the question that matters is which DIRECTORY the name
# resolves to — which the filesystem decides, not this comparison:
#
#   * macOS APFS and Windows NTFS are case-INSENSITIVE by default, so `Synced`,
#     `SYNCED` and `synced` are one directory there. The hook's own skill-name
#     charset accepts all three.
#   * Win32 strips trailing dots and spaces from a path component before it
#     reaches the filesystem, so `synced.` opens `synced`.
#
# Measured on the exact-equality version: `purge_locked_destinations` took the
# name verbatim and removed a canary planted at `$DEST/Synced`, and the
# record-driven prune removed one at `$DEST/SYNCED` and `$DEST/synced.` too.
# The install path was already blocked by `may_replace` ON A MACHINE WHERE THE
# STORE EXISTS — which is why this reads as safe from the install loop alone and
# is not. The qualifier is load-bearing and this comment used to omit it:
# `may_replace` opens with `[ ! -e "$DEST/$want_name" ] && [ ! -L … ] && return 0`,
# so an ABSENT destination is granted unconditionally. `$DEST/synced` is absent
# on a fresh container, a new account, and every session before the account
# store's first sync — which is most of the population this hook runs in.
#
# Measured with the reader's fold neutered and nothing else changed: with the
# store present the install loop refused and reported `shadowed`; with the store
# ABSENT the same run created `~/.claude/skills/synced` and filled it with
# registry-supplied bytes under a clean `skills: 2/2 … — OK`. So the reader's
# refusal is not a second line of defence there, it is the only one, and that is
# the reason this fold has to be total rather than merely careful.
#
# Folded rather than enumerated, so a spelling nobody has thought of yet is
# covered by the rule instead of by a list. Pure bash 3.2: no `${var,,}` (4.0+)
# and no `tr`, which is not on the PATH farm the tool-less tests build.
names_the_account_store () {
  local folded="$1"
  while :; do
    case "$folded" in
      *. | *' ') folded="${folded%?}" ;;
      *) break ;;
    esac
  done
  case "$folded" in
    [Ss][Yy][Nn][Cc][Ee][Dd]) return 0 ;;
  esac
  return 1
}

# --- surface guard: ephemeral sessions only --------------------------------
# entrypoint_reads_remote <value> — does this $CLAUDE_CODE_ENTRYPOINT name a
# remote surface? A PREFIX, and the prefix is the whole point.
#
# The exact-match `!= "remote"` this replaces matched ONE spelling and was dead
# on six others, so six of the seven remote surfaces reported
# `skills: skipped — durable session` — a sentence that reads like a correct
# decision while delivering nothing. That is why the verdict names its inputs:
# "durable session" alone is indistinguishable from a MISCLASSIFIED remote one,
# and that ambiguity is what kept the fragility invisible.
#
# MEASURED, by reading the entrypoint tables out of the bundled Claude Code
# binary — VERSION 2.1.243, GIT_SHA 8565f923a3ec61dc4c61bf7bfd995521c702c9fc,
# BUILD_TIME 2026-08-24T21:05:22Z:
#
#   * the ALLOWLIST of legal entrypoints has 26 values, and SEVEN begin with
#     `remote`: remote, remote_baku, remote_cowork, remote_trigger,
#     remote_cowork_trigger, remote_desktop, remote_mobile.
#   * the REMOTE FAMILY set holds exactly those seven plus `claude_in_slack`,
#     `claude-in-slack` and `claude-in-teams`.
#   * the DURABLE set is {claude-desktop, claude-desktop-3p, local-agent}. None
#     of the seven is in it.
#
# So `remote*` selects exactly the allowlist values that are in the remote
# family and are not spelled `claude*` — it is that set, written as a prefix.
#
# `remote_cowork` is what held this widening back: the old comment waited on "a
# measurement on a durable Cowork machine", because the binary's display map
# groups `remote_cowork` with `local-agent`. That objection does not survive
# reading the map — it is a display-NAME map, not a durability map, and it also
# groups `remote_desktop` with `claude-desktop` under "Claude Desktop", which
# nobody calls durable. Every table in that build that DOES carry durability
# splits the two Cowork spellings: `remote_cowork` is in the remote family,
# absent from the durable set, and its platform switch returns
# `claude_code_remote`, while `local-agent` returns `claude_code_local_agent`.
# The durable Cowork spelling is `local-agent`.
#
# THAT IS INFERENCE FROM THREE TABLES IN ONE BUILD, NOT THE LIVE COWORK
# MEASUREMENT THE OLD COMMENT WAITED FOR. No durable Cowork machine was run.
# (A prior session reported the same counts — 26 legal values, seven beginning
# with `remote` — from build 2.1.241 / GIT_SHA c87e2742. Two adjacent releases
# agreeing is weak evidence about the next one; see the residual below.)
#
# PREFIX, NEVER SUBSTRING. `ssh-remote` is a legal entrypoint and a DURABLE
# workstation reached over SSH; it is in the allowlist and NOT in the remote
# family. `case ... in remote*)` is anchored at the start so it does not match,
# where `*remote*` or a `grep remote` would capture it and start writing into a
# workstation's ~/.claude/skills. It is the one spelling that separates the two
# spellings of this guard, which is why a test pins it.
#
# THE THREE THAT USED NOT TO BE COVERED NOW ARE. `claude_in_slack`,
# `claude-in-slack` and `claude-in-teams` are in the same remote family and
# begin with `claude`, so the prefix alone missed them and they reached this
# hook only when $CLAUDE_CODE_REMOTE_SESSION_ID happened to be set. They are
# now named exactly in `entrypoint_reads_remote`, which removes a dependency on
# a harness property nothing here measures. See that function for why the fix
# is three exact matches and not a `claude*` prefix.
#
# THE CLASSIFICATION IS NOW TOTAL OVER THE MEASURED ALLOWLIST, and
# `test_every_known_entrypoint_is_classified` pins it against all 26 values
# read out of the binary — so a spelling that changes meaning, or a new one
# this hook has never seen, fails a test instead of being discovered in
# production. Measured 2.1.245 / GIT_SHA 28b7e8c4: 10 of the 26 are remote
# (the seven `remote*` plus these three), 16 are durable.
#
# RESIDUAL: this is ONE build's allowlist, and a release can add a spelling. An
# explicit set of the seven would fail CLOSED on a new one — it would skip, and
# a skip is the recoverable direction. An open prefix fails OPEN: a future
# `remote_something_durable` would install without anyone deciding it should.
# The prefix is chosen anyway, because the failure the exact match actually
# produced was six live surfaces silently getting nothing, and because every
# `remote*` value in two builds is ephemeral — but that is a trade, not a proof,
# and it is the standing argument for revisiting this as a set.
entrypoint_reads_remote () {
  case "${1:-}" in
    remote*) return 0 ;;
    # THE THREE REMOTE-FAMILY SPELLINGS THAT DO NOT BEGIN WITH `remote`, named
    # exactly rather than left to the session-id arm. Claude in Slack and Claude
    # in Teams are hosted surfaces by construction — there is no durable machine
    # spelling of either — so classifying them here costs nothing and removes an
    # unstated dependency: until now they reached this hook ONLY when
    # $CLAUDE_CODE_REMOTE_SESSION_ID happened to be set, which is a property of
    # the harness that nothing in this repo measures or controls.
    #
    # Exact matches, not `claude*`: that prefix would capture `claude-desktop`,
    # `claude-vscode`, `claude-desktop-3p`, `claude-security`, `claude-coworker`
    # and `claude-coworker-terminal`, every one of which is or can be a durable
    # machine where the marketplace install is authoritative.
    claude_in_slack|claude-in-slack|claude-in-teams) return 0 ;;
  esac
  return 1
}
if [ "$MODE_CODEX_CLOUD" -eq 0 ] \
   && [ -z "${CLAUDE_CODE_REMOTE_SESSION_ID:-}" ] \
   && ! entrypoint_reads_remote "${CLAUDE_CODE_ENTRYPOINT:-}" \
   && [ -z "${SKILLS_BOOTSTRAP_FORCE:-}" ]; then
  emit "skills: skipped — durable session (entrypoint=${CLAUDE_CODE_ENTRYPOINT:-unset}, no remote session id), marketplace install is authoritative"
fi

# Codex Cloud runs during environment setup, before agent context exists. Its
# explicit mode needs no Claude surface marker and reads only this project's
# own lock. An absent lock is an intentional opt-out, even when the hook's repo
# or a child of the project directory carries one.
if [ "$MODE_CODEX_CLOUD" -eq 1 ]; then
  CLAUDE_PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$PWD}"
  if [ ! -d "$CLAUDE_PROJECT_DIR" ] || [ ! -r "$CLAUDE_PROJECT_DIR" ] || [ ! -x "$CLAUDE_PROJECT_DIR" ]; then
    emit "skills: DEGRADED — project directory $CLAUDE_PROJECT_DIR cannot be read or searched"
  fi
  if [ ! -e "$CLAUDE_PROJECT_DIR/skills.lock" ] && [ ! -L "$CLAUDE_PROJECT_DIR/skills.lock" ]; then
    emit "skills: skipped — no skills.lock in $CLAUDE_PROJECT_DIR (project opted out of Codex Cloud skill delivery)" success
  fi
fi

# --- locate the lock(s) ----------------------------------------------------
# The project directory Claude Code named is the whole search, and it is not
# always a repo: a session opened on several repos sets it to their PARENT
# (ADR 0005), where the only locks in the session sit one level down. So:
#
#   own lock ->              [$CLAUDE_PROJECT_DIR/skills.lock]
#   else, project dir set -> every immediate CHILD REPOSITORY's, sorted
#   else (dir UNSET) ->      [$SELF_ROOT/skills.lock], if it is a file
#
# CHILDREN of the project dir, never SIBLINGS of anything, and one level only.
# A sibling scan reaches whatever happens to sit beside the project — a scratch
# clone, a vendored checkout, another customer's tree — and lets a directory
# nobody attached to this session decide what gets written into $HOME;
# recursing reaches `node_modules`. Children-of-the-named-project-dir is also
# exactly the shape the multi-repo session has.
#
# A CONTRIBUTING CHILD IS A REAL DIRECTORY, A GIT REPOSITORY ROOT, AND NOT AN
# ALIAS OF ONE ALREADY READ. "Any immediate subdirectory" was the first rule
# tried and it is not narrow enough to keep the two promises in the paragraph
# above — measured, not theorised:
#
#   * `*/` MATCHES A SYMLINK to a directory and `[ -d ]` follows it, so a child
#     symlink pointing outside the project installed from a tree no session ever
#     attached, and one pointing at `..` read a lock ABOVE the project dir and
#     installed from it. Both under a clean `skills: 1/1 … — OK`. That is
#     "children, never siblings" and "nothing can walk upward" being false at
#     the same time, so the predicate is what changes rather than the comment.
#   * A SESSION'S ATTACHED REPOS ARE CLONES. `testdata/`, `fixtures/`,
#     `vendor/`, `.claude/` and `.github/` are not, and a `skills.lock` sitting
#     in one of them is a fixture or a vendored copy rather than a declaration
#     this session made. Requiring `<child>/.git` is what restores this file's
#     own promise that a lockless project is a project that did not opt in —
#     the promise ADR 0007 cites as making a user-scope wiring safe. `.git` is
#     accepted as a FILE as well as a directory: that is how a worktree and a
#     submodule spell it.
#   * DEDUPED BY RESOLVED LOCK PATH, so one physical lock discovered under two
#     names cannot starve $MAX_LOCKS or inflate the verdict's lock count.
#
# Every skip that COSTS something — a child carrying a `skills.lock` that this
# run did not read — is named in the verdict, the same rule the caps follow. A
# child with no lock is not a skip at all: it is the ordinary case, and naming
# every `docs/` and `node_modules/` would degrade every healthy session.
#
# Mirrors `discover_locks` in the skills-doctor's check_provenance.py — own lock
# wins, one level, real directories, git repository roots, deduped — so the hook
# and the diagnostic that judges it cannot disagree about what a session
# contains. A doctor that discovers a lock the hook ignores reports on an
# expectation nothing will ever deliver.
#
# The $SELF_ROOT fallback applies ONLY when CLAUDE_PROJECT_DIR is UNSET. When a
# session names a project dir, that dir plus its immediate children is the whole
# search and a lockless project is a project that did not opt in — falling back
# to the hook's own repo there would install THIS registry's skills into every
# session that merely borrowed the file. The fallback is for the invocation that
# names no project at all (a hand run, a harness that does not set it), which is
# the sequencing constraint that makes a user-scope wiring of this hook safe to
# write: such a wiring fires everywhere, and everywhere-without-a-lock has to
# install nothing.

# resolve_lock_path <path> — <path> with its DIRECTORY canonicalised.
#
# Resolution rather than plain string handling is what makes a symlinked project
# dir and the directory it points at read as ONE place: the verdict then names a
# path the reader can paste, not the spelling the environment happened to use.
resolve_lock_path () {
  local raw="$1" dir base resolved
  dir="$(dirname -- "$raw")"
  base="$(basename -- "$raw")"
  if resolved="$(cd -- "$dir" >/dev/null 2>&1 && pwd -P)"; then
    printf '%s/%s' "$resolved" "$base"
  else
    # Nothing to canonicalise — the directory does not exist. Keep the literal
    # path so the verdict still names something the reader can act on.
    printf '%s' "$raw"
  fi
}

# How many discovered locks are read. The measured multi-repo session had 14
# repos, so a cap anywhere near MAX_SOURCES would break the real shape; what
# this bounds is a project directory with hundreds of children. Over the cap the
# first $MAX_LOCKS in sorted order are read and the rest are NAMED in the
# verdict — a cap that is not silent. A dropped lock contributes no rows and no
# claims, so nothing it once installed becomes a prune candidate, which is the
# safe direction of the same rule as a rejected lock.
#
# Deliberately NOT spelled `MAX_SOURCES`: that constant is the PER-LOCK
# federation cap, it is read back out of this file by the doctor's
# `test_the_source_limits_are_the_hooks_own` with `^MAX_SOURCES = `, and it must
# keep meaning exactly what the generator's copy of it means.
MAX_LOCKS=32

LOCKS=()
SEARCHED=()
DROPPED_LOCKS=()
SCOPE=""
# Set when the child enumeration could not be completed — see the block below.
#
# AN ARRAY, JOINED AT THE END, because this used to be a bare assignment and
# three unsearchable children therefore reported as one: each `continue`
# overwrote the last, so the verdict named the final child and silently dropped
# the rest. `SKIPPED_CHILDREN` already accumulated; this is the same treatment,
# and the scalar below is still what every `[ -n "$scan_incomplete" ]` test
# reads so no call site had to learn about the array.
SCAN_INCOMPLETE=()
scan_incomplete=""
# How many child repositories carry a lock this run DELIBERATELY did not read,
# because the project directory had its own. Kept apart from $scan_incomplete
# because it suppresses the prune for a DIFFERENT reason and must not borrow
# that clause`s words: nothing here failed. The scan was not incomplete, it was
# not attempted — "could not fully enumerate" would be a false statement about a
# run that chose not to look, and the operator would go hunting a permissions
# problem that does not exist.
unread_child_locks=0
# Children that CARRIED a skills.lock this run refused to read, with the reason,
# and the count of those whose own NAME is why. They are apart because one of
# them can be named in the verdict and the other cannot: see `unsafe_children`.
SKIPPED_CHILDREN=()
unsafe_children=0
# Every resolved lock path this scan has already considered, read or dropped —
# the dedupe key, kept as its own list so a duplicate arriving past $MAX_LOCKS
# is not counted a second time in the dropped clause either.
SEEN_LOCKS=()
# The project dir canonicalised — see the child walk below for why a path this
# scan names cannot be built by appending to `$CLAUDE_PROJECT_DIR`. Declared out
# here, defaulted to the raw value, because the clause that renders the skips is
# rendered after both branches and `set -u` makes an unset name fatal.
project_real="${CLAUDE_PROJECT_DIR:-}"

# lock_file_is_refusable <path> — the reason this lock file may not be read, or
# empty. THE SAME TEST AT EVERY SITE THAT OPENS A LOCK, which is the whole point
# of it being a function: the child loop grew this rule first and the two
# OWN-LOCK sites did not, so `$CLAUDE_PROJECT_DIR/skills.lock` as a symlink still
# installed a lock from outside the project under a clean `skills: 1/1 … — OK`.
# That is the more common path, not the rarer one — a single-repo session sets
# the project dir to the repo itself — so the guard was added to the wrong half
# first. `[ -f ]` follows symlinks, which is why this needs its own `-L`.
lock_file_is_refusable () {
  if [ -L "$1" ]; then
    printf '%s' "its skills.lock is a symlink, which can name a file outside this project"
  elif [ -e "$1" ] && [ ! -f "$1" ]; then
    printf '%s' "its skills.lock is not a regular file"
  fi
}

# child_carries_lock <child> — true if the child carries a skills.lock IN ANY
# SHAPE. ONE ANSWER, USED BY EVERY ARM, and that is the whole point of it being
# a function rather than a test repeated five times.
#
# The arms that decide whether to NAME a skipped child were asking `[ -f
# "$child/skills.lock" ]`, and `-f` is false for a DANGLING symlink and for a
# DIRECTORY named `skills.lock`. The newest arm already knew this — its own
# comment says testing `-f` first "drops both SILENTLY, and a repo that still
# ships a lock then reads exactly like a repo that never opted in" — but the
# three OLDER arms (the control-character one, the symlinked-child one, and the
# not-a-git-repository one) were never brought along. So a child carrying a
# non-regular lock was dropped with nothing said whenever it also tripped one of
# those three, and the prune-suppression cost landed inconsistently: the same
# shape suppressed pruning in one arm and not in another, decided by whether a
# `.git` happened to be present.
#
# `-e` covers a regular file, a directory and a live symlink; `-L` adds the
# dangling one, which `-e` cannot see. Together they answer "did this repo opt
# in", which is the question every arm is actually asking — separately from
# "may this lock be read", which stays `lock_file_is_refusable`'s job.
#
# THE CALLER MUST HAVE ESTABLISHED SEARCHABILITY FIRST. Every test here answers
# false inside a directory this hook may not search, which is indistinguishable
# from a genuine absence — see the walk below, where that probe now comes first
# for exactly this reason.
child_carries_lock () {
  [ -e "$1/skills.lock" ] || [ -L "$1/skills.lock" ]
}

if [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
  own="$(resolve_lock_path "$CLAUDE_PROJECT_DIR/skills.lock")"
  SEARCHED+=("$(clamp "$own")")
  own_refused="$(lock_file_is_refusable "$CLAUDE_PROJECT_DIR/skills.lock")"
  if [ -n "$own_refused" ]; then
    # NOT a fall-through to the child scan. A project that ships a `skills.lock`
    # has opted in, and refusing to READ that file does not turn it into a
    # project that did not — treating it as lockless would silently install a
    # DIFFERENT set of skills (its children's) than the one it declared, chosen
    # by the refusal. So the run ends at the no-lock verdict with the reason
    # named, which is the fail-closed direction.
    SCOPE="; the project directory's own skills.lock was not read ($own_refused)"
  elif [ -f "$own" ]; then
    LOCKS=("$own")
    # A PROJECT WITH ITS OWN LOCK STILL HAS TO ASK WHETHER IT IS THE WHOLE
    # SESSION. Discovery is "own lock if the project has one, else every child
    # repository's" — and because the child walk lives entirely in that `else`,
    # taking this branch used to mean no child was ever enumerated. None of the
    # four `authority_lost` conditions could fire either, since all four are
    # about things the walk FOUND. So `claims.nul` survived at full scope, the
    # orphan prune ran against a session this run had not looked at, and every
    # skill the child repos had installed was reaped — under a clean `— OK`,
    # with no DEGRADED and no problem clause. Measured: two child repos present
    # and valid throughout, then ONE file added at the parent level, and the
    # next run removed both their skills while reporting `1/1 … — OK`.
    #
    # This is NOT the residual ADR 0007 already documents. That one is
    # cross-session ("a union session installs the union, a later single-repo
    # session reaps the names its own lock lacks"); here there is no later
    # session — same project directory, same children, present and readable, in
    # a run that simply declined to look at them. It matters more under a
    # user-scope wiring, where one `$HOME` alternates between "project dir = the
    # parent, N child locks" and "project dir = one repo, its own lock", and
    # every crossing reaps the other shape's skills.
    #
    # The rule this extends is the one already written above for an incomplete
    # enumeration: INSTALLING ON PARTIAL INFORMATION IS FINE; DELETING ON IT IS
    # NOT. A project that did not enumerate its children cannot account for the
    # session, so it claims authority over nothing — it installs its own lock's
    # skills and prunes none. "A lockless project is a project that did not opt
    # in" does not cover a project that DID, which is why the own-lock branch
    # needs its own answer rather than inheriting the `else` branch's.
    #
    # Deliberately a CHEAP probe, not the full walk: this asks only whether any
    # immediate child is a git repository carrying a lock in any shape. It reads
    # no lock, names no child, and changes nothing about what gets installed —
    # its single effect is to suppress the prune and say so.
    if [ "$MODE_CODEX_CLOUD" -eq 0 ] && [ -r "$CLAUDE_PROJECT_DIR" ] && [ -x "$CLAUDE_PROJECT_DIR" ]; then
      dotglob_was_on=0
      shopt -q dotglob && dotglob_was_on=1
      shopt -s dotglob
      unpruned_children=0
      for child in "$CLAUDE_PROJECT_DIR"/*/; do
        [ -d "$child" ] || continue
        child="${child%/}"
        [ -x "$child" ] && [ -r "$child" ] || continue
        [ -e "$child/.git" ] || continue
        if child_carries_lock "$child"; then
          unpruned_children=$((unpruned_children + 1))
        fi
      done
      [ "$dotglob_was_on" -eq 1 ] || shopt -u dotglob
      unread_child_locks="$unpruned_children"
    fi
  else
    # A DISCOVERY SCAN THAT MISSES A REPO MUST NOT MAKE THAT REPO'S SKILLS
    # REAPABLE. This is the AGENTSKILLS_BUNDLE rule one level up: narrowing
    # means "install a subset", never "this subset is now the whole truth". If
    # enumeration is incomplete the run discovers FEWER locks, `claims.nul`
    # shrinks, and the previously-installed skills of the repo that was missed
    # stop having an owner in this run — so the orphan prune at the bottom would
    # delete them. A transient permissions error must not reap a repo.
    #
    # So an enumeration that cannot be completed suppresses the prune for this
    # run (by claiming authority over nothing) and SAYS so, exactly as an
    # unreadable install record already does. Installing on partial information
    # is fine; deleting on it is not.
    #
    # DETECTED, not assumed: a project dir this hook cannot read or search, and
    # a child directory it cannot search — the permission shapes. A dangling or
    # looping symlink is deliberately NOT counted: `*/` never matches one, and a
    # path that cannot be followed cannot be holding a lock, so that absence is
    # knowable rather than uncertain. A clean scan that finds ZERO child locks
    # is likewise not an error — it is the ordinary no-lock case below.
    if [ ! -r "$CLAUDE_PROJECT_DIR" ] || [ ! -x "$CLAUDE_PROJECT_DIR" ]; then
      SCAN_INCOMPLETE+=("$CLAUDE_PROJECT_DIR cannot be read or searched")
    fi
    # `*/` matches directories only, and bash sorts a glob (LC_COLLATE) — the
    # ORDER is load-bearing, not tidiness: the install record lets the last
    # writer win and deliberately carries no timestamp, so two identical runs
    # that visited the locks in different orders would write different bytes.
    #
    # dotglob because the doctor's copy of this rule uses `iterdir()`, which
    # sees dotted directories; bash's `*` skips them unless it is on. `.` and
    # `..` stay excluded either way, so nothing can walk upward.
    dotglob_was_on=0
    shopt -q dotglob && dotglob_was_on=1
    shopt -s dotglob
    children=0
    # The project dir CANONICALISED, so a child this scan names is spelled the
    # way `resolve_lock_path` spells one. `$CLAUDE_PROJECT_DIR` arrives from the
    # environment in whatever form the harness used, and under Git Bash that is
    # a native `C:\...` path — appending `/name` to it produces a mixed-separator
    # string that is not any path the reader can paste and not one any other
    # verdict clause would print. Same `cd -P` as `resolve_lock_path`, for the
    # same reason, and it also collapses a symlinked project dir onto the
    # directory it points at.
    project_real="$(cd -- "$CLAUDE_PROJECT_DIR" >/dev/null 2>&1 && pwd -P)" \
      || project_real="$CLAUDE_PROJECT_DIR"
    for child in "$CLAUDE_PROJECT_DIR"/*/; do
      [ -d "$child" ] || continue
      # THE TRAILING SLASH `*/` LEAVES BEHIND IS STRIPPED HERE, ONCE, and every
      # test below uses the stripped name — because `[ -L "dir/" ]` is FALSE
      # even when `dir` is a symlink (the trailing slash makes the shell resolve
      # it), so a symlink guard written against the glob's own spelling compiles,
      # reads correctly, and silently never fires.
      child="${child%/}"
      # A NAME IS NOT TRUSTED TEXT, and it is rejected HERE rather than escaped
      # on the way out. Child directory names flow into `additionalContext` —
      # the model's trusted session context — through the `across N locks (…)`
      # clause, so a name carrying a newline forges whole extra lines inside an
      # otherwise clean `— OK` verdict: measured, a 3-line verdict whose second
      # line read `skills: 99 of 99 from nowhere - OK` and whose third gave the
      # model an instruction. JSON-escaping does not help — `json.dumps` renders
      # `\n` correctly and the model still reads a new line.
      #
      # The offending name is NOT echoed into the skip clause: repeating it is
      # exactly the thing being prevented. The count is the report, and the
      # directory it was found in is already named by $CLAUDE_PROJECT_DIR.
      #
      # `[[:cntrl:]]` ALONE IS NOT THE CLASS, and the gap is locale-dependent so
      # it cannot be read off the pattern. Measured on bash 5.2: under
      # `LC_ALL=C.utf8` that class matches U+0085, U+2028 and U+2029, and under
      # `LC_ALL=C` — or with LC_ALL unset, which is this hook`s own surface, a
      # remote container reporting LC_CTYPE=POSIX — it matches none of them. The
      # hook sets no locale, so the deployment it exists for is the one where the
      # guard was weakest, and a name carrying U+2028 landed in the verdict in
      # full. `str.splitlines()` splits on all three, which is exactly what the
      # suite`s own `len(verdict.splitlines()) == 1` assertion is written on.
      #
      # So the three are matched as their literal UTF-8 byte sequences, which no
      # locale can reinterpret, ALONGSIDE the class rather than instead of it.
      # THE NAME IS CLASSIFIED HERE AND ECHOED NOWHERE, so that every arm below
      # can consult one flag instead of each re-deciding whether this name is
      # safe to print. The rejection reasoning is unchanged and is written out
      # above; what moved is only WHEN it is decided, because the searchability
      # probe now has to run before any question about the lock and must not
      # itself echo an unsafe name.
      name_is_unsafe=0
      case "$child" in
        *[[:cntrl:]]* | *$'\xc2\x85'* | *$'\xe2\x80\xa8'* | *$'\xe2\x80\xa9'*)
          name_is_unsafe=1
          ;;
      esac
      # SEARCHABILITY FIRST — BEFORE the name arms, not merely before the `.git`
      # test. The old ordering put the control-character and symlink arms above
      # this probe, and each decided whether to NAME the child by asking
      # `[ -f "$child/skills.lock" ]` — a test that cannot see through a
      # directory it may not search. So a child that was BOTH unsearchable AND
      # either symlinked or control-character-named was dropped with nothing
      # said and `$scan_incomplete` left empty: measured as uid 65534, a
      # control-character-named unsearchable child carrying a lock reported a
      # clean `skills: 1/1 … — OK` and never incremented `unsafe_children`.
      # That is the worst combination available — a child whose NAME is an
      # injection attempt made completely invisible by also removing its
      # permissions, against a design whose stated mitigation is "the count is
      # the report".
      #
      # The original reason for this probe preceding the `.git` test is
      # unchanged and still applies: `[ -e ]` inside an unsearchable directory
      # answers false, so testing for the repository first would report an
      # unsearchable CLONE as "not a git repository" — a named, final-sounding
      # skip — instead of suppressing the prune.
      if [ ! -x "$child" ] || [ ! -r "$child" ]; then
        # NAMED ONLY IF THE NAME IS SAFE. This clause is pure bash and reaches
        # `additionalContext` without passing the reader`s sanitiser, so the
        # arm that exists to keep a hostile name out of the verdict cannot be
        # allowed to leak it through the incomplete-scan clause instead. The
        # count and the project directory are the report, exactly as in the
        # control-character arm itself.
        if [ "$name_is_unsafe" -eq 1 ]; then
          SCAN_INCOMPLETE+=("a child directory of $project_real whose name holds a control character cannot be read or searched")
        else
          SCAN_INCOMPLETE+=("$project_real/${child##*/} cannot be read or searched")
        fi
        continue
      fi
      # SEARCHED, and counted only now: `children` used to be incremented at the
      # top of the loop, so "also searched the N immediate child directories"
      # counted the ones this walk refused to search as well — overstating, in a
      # clause whose whole job is to say what was covered.
      children=$((children + 1))
      # From here the child is searchable, so this answer is knowable rather
      # than a false negative — see `child_carries_lock` for why it is asked
      # once instead of five times, and what the three older arms were missing.
      carries_lock=0
      if child_carries_lock "$child"; then carries_lock=1; fi
      if [ "$name_is_unsafe" -eq 1 ]; then
        if [ "$carries_lock" -eq 1 ]; then
          unsafe_children=$((unsafe_children + 1))
        fi
        continue
      fi
      if [ -L "$child" ]; then
        if [ "$carries_lock" -eq 1 ]; then
          SKIPPED_CHILDREN+=("$(clamp "$project_real/${child##*/}") (a symlink, not a directory in this project)")
        fi
        continue
      fi
      if [ ! -e "$child/.git" ]; then
        if [ "$carries_lock" -eq 1 ]; then
          SKIPPED_CHILDREN+=("$(clamp "$project_real/${child##*/}") (not a git repository)")
        fi
        continue
      fi
      # THE LOCK FILE GETS THE SAME SYMLINK RULE AS THE CHILD DIRECTORY, and it
      # needs its OWN test because `[ -f ]` FOLLOWS symlinks. Without this the
      # child-symlink rule above reads as if it closed the aliasing question and
      # does not: a child can be a real, non-symlinked, git-rooted directory
      # whose `skills.lock` is a symlink pointing anywhere at all.
      #
      # Measured on the version without it: a child repo whose committed
      # `skills.lock` was a mode-120000 symlink to `../../outside/skills.lock`
      # installed that outside lock's skills under a clean `skills: 1/1 … — OK`,
      # and the verdict named the IN-PROJECT path, because `resolve_lock_path`
      # canonicalises the DIRECTORY and the thing actually opened is the FILE.
      # That is the same "a symlink read a lock ABOVE the project directory"
      # ADR 0007's own correction says was closed — closed one level too high.
      # Two independent adversarial lenses reached it separately.
      #
      # `-L` BEFORE `-f`, deliberately: `-f` is false for a dangling symlink and
      # for a directory named `skills.lock`, so testing `-f` first drops both
      # SILENTLY, and a repo that still ships a lock then reads exactly like a
      # repo that never opted in. Every skip that costs something is named.
      child_refused="$(lock_file_is_refusable "$child/skills.lock")"
      if [ -n "$child_refused" ]; then
        SKIPPED_CHILDREN+=("$(clamp "$project_real/${child##*/}") ($child_refused)")
        continue
      fi
      [ -f "$child/skills.lock" ] || continue
      candidate="$(resolve_lock_path "$child/skills.lock")"
      # NOT unreachable, and this comment used to say it was. It claimed "two
      # distinct real directories cannot resolve to one path, so this can only
      # fire if aliasing is ever let back in" — but `resolve_lock_path`
      # canonicalises the dirname only, so any alias living in the BASENAME
      # slipped straight past it. With symlinked locks now refused above, what
      # remains is a HARD link: two real files, one inode, two distinct resolved
      # paths, and no way to tell in pure bash without `stat` (which the
      # tool-less PATH farm does not have).
      #
      # That residual is bounded in a way the symlink one was not. A hard link
      # shares the inode, so there is no second set of bytes to smuggle in and
      # nothing outside the project that a reader would be surprised by; the
      # cost is only that one physical lock can occupy several of the $MAX_LOCKS
      # slots — which N ordinary COPIES of a lock achieve anyway, and which the
      # cap already names in the verdict when it drops something.
      #
      # So this guard is live, not a belt: it is what collapses the case the
      # symlink rule cannot see, and the thing it prevents — one lock read N
      # times, starving $MAX_LOCKS — is otherwise invisible in a verdict.
      seen_lock=0
      if [ "${#SEEN_LOCKS[@]}" -gt 0 ]; then
        for seen_path in "${SEEN_LOCKS[@]}"; do
          if [ "$seen_path" = "$candidate" ]; then seen_lock=1; break; fi
        done
      fi
      if [ "$seen_lock" -eq 1 ]; then continue; fi
      SEEN_LOCKS+=("$candidate")
      if [ "${#LOCKS[@]}" -lt "$MAX_LOCKS" ]; then
        LOCKS+=("$candidate")
      else
        DROPPED_LOCKS+=("$(clamp "$candidate")")
      fi
    done
    [ "$dotglob_was_on" -eq 1 ] || shopt -u dotglob
    # The array collapsed to the scalar every later test reads. Done once, here,
    # so `[ -n "$scan_incomplete" ]` keeps its meaning at all four call sites
    # without any of them learning that several reasons can now accumulate.
    if [ "${#SCAN_INCOMPLETE[@]}" -gt 0 ]; then
      scan_incomplete="$(join_names "${SCAN_INCOMPLETE[@]}")"
    fi
    SCOPE="; also searched the $children immediate child $(plural "$children" directory directories) of $CLAUDE_PROJECT_DIR"
    # Said HERE too, not only in the problem clause far below: this branch can
    # end at the no-lock verdict, which exits, and "searched 0 children" would
    # otherwise read as a clean scan that found nothing rather than as a scan
    # that could not be made.
    if [ -n "$scan_incomplete" ]; then
      SCOPE="$SCOPE (INCOMPLETE: $scan_incomplete)"
    fi
  fi
else
  own="$(resolve_lock_path "$SELF_ROOT/skills.lock")"
  SEARCHED+=("$(clamp "$own")")
  # The third site that opens a lock, and it gets the same rule for the same
  # reason — a hand run with no project dir is still a run that must not read a
  # lock from somewhere the reader did not look.
  own_refused="$(lock_file_is_refusable "$SELF_ROOT/skills.lock")"
  if [ -z "$own_refused" ] && [ -f "$own" ]; then LOCKS=("$own"); fi
  SCOPE="; CLAUDE_PROJECT_DIR is unset, so only the repo that ships this hook was searched"
  if [ -n "$own_refused" ]; then
    SCOPE="$SCOPE (and $own_refused)"
  fi
fi

# A child this run refused to read that WAS carrying a lock. Rendered once and
# used twice — appended to $SCOPE for the no-lock verdict, which exits before
# the problem list below exists, and pushed into that list on every other path.
# A cap names what it dropped; so does a trust rule, or "your repo delivered
# nothing" is a conclusion the reader has to reach unaided.
SKIPPED_CLAUSE=""
if [ "${#SKIPPED_CHILDREN[@]}" -gt 0 ]; then
  SKIPPED_CLAUSE="${#SKIPPED_CHILDREN[@]} child $(plural "${#SKIPPED_CHILDREN[@]}" directory directories) carrying a skills.lock $(plural "${#SKIPPED_CHILDREN[@]}" was were) not read ($(join_names "${SKIPPED_CHILDREN[@]}"))"
fi
if [ "$unsafe_children" -gt 0 ]; then
  unsafe_clause="$unsafe_children child $(plural "$unsafe_children" directory directories) carrying a skills.lock in $project_real $(plural "$unsafe_children" was were) not read: the directory name holds a control character, and this verdict does not repeat such a name"
  if [ -n "$SKIPPED_CLAUSE" ]; then
    SKIPPED_CLAUSE="$SKIPPED_CLAUSE; $unsafe_clause"
  else
    SKIPPED_CLAUSE="$unsafe_clause"
  fi
fi
if [ -n "$SKIPPED_CLAUSE" ]; then
  SCOPE="$SCOPE ($SKIPPED_CLAUSE)"
fi

# TWO HEADLINES, because "no skills.lock found" is FALSE when one was found and
# refused — and the remediation that follows it is then worse than useless.
# Measured on the single-headline version, against a project whose `skills.lock`
# was a symlink: the verdict said `no skills.lock found` and, three clauses
# later, `the project directory's own skills.lock was not read`, contradicting
# itself in one sentence. Worse, a reader who ran the suggested generator wrote
# THROUGH the symlink — python's `open(…, "w")` follows one — so the tool exited
# 0, the lock really was regenerated, the symlink survived, and the next session
# emitted the byte-identical verdict. A loop the reader cannot leave by following
# the instruction.
#
# `$SCOPE` already carries the reason; what changes here is the headline and the
# remedy, so the two halves of the sentence agree about what happened.
if [ "${#LOCKS[@]}" -eq 0 ]; then
  if [ -n "${own_refused:-}" ]; then
    emit "skills: DEGRADED — the skills.lock this session would use was found but not read, looked in $(join_names "${SEARCHED[@]}") (replace it with a regular file; regenerating it in place writes THROUGH a symlink and changes nothing)$SCOPE$LEFT_IN_PLACE"
  fi
  emit "skills: DEGRADED — no skills.lock found, looked in $(join_names "${SEARCHED[@]}") (generate it with scripts/generate_skills_lock.py)$SCOPE$LEFT_IN_PLACE"
fi

LOCK="${LOCKS[0]}"
LOCK_DIR="$(cd -- "$(dirname -- "$LOCK")" >/dev/null 2>&1 && pwd -P)"
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$LOCK_DIR}"
# Resolved, because the collision guard below compares it against lock
# directories that WERE resolved, and a project dir reached through a symlink
# would otherwise read as a second, different repo.
PROJECT_DIR_REAL="$(cd -- "$PROJECT_DIR" >/dev/null 2>&1 && pwd -P)" || PROJECT_DIR_REAL="$PROJECT_DIR"

# What a verdict calls "the lock". With one there is a file to name, and every
# single-lock verdict says exactly what it has always said; with several there
# is no single file and listing them is the honest replacement.
if [ "${#LOCKS[@]}" -gt 1 ]; then
  LOCK_LABEL="$(join_names "${LOCKS[@]}")"
else
  LOCK_LABEL="$LOCK"
fi

# AGENTSKILLS_REPO / AGENTSKILLS_REF address THE primary source. With N locks
# there are N primaries: applying the override to one is a guess about which,
# and applying it to all silently repoints every attached repo at one registry
# and one ref — which is how a debug knob turns into an unpinned session-wide
# substitution. They are debug knobs, so an ambiguous case is refused rather
# than resolved. With exactly one lock nothing changes.
override=""
if [ -n "${AGENTSKILLS_REPO:-}" ]; then override="AGENTSKILLS_REPO"; fi
if [ -n "${AGENTSKILLS_REF:-}" ]; then
  if [ -n "$override" ]; then override="$override and AGENTSKILLS_REF"; else override="AGENTSKILLS_REF"; fi
fi
if [ -n "$override" ] && [ "${#LOCKS[@]}" -gt 1 ]; then
  emit "skills: DEGRADED — $override is set and this session discovered ${#LOCKS[@]} locks ($(join_names "${LOCKS[@]}")); that override names ONE lock's primary registry and there is no single primary here (unset it, or start a session on one repo)$LEFT_IN_PLACE"
fi

# --- prerequisites ---------------------------------------------------------
# Only the two the hook needs to READ the lock and to know where it installs.
# `git` is checked later, immediately before the fetch that needs it, so that
# its failure path can still purge the destinations the lock names — a
# prerequisite check that fires before the lock is read cannot.
if ! command -v python3 >/dev/null 2>&1; then
  emit "skills: DEGRADED — python3 not found on PATH (needed to read the lock and verify digests; install python3)$LEFT_IN_PLACE"
fi
if [ -z "${HOME:-}" ]; then
  if [ "$MODE_CODEX_CLOUD" -eq 1 ]; then
    emit "skills: DEGRADED — HOME is unset (needed to locate ~/.agents/skills; export HOME)$LEFT_IN_PLACE"
  fi
  emit "skills: DEGRADED — HOME is unset (needed to locate ~/.claude/skills; export HOME)$LEFT_IN_PLACE"
fi

# Known this early because every failure path from here on has to be able to
# REMOVE from it. Deliberately not created yet: a lock rejected at the trust
# boundary must leave no trace at all, not an empty ~/.claude/skills.
if [ "$MODE_CODEX_CLOUD" -eq 1 ]; then
  DEST="$HOME/.agents/skills"
  PROJECT_SKILLS_DIR=".agents/skills"
else
  DEST="$HOME/.claude/skills"
  PROJECT_SKILLS_DIR=".claude/skills"
fi

tmp="$(mktemp -d)" || emit "skills: DEGRADED — could not create a temp directory (check ${TMPDIR:-/tmp})$LEFT_IN_PLACE"
# The cleanup runs only in the shell that OWNS $tmp. bash runs an inherited
# EXIT trap in a background subshell that is signaled before it has reset the
# traps it was forked with, and run_git's watchdog (the branch for a PATH with
# no `timeout`) is exactly that: forked, then sent TERM as soon as git returns.
# Unguarded, the watchdog now and then removed $tmp under the hook, the next
# `git -C "$tmp/reg-N"` failed with "cannot change to", and a reachable
# registry was reported as "could not fetch". `$$` stays the main shell's pid
# in every subshell; the `sh` the substitution execs reports, as its parent,
# the pid of whichever shell is running this trap. They are equal only in the
# main shell. Not $BASHPID: bash 3.2 has none. `/bin/sh`, not a PATH lookup:
# on Windows a PATH with Git\bin ahead of Git\usr\bin finds Git for Windows'
# native sh.exe launcher, whose MSYS child reports the launcher as its parent,
# and a PATH with no `sh` at all would leave $tmp behind on every run. MSYS
# maps /bin to /usr/bin, and every POSIX system has /bin/sh. Where it is
# missing or cannot run (Termux), $tmp is kept: a leak, never an early delete.
trap '[ "$(exec /bin/sh -c '\''echo "$PPID"'\'')" = "$$" ] && rm -rf "$tmp"' EXIT

# A FIXED path in a world-writable directory, appended to with `>>`, is a file
# anyone can pre-create as a symlink and have this hook write through — and the
# hook appends plenty, including git's own stdout/stderr, which a cloned
# registry influences via `remote:` lines. `mktemp` gives an unpredictable name
# with no pre-existing target to follow. It sits OUTSIDE $tmp on purpose: $tmp
# is removed on exit, and the verdicts name $LOG for a reader to go and read
# after the session has started.
LOG="$(mktemp "${TMPDIR:-/tmp}/skills-bootstrap.XXXXXX")" || LOG="$tmp/skills-bootstrap.log"

# --- read + validate every discovered lock ---------------------------------
# Parsed with python3's stdlib json — never a hand-rolled shell parser — and
# every field that reaches a URL or a filesystem path is validated here, in one
# place, before bash ever sees it. Env overrides are applied on the same side
# of that boundary so they get the identical validation.
#
# A lock may name SEVERAL registries: `registry`/`ref`/`bundles` are the
# primary source, and an optional `sources` array adds federated ones (a bundle
# that lives in its own repo, on its own cadence — cms-platform's). Every one
# of them goes through the same validation below, because validating only the
# primary is precisely how the extra ones become the hole.
#
# ONE invocation for ALL discovered locks, never one per lock: a row's `index`
# field points into a GLOBAL source array, so concatenating per-lock streams
# would resolve every row from the second lock onward against the first lock's
# registries — installing one repo's bytes under another's name, with the only
# tripwire being the range check further down reporting the wrong cause.
#
# `-I` (isolated): see the header. Without it the project directory is on
# sys.path, and a `json.py` or `re.py` sitting there IS this reader's parser and
# validator.
# TWO spellings per lock, and the reason is a real one rather than belt and
# braces. Under Git Bash the shell's paths are MSYS ones (`/c/Users/...`, and
# `/tmp` is wherever the mount table says), which a NATIVE Windows python
# cannot open. `LOCK_PATH` survives that only because MSYS rewrites the values
# of environment variables when it spawns a native process — and it does NOT
# rewrite the CONTENT of a file. So the moment the lock list moved into
# `locks.nul` every Windows session started reporting
# `could not read <lock> (invalid JSON or a bad field)` with an ENOENT in the
# log, on a file sitting right there: 105 tests, one cause.
#
# `cygpath -m` is the deterministic answer — it asks the very shell the hook is
# running under, so it tracks the real mount table instead of guessing that
# `/c/` means `C:\` (which would be wrong for `/tmp` alone). Off Windows there
# is no cygpath and nothing to translate.
#
# The SECOND field is the spelling bash itself uses. Python echoes it back in
# `accepted.nul`, `rejected.nul` and the conflict notices, so every path that
# reaches a verdict, or is compared against `PROJECT_DIR_REAL` by the collision
# guard, is the one bash would have printed anyway. Converting on the way in and
# labelling on the way out is what keeps that one-directional.
CYGPATH="$(command -v cygpath 2>/dev/null || true)"
python_path () {
  if [ -n "$CYGPATH" ]; then "$CYGPATH" -m -- "$1" 2>/dev/null || printf '%s' "$1"
  else printf '%s' "$1"; fi
}
: >"$tmp/locks.nul"
for lock_path in "${LOCKS[@]}"; do
  printf '%s\0%s\0' "$(python_path "$lock_path")" "$lock_path" >>"$tmp/locks.nul"
done
if ! LOCK_PATH="$LOCK" LOCKS_PATH="$tmp/locks.nul" OUT_DIR="$tmp" python3 -I - <<'PY' >>"$LOG" 2>&1
import json, os, re, sys

out_dir = os.environ["OUT_DIR"]
only_bundle = os.environ.get("AGENTSKILLS_BUNDLE") or ""

# The locks to read. `LOCKS_PATH` is a NUL-framed file bash writes — a path may
# contain anything except a NUL, so nothing a discovered directory is NAMED can
# forge an extra entry.
#
# TWO fields per record: the path to OPEN and the path to SAY. They differ only
# under Git Bash, where the shell's `/c/Users/...` is not something a native
# Windows python can open — see the comment on `python_path` above for why a
# file's content does not get the rewrite an environment variable's value does.
# Opening one spelling and reporting the other is what keeps every path in a
# verdict, and every path the collision guard compares, in bash's own spelling.
#
# `LOCK_PATH` remains the SINGLE-LOCK spelling and is what this falls back to,
# which is what keeps this reader liftable: scripts/test_generate_skills_lock.py
# extracts it and runs it with only LOCK_PATH, OUT_DIR and PATH in the
# environment, and some forty validation tests ride on that. In that shape the
# two spellings are necessarily the same one.
# EXACTLY TWO MEMBERS, AND THE NARROWNESS IS THE POINT. This class has two
# consumers now, not one: `_write_records` scrubs it out of every NUL-framed
# stream, and the lock-label refusal in the read loop below is DERIVED from it,
# so whatever the writer would alter, the reader refuses instead. That coupling
# is what keeps a label the writer mangles from reaching bash — but it also means
# every character added here costs a whole lock, so the class has to be only what
# is load-bearing at THIS boundary.
#
#   * `\x00` is the one byte that can forge a record in a NUL-framed stream.
#     That is the framing forgery a registry field once carried into a rejection
#     message, desyncing the declared count and tripping the purge.
#   * A lone surrogate cannot be written by this file's own `encoding="utf-8"`
#     writer at all — it raises — so scrubbing it is what keeps `_write_records`
#     total, and refusing it is what keeps a label from being altered on the way
#     out. Bash's read-side `surrogateescape` can only ever produce U+DC80-DCFF,
#     which is inside this range.
#
# WHAT IS DELIBERATELY NOT HERE, having been here for one commit: the ASCII
# control bytes, `\x7f`, and U+0085/U+2028/U+2029. They forge a LINE, not a
# RECORD, and `emit` is the one funnel every verdict passes through — it scrubs
# the whole line-forging class there, which is where rendering belongs. Putting
# them here as well looked like defence in depth and was not: measured, a TAB
# anywhere in the lock path's ANCESTRY — a container image, a CI workspace, one
# odd component above the checkout — refused every lock in the session under
# `could not read … (invalid JSON or a bad field)`, pointing at a path `emit` had
# scrubbed so it did not exist, and telling the reader to run a generator that
# refuses that path too. Three false statements in one line, for a class that
# needs no scrub at this boundary.
#
# The narrower class was measured to be strictly better on the case that
# motivated the coupling: with a TAB in the ancestry the run installs, the label
# reaches `accepted.nul` with its real bytes, `REPO_OWNED_DIRS` matches, and the
# C3 shadowing guard FIRES and names the winner — where the wide class installed
# nothing and the pre-coupling version silently overwrote a repo-owned skill.
UNPRINTABLE = re.compile("[\x00\ud800-\udfff]")

# THE SAME NUMBER THE BASH SIDE CLAMPS TO, and it has to be: a fragment can
# reach the verdict through either surface, so a bound applied on one side only
# moves the amplification rather than removing it. Stated as a literal in both
# places on purpose — this reader is a heredoc, so it cannot import the shell
# variable, and a number derived at runtime would be one more thing to get
# wrong. `test_a_repo_derived_fragment_cannot_amplify_the_verdict` binds them.
MAX_ATOM = 160
# The BACKSTOP for a whole rejection reason, deliberately far looser than
# MAX_ATOM and deliberately not the primary bound. A reason is a sentence THIS
# READER composes around bounded atoms, so bounding the sentence is the same
# mistake the bash side already made once: it truncates the hook`s own words
# and leaves whichever borrowed value came first.
#
# Measured, and only on Windows, which is why it is written down: the
# "claimed by two sources" message interpolates a registry URL and THEN a
# position like `sources[1]`. Under a 160-character bound on the SENTENCE, a
# long Windows temp path filled the budget and the verdict stopped before
# `sources[1]` — losing the one part naming which source was at fault, in a
# healthy rejection with nothing hostile in it. #134 asked for a bound that
# does not change what a verdict says on a healthy run; that was not one.
MAX_REASON = 2000


def bounded(value, limit=MAX_ATOM):
    """A repo-derived VALUE, bounded, ready to interpolate into a message.

    THE ATOM, NEVER THE SENTENCE. Lock content has no length of its own — one
    padded skill key produced 200,338 bytes of `additionalContext` while the
    session read `1/1 ... installed` — so the value is cut here, where it is
    still just a value, and every message keeps its own wording intact however
    long the thing it is quoting was.

    The elision is SAID rather than silent: a value cut at a fixed width with
    no marker reads as the whole value, and a reader then goes looking for a
    path or a skill name that was never there.
    """
    text = value if isinstance(value, str) else str(value)
    if len(text) > limit:
        return "%s... (%d more)" % (text[:limit], len(text) - limit)
    return text


def clamp_reason(text):
    """A whole reason, bounded as a BACKSTOP — see MAX_REASON."""
    if len(text) > MAX_REASON:
        return "%s... (%d more)" % (text[:MAX_REASON], len(text) - MAX_REASON)
    return text


lock_paths = []
lock_labels = []
# Indices of locks whose own PATH could not be decoded — see the read loop.
UNDECODABLE = set()
locks_path = os.environ.get("LOCKS_PATH") or ""
if locks_path:
    # `errors="surrogateescape"`, and it is not tidiness: a child DIRECTORY NAME
    # carrying one byte that is not valid UTF-8 made this read raise
    # UnicodeDecodeError — at module scope, ~430 lines ABOVE the per-lock
    # boundary — so the whole reader died and EVERY honest repo in the session
    # got nothing, under a verdict telling all of them to regenerate their locks.
    # Measured, from a directory name alone: the lock beside it was byte-identical
    # to the honest one. That is the same "one hostile sibling denies delivery to
    # every honest repo" the per-lock `except Exception` was widened to stop,
    # reached through the path list instead of the lock content, which is why
    # "THE PER-LOCK BOUNDARY IS NOW TOTAL" was false as written.
    #
    # surrogateescape is the right answer rather than a rejection because these
    # bytes came FROM the filesystem and go straight back TO it: python re-encodes
    # them unchanged when it opens the path, so such a repo`s lock is read and
    # installed normally. Only the DISPLAY needs care, and `UNPRINTABLE` scrubs
    # the surrogates out of every record stream while `emit` scrubs the verdict.
    with open(locks_path, encoding="utf-8", errors="surrogateescape",
              newline="") as handle:
        fields = handle.read().split("\0")
    if fields and fields[-1] == "":
        fields.pop()                    # the NUL terminating the final field
    for at in range(0, len(fields) - 1, 2):
        lock_paths.append(fields[at])
        lock_labels.append(fields[at + 1])
        # A PATH THIS SESSION CANNOT DECODE GETS A POSITIONAL NAME, NOT A
        # SCRUBBED ONE, and the difference is not cosmetic. `surrogateescape`
        # above keeps the run alive, but it leaves lone surrogates in the label —
        # and `_write_records` replaces those with spaces on the way out, so the
        # label bash reads back out of `accepted.nul` is no longer the path bash
        # wrote in. `REPO_OWNED_DIRS` is built by taking `${label%/*}` of exactly
        # that value and comparing it against real directories, so a mangled
        # label silently disables the C3 shadowing guard for that repo: a skill
        # the repo owns in its own `.claude/skills` gets installed over it in the
        # flat personal store instead of being left alone.
        #
        # So the lock is REJECTED (below) rather than half-trusted, and its label
        # is replaced here with its position. Rejection is per-lock, so every
        # other repo in the session still installs — which is the promise this
        # whole boundary exists to keep — and the offending bytes are never
        # echoed, which is the rule the control-character guard already follows.
        # THE TEST IS `UNPRINTABLE` ITSELF, not a surrogate check, and that is a
        # correction rather than a flourish: this rule was first written for
        # surrogates alone, on the same day `UNPRINTABLE` was widened to also
        # scrub U+0085, U+2028 and U+2029 — so those three kept exactly the
        # mangling described above, one character class away from the fix. A PATH
        # may legitimately carry them (nothing validates a lock label, and a
        # filesystem accepts any byte but NUL). Measured: a project directory
        # whose real path held U+2028 stopped matching `PROJECT_DIR_REAL`, the C3
        # guard went silent, and a child repo's own `alpha` was overwritten in the
        # flat personal store under a clean `— OK`.
        #
        # Deriving the test FROM the scrub is what stops the two drifting again:
        # whatever `_write_records` would alter, this refuses instead.
        if UNPRINTABLE.search(fields[at] + fields[at + 1]):
            lock_labels[-1] = ("child %d of the project directory (a path this "
                               "session cannot render in a verdict)"
                               % (len(lock_paths) - 1))
            UNDECODABLE.add(len(lock_paths) - 1)
if not lock_paths:
    lock_paths = [os.environ["LOCK_PATH"]]
    lock_labels = list(lock_paths)

# Where a bundle's skills sit inside its own repo. This repo's shape is the
# default; a federated source keeps them wherever it keeps them.
DEFAULT_LAYOUT = "plugins/{bundle}/skills"
SOURCE_FIELDS = ("registry", "ref", "bundles", "layout")

# The four trust-boundary patterns. They are byte-identical to the generator's
# (_NAME_RE / _REF_RE / _URL_RE / _CONTROL_RE in generate_skills_lock.py), and
# test_the_two_validators_accept_the_same_set proves neither copy drifts: a lock
# the generator writes, this reader must accept, and vice-versa.
#
#   * NAME requires a LEADING ALPHANUMERIC, so a bundle or skill name can never
#     be '.' or '..' — the key 'adam/..' that made $name '..' and turned
#     `cp -R "$src" "$DEST/$name"` into a write to $HOME/.claude.
#   * URL is a real URL charset, not merely 'starts with https://'.
#   * CONTROL rejects EVERY whitespace/control byte in a registry, ref or
#     layout. It is DEFENCE IN DEPTH, not the fix for anything: the framing
#     forgery it was written for — a TAB or NEWLINE inside one field creating
#     extra records or shifting columns in the old positional TSV — is closed by
#     the NUL framing below, which no field's CONTENT can forge. And every
#     charset it guards (URL / NAME / REF, and the layout segment class) is
#     already ASCII-only, so removing this check today still rejects TAB, LF,
#     NBSP and SPACE. It becomes load-bearing only if one of those charsets is
#     ever widened — so widen one and you are relying on this line; do not
#     assume it is covering you before then.
NAME = r"[A-Za-z0-9][A-Za-z0-9._-]*"
REF = r"[A-Za-z0-9._/+:@-]+"
URL = r"(?:https|file)://[A-Za-z0-9._~:/?#@%!$&()*+,;=\[\]-]+"
CONTROL = re.compile(r"[\s\x00-\x1f\x7f]")
# Each source is fetched at SESSION START, so the list length is a stall
# multiplier: an unbounded one is an unbounded delay before the model can be
# used. Generous next to any real lock (this repo's has none; a consumer
# federating cms-platform has one).
#
# `skills` carries no equivalent cap, and that asymmetry is a decision rather
# than an oversight: a source costs a NETWORK ROUND TRIP before the session
# starts — unbounded in wall-clock time no matter how short the list — whereas a
# row costs only local work over a lock this repo already committed, linear and
# measurable (thousands of rows are seconds; twenty thousand, a 1.7MB lock, is
# tens of seconds). A cap also needs a number knowable in advance, and a
# legitimate bundle's row count is not one, so a row cap could only refuse an
# honest large lock — and authoring a lock big enough to matter already means
# write access to skills.lock, which costs far more than session-start latency.
#
# PER LOCK, and unchanged by the union: it counts FEDERATED sources (`extra`)
# only, it is spelled exactly once, and its literal text is what binds this file
# to the generator (test_hook_and_generator_share_the_source_cap) and to the
# skills-doctor (test_the_source_limits_are_the_hooks_own, which reads it back
# with `^MAX_SOURCES = ` and takes the FIRST match). A whole-run cap needs a
# different name, which is the next constant.
MAX_SOURCES = 8
# The whole-run cap, on DEDUPED fetches rather than on declared sources.
#
# It exists because MAX_SOURCES and FETCH_BUDGET were calibrated against each
# other on the one-lock assumption, and discovery breaks that arithmetic:
# eleven locks may each legally declare a primary plus eight federated sources,
# so 11 x (1 + 8) = 99 fetches are a VALID input to one 60-second FETCH_BUDGET,
# inside the 90-second hook timeout .claude/settings.json sets. Nothing in
# FETCH_BUDGET stops that — it stops the run, which means the locks late in the
# scan silently get nothing and no verdict has words for why.
#
# So the cap is on the deduped list, which is what makes it affordable at all:
# fourteen repos pinning agentskills@eb25bd6 are ONE clone. Over the cap, the
# rows that would need a further fetch are dropped and NAMED, never silently
# truncated.
MAX_FETCHES = 16


class LockRejected(Exception):
    """One lock is unusable. Every OTHER discovered lock still installs.

    Every condition that used to `sys.exit` the whole run raises this instead,
    with the identical message text — several tests read those strings back out
    of $LOG, and for the operator that message is the only statement of which
    field is wrong (the verdict renders one fixed sentence for any failure here).

    A rejected lock contributes NO rows and NO claims, and that is what keeps the
    fail-closed refusals fail-closed at one lock's width. The `synced` refusal is
    the one to check this against: it works by keeping that name out of
    `skills.nul` BEFORE the stream exists, so neither destructive consumer — the
    install loop's `rm -rf` nor `purge_locked_destinations` — can ever see it.
    Scoping it to its own lock preserves that exactly; it does not weaken it.

    Narrowing a previously run-wide refusal is deliberate, and this is the
    argument for it: discovery means the number of locks read is no longer the
    adopting repo's to control, so without per-lock degradation any one of
    fourteen attached repos could deny delivery to the other thirteen — a
    fragility the union would itself have introduced.
    """


def _no_control(value, where):
    if CONTROL.search(value):
        raise LockRejected("lock: %s must not contain whitespace or control characters" % where)


def remote_url(registry, where):
    """Validate a registry and return the git remote URL it stands for.

    A git remote is not an inert string: `ext::sh -c ...` is a remote helper
    git will happily execute. So restrict it to shapes we intend — OWNER/REPO
    on GitHub, or an explicit https:// / file:// URL matching a real URL charset
    (not merely 'starts with https://'). file:// exists so the hook's own tests
    can run against a local fixture with no network.
    """
    if not isinstance(registry, str) or not registry:
        raise LockRejected("lock: %s must be OWNER/REPO or an https:// / file:// URL" % where)
    _no_control(registry, where)
    if "://" in registry:
        if not re.fullmatch(URL, registry):
            raise LockRejected("lock: %s must be an https:// or file:// URL" % where)
        return registry
    if re.fullmatch(NAME + "/" + NAME, registry):
        return "https://github.com/%s.git" % registry
    raise LockRejected("lock: %s must be OWNER/REPO or an https:// / file:// URL" % where)


def clean_ref(ref, where):
    if not isinstance(ref, str) or not ref:
        raise LockRejected("lock: %s is missing or not a plausible git ref" % where)
    _no_control(ref, where)
    if not re.fullmatch(REF, ref):
        raise LockRejected("lock: %s is missing or not a plausible git ref" % where)
    return ref


def clean_layout(layout, where):
    """Validate a layout template and return it.

    A layout is joined onto the root of a tree this hook has just fetched from
    somewhere else, so it is the one source field that becomes a filesystem
    path: an absolute path or a '..' segment reads outside that tree entirely.
    '{bundle}' is the only placeholder that means anything — an unknown one
    survives substitution and names a directory that cannot exist, reporting
    the whole bundle as 'not installed' with nothing saying why.
    """
    if not isinstance(layout, str) or not layout:
        raise LockRejected("lock: %s must be a non-empty string" % where)
    _no_control(layout, where)
    literal = layout.replace("{bundle}", "")
    if "{" in literal or "}" in literal:
        raise LockRejected("lock: %s may only use the '{bundle}' placeholder" % where)
    for segment in layout.split("/"):
        if segment in ("", ".", "..") or not re.fullmatch(r"[A-Za-z0-9._{}-]+", segment):
            raise LockRejected("lock: %s must be a relative path with no '..' segment" % where)
    return layout


def read_lock(lock_path):
    """Validate ONE lock and stage its rows. Everything in here is per lock.

    Returns (sources, rows, claim): this lock's own source list, its rows as
    (key, digest, name, relpath, index-into-THIS-lock's-sources), and its own
    routing map. The caller merges; nothing here knows another lock exists.

    THE `claim` MAP MUST STAY PER LOCK. Two sibling repos both declaring the
    bundle `adam` is the ordinary fleet shape — it is what every consumer lock
    says — and merging their routing into one dict trips the
    "claimed by two sources" refusal below, rejecting the whole union. A union of
    individually valid inputs must not be invalid, and this is the one place
    where a plausible-looking simplification makes it so.
    """
    try:
        with open(lock_path, encoding="utf-8") as handle:
            lock = json.load(handle)
    except (OSError, ValueError) as exc:
        # A traceback here used to be survivable because there was one lock and
        # the run was over either way. With several it would take the whole
        # session's delivery down with it, so an unparseable file becomes this
        # lock's rejection like any other. A genuine BUG in this reader still
        # crashes loudly — only the shapes named here are caught.
        raise LockRejected("lock: could not be parsed as JSON (%s)" % exc)
    if not isinstance(lock, dict):
        raise LockRejected("lock: the top level must be an object")

    skills = lock.get("skills") or {}
    if not isinstance(skills, dict):
        raise LockRejected("lock: 'skills' must be an object")

    # The primary source. Env overrides sit on this side of the trust boundary
    # so they get the identical validation; they address the primary only, which
    # is the source they have always meant. Bash refuses the run outright when
    # either is set and more than one lock was discovered, so "the primary" is
    # never ambiguous by the time it is read here.
    primary = os.environ.get("AGENTSKILLS_REPO") or lock.get("registry") or ""
    sources = [{
        "name": primary,
        "ref": clean_ref(os.environ.get("AGENTSKILLS_REF") or lock.get("ref") or "", "'ref'"),
        "url": remote_url(primary, "'registry'"),
        "layout": DEFAULT_LAYOUT,
    }]

    extra = lock.get("sources")
    if extra is None:
        extra = []
    if not isinstance(extra, list):
        raise LockRejected("lock: 'sources' must be a list")
    if len(extra) > MAX_SOURCES:
        raise LockRejected("lock: 'sources' lists %d entries; at most %d are allowed — every one "
                           "is fetched before the session starts" % (len(extra), MAX_SOURCES))

    # ROUTING IS TOTAL: every bundle a skill row names is claimed by exactly one
    # source. The primary claims exactly its top-level `bundles` — at its own
    # index 0, before any federated source is read — and each extra source
    # claims exactly its own. Claimed by NOBODY, or by more than one, is a lock
    # error; there is no default index 0 to fall through to.
    #
    # Total rather than defaulted because THIS is the side that consumes a lock
    # authored elsewhere (a consumer carrying only the hook and a lock never runs
    # the generator's --check at all), so a lock whose routing has two readings
    # must be REFUSED, not resolved by a default that happens to look safe. The
    # default was not safe: `claim.get(bundle, 0)` sent an unclaimed bundle to
    # the primary silently, and seeding `claim` only from what the primary
    # explicitly listed meant a federated source could claim `adam` unopposed
    # whenever that list was omitted, empty or naming something else — every
    # adam/* row then fetched from the other repo under a clean
    # `skills: 1/1 … OK`. Requiring the primary's list the same way each extra
    # source's is already required (non-empty, real names) is what closes the
    # omitted/empty forms; the collision check below closes the form where the
    # primary still lists it. What remains — a source explicitly claiming a
    # bundle the primary does not list — is a single-reading route the lock
    # states outright and the verdict names the registry for, which is the most a
    # routing rule can do: it is structurally identical to the federation this
    # file exists to support.
    primary_bundles = lock.get("bundles")
    if not isinstance(primary_bundles, list) or not primary_bundles or not all(
            isinstance(bundle, str) and re.fullmatch(NAME, bundle) for bundle in primary_bundles):
        raise LockRejected(
            "lock: 'bundles' must be a non-empty list of bundle names — it is what "
            "says which bundles come from 'registry', and nothing is assumed for it")
    claim = {bundle: 0 for bundle in primary_bundles}

    for position, raw in enumerate(extra, start=1):
        where = "sources[%d]" % position
        if not isinstance(raw, dict):
            raise LockRejected("lock: %s must be an object" % where)
        # Unknown keys are an ERROR, not ignored — the same rule the generator
        # enforces. The hook is what consumes a lock authored elsewhere, so a
        # 'commit'/'branch' key added believing it pins something, read by
        # nothing, is precisely the appears-to-say-vs-is gap the lock exists to
        # close.
        unknown = sorted(set(raw) - set(SOURCE_FIELDS))
        if unknown:
            raise LockRejected(
                "lock: %s: unknown key(s) %s; a source carries exactly %s"
                % (where, ", ".join(repr(key) for key in unknown), ", ".join(SOURCE_FIELDS)))
        bundles = raw.get("bundles")
        if not isinstance(bundles, list) or not bundles or not all(
                isinstance(bundle, str) and re.fullmatch(NAME, bundle) for bundle in bundles):
            raise LockRejected("lock: %s.bundles must be a non-empty list of bundle names" % where)
        for bundle in bundles:
            # `len(sources)` is the index this source is about to take, so a
            # source listing the same bundle twice is not a collision with
            # itself.
            prior = claim.get(bundle)
            if prior is not None and prior != len(sources):
                held = sources[prior]["name"] or ("'registry'" if prior == 0 else "sources[%d]" % prior)
                # NAMED, not quoted. `held` has already been through
                # `remote_url`, so it is a registry this reader accepted; this
                # one has not been through anything yet — the refusal fires
                # before the source is normalised — so a value that is not
                # REGISTRY-SHAPED is reported by POSITION instead. A reader
                # chasing a routing collision needs to know WHICH source, and
                # `sources[2]` says that without quoting bytes an attacker chose.
                #
                # THE TEST IS THE REGISTRY SHAPE, NOT `CONTROL`, and the
                # difference is the whole guard. `CONTROL` is whitespace and the
                # ASCII control bytes, so it fell back to the position only for a
                # value that happened to contain a space — and any whitespace-free
                # string of any length and any charset was printed verbatim into
                # a verdict the model reads.
                #
                # WHAT THIS BOUNDS, STATED ACCURATELY AT THE THIRD ATTEMPT. Two
                # earlier versions of this comment over-claimed, each time in the
                # reassuring direction, so the bound is written here as the rule
                # rather than as an example:
                #
                #   POSITION is used only for a value carrying a SPACE, or some
                #   other character outside these two charsets. Everything else
                #   is echoed VERBATIM and UNBOUNDED IN LENGTH.
                #
                # Both halves of "everything else" are wider than they look.
                # `URL` admits `.,;!$&()*+=#?@-`, so `https://` and `file:///`
                # behave identically — the second version of this comment named
                # only `file:///`, which would send a reader grepping for the
                # wrong scheme. And `NAME/NAME` needs NO prefix at all: `NAME` is
                # `[A-Za-z0-9][A-Za-z0-9._-]*`, so any hyphenated or dotted
                # sentence containing exactly one `/` fullmatches it. Measured:
                # 40,150 characters of instructions echoed with no scheme in
                # front of them, which is precisely the "bare sentence" the
                # second version claimed was stopped.
                #
                # So this narrows the charset and does NOT close the class. The
                # class is "a rejection reason quotes lock content at the model"
                # — issue #134 — and it wants one answer for every message rather
                # than a per-message charset. What is genuinely closed here is
                # only what the paragraph above always claimed: a value that is
                # not registry-shaped is named by POSITION.
                #
                # Same two shapes `read_lock` accepts for a registry elsewhere —
                # a URL, or an `OWNER/REPO` slug — so an honest federated lock
                # still names its registry and nothing else ever does.
                taking = raw.get("registry")
                if not isinstance(taking, str) or not re.fullmatch(
                        "(?:%s|%s/%s)" % (URL, NAME, NAME), taking):
                    taking = where
                raise LockRejected(
                    "lock: bundle %r is claimed by two sources, %s and %s; a bundle has "
                    "one registry and one layout" % (bounded(bundle), bounded(held), bounded(taking)))
            claim[bundle] = len(sources)
        sources.append({
            "name": raw.get("registry") or "",
            "ref": clean_ref(raw.get("ref"), where + ".ref"),
            "url": remote_url(raw.get("registry") or "", where + ".registry"),
            "layout": clean_layout(raw.get("layout") or DEFAULT_LAYOUT, where + ".layout"),
        })

    rows = []
    for key in sorted(skills):
        digest = skills[key]
        if not re.fullmatch(NAME + "/" + NAME, key):
            raise LockRejected("lock: skill key %r is not '<bundle>/<skill>'"
                               % bounded(key))
        # BOTH shapes, normalised to bare hex. A committed lock of bare 64-hex
        # values trips gitleaks' `generic-api-key` rule: a keyword-bearing skill
        # basename (`secrets`, `oauth`, `token`, `api-…`) is the keyword, and the
        # digest clears the 3.5 entropy gate. `sha256:` defuses it because `:`
        # sits outside the rule's capture class, cutting the capture to 6
        # characters — under its 10-character floor. Entropy is not a lever (only
        # ~0.02% of real digests fall below the gate) and a green lock today can
        # flip red on a content change, so the value's SHAPE is the only durable
        # fix.
        #
        # DO NOT DELETE THIS AS DEAD CODE because the lock in front of you is
        # bare hex. This tolerance ships FIRST and must reach every consumer
        # BEFORE the generator emits the prefix: the hook is pinned by sha256 in
        # `_agent-guidance/repos.yml`, so a consumer that receives a prefixed lock
        # while still carrying an intolerant hook rejects the whole lock and every
        # ephemeral session there reports `skills: DEGRADED`. Both shapes stay
        # readable for as long as any consumer might be running an older pin.
        #
        # Normalising HERE is what keeps this a one-site change: the bare hex
        # flows into `skills.nul`, and from there into the `[ "$got" = "$want" ]`
        # integrity check (`digest_dir` always prints bare hex) and into the
        # install record — so both record readers' own `[0-9a-f]{64}` still
        # match, and neither a re-install loop nor a purge loop can be opened by a
        # prefixed lock. It is also what makes the CROSS-LOCK comparison below
        # sound: this repo's lock is `sha256:`-prefixed and eight consumer locks
        # are bare hex, so comparing raw values would read every shared skill as
        # a conflict and install none of them.
        #
        # `isinstance` FIRST, and no `str()` coercion: a JSON *number* of exactly
        # 64 decimal digits stringifies into this very character class, so
        # `str(digest)` would hand the pattern something that matches and the
        # bogus value would flow on into the install loop's
        # `rm -rf "$DEST/$name"` — deleting a skill this hook had already
        # installed and verified. Before the normalisation above existed the same
        # int reached the record writer, crashed the reader, and the lock landed
        # on the "could not read $LOCK" verdict, which carries $LEFT_IN_PLACE and
        # removes nothing. Refusing every non-string here keeps that fail-closed
        # outcome rather than trading it for a destructive one.
        matched = (re.fullmatch(r"(?:sha256:)?([0-9a-f]{64})", digest)
                   if isinstance(digest, str) else None)
        if not matched:
            raise LockRejected("lock: skill %r has no sha256 digest" % bounded(key))
        digest = matched.group(1)
        bundle, name = key.split("/", 1)
        # `synced/` is the claude.ai account-sync channel's own directory inside
        # $DEST. Nothing this hook installs is ever called that, so a lock naming
        # it is wrong by construction — and that store is the ONLY channel
        # reaching claude.ai chat, Cowork, Claude in Chrome and mobile, with no
        # delete or restore API behind it. Losing it is total and unrecoverable.
        #
        # Refused HERE because `skills.nul` — which this reader has not written
        # yet — feeds TWO destructive consumers, and the name reaches both:
        #   * the install loop, which does `rm -rf "$DEST/$name"` then `cp -R`,
        #     so it reports `skills: n/n … — OK` while annihilating the account
        #     store;
        #   * purge_locked_destinations, which removes every destination the lock
        #     NAMES — on an unreachable source it deletes the store, installs
        #     nothing, and its verdict never says which name it took.
        # Raising before either stream exists is what covers both at once.
        #
        # FAIL-CLOSED — the WHOLE lock, not a skipped row like the `dup` status
        # below. That branch is only survivable because the install loop has
        # ALREADY run `rm -rf "$DEST/$name"` by the time it skips; for this one
        # name that removal is the whole harm, so a row-skip cannot be the
        # answer. Under discovery "the whole lock" means THIS lock: its names
        # never reach `skills.nul`, which is the identical protection at one
        # lock's width, while the other repos in the session still get theirs.
        # One bad upstream directory name therefore costs that repo every skill
        # in its lock — and scripts/generate_skills_lock.py refuses to WRITE such
        # a lock, so sanctioned tooling cannot produce one in the first place.
        #
        # Sits above the AGENTSKILLS_BUNDLE filter for the reason the routing
        # check below spells out, with a poisoned row in place of an unroutable
        # one.
        #
        # NOT `name == "synced"`. The question is which DIRECTORY $DEST/<name>
        # resolves to, and the filesystem answers that, not this comparison:
        # APFS and NTFS are case-insensitive by default, so `Synced` and
        # `SYNCED` are the account store there, and Win32 strips trailing dots
        # and spaces from a path component, so `synced.` opens `synced`. All
        # three pass the skill-name charset above. Measured on the exact-equality
        # version: each of them walked straight through this refusal and into
        # `skills.nul`, where `purge_locked_destinations` removed the canary
        # planted at that name.
        #
        # `.lower()` is enough ONLY BECAUSE the charset checked above is
        # ASCII-only, and those two are coupled in a way nothing else says.
        # `.lower()` is not `.casefold()`, and NTFS decides equality by an
        # UPPERCASE table: `"\u017Fynced".upper() == "SYNCED"`, so LATIN SMALL
        # LETTER LONG S is a spelling this fold misses and that filesystem
        # resolves onto the store. It is unreachable today — measured, the
        # per-character class admits 65 code points and not one of them is
        # non-ASCII, at all three sites and in the bash re-validation — so
        # widening `NAME` to admit non-ASCII means changing `.lower()` to
        # `.casefold()` AND retiring the `[Ss][Yy][Nn][Cc][Ee][Dd]` bracket set
        # in `names_the_account_store`, in the same commit. Neither would fail a
        # test on its own.
        #
        # Mirrored in bash by `names_the_account_store` and in the generator,
        # which refuses to WRITE such a key. All three folds were measured
        # exhaustively over the whole language the charset admits — 576 strings,
        # 256 of them end to end against both destructive consumers — with zero
        # misses and zero false positives on neighbouring names.
        if name.rstrip(". ").lower() == "synced":
            raise LockRejected(
                "lock: skill %r would install over ~/.claude/skills/synced, the "
                "claude.ai account-sync directory — this hook never installs a skill "
                "by that name, and that store is not its to replace or delete; rename "
                "the skill directory in the registry that ships it" % bounded(key))
        # Checked BEFORE the AGENTSKILLS_BUNDLE filter below: narrowing a session
        # to one bundle must not be able to hide an unroutable row in the rest of
        # the lock. A bundle nobody claims has no registry, no ref and no layout,
        # so there is nothing to resolve it against — say so and refuse the lock.
        if bundle not in claim:
            raise LockRejected(
                "lock: skill %r names bundle %r, which no source claims; list it in the "
                "top-level 'bundles' or in a source's 'bundles' — this hook does not "
                "guess which registry a bundle comes from" % (bounded(key), bounded(bundle)))
        if only_bundle and bundle != only_bundle:
            continue
        index = claim[bundle]
        relpath = sources[index]["layout"].replace("{bundle}", bundle) + "/" + name
        rows.append((key, digest, name, relpath, index))
    return sources, rows, claim


# --- merge every accepted lock ---------------------------------------------
# `sources` is the DEDUPED fetch list — what `sources.nul` holds and what a row's
# `index` points into. Deduping on (url, ref) is what makes discovery affordable:
# fourteen repos pinning one registry at one ref are ONE clone, not fourteen.
#
# LAYOUT IS NOT PART OF THE KEY, and that is deliberate rather than an
# oversight: `relpath` is already resolved per row above (layout + bundle +
# name), and bash uses SRC_LAYOUT only for a log line, so one checkout serves
# rows with different layouts perfectly well. `remote_url` has already
# normalised `OWNER/REPO` into its https URL, so two spellings of one registry
# dedupe too.
sources = []
fetch_at = {}
staged = []
claims = set()
accepted = []
rejected = []
# Labels whose refusal REGENERATING CANNOT FIX. The whole-run verdict offers
# "regenerate it with scripts/generate_skills_lock.py", which is the right
# instruction for a lock whose CONTENT is wrong and a false one for a lock
# refused because of the PATH it was found at — the file is valid, and an
# operator following that advice regenerates a good lock forever. Tracked as a
# set rather than inferred from the message text, so the classification cannot
# drift when a message is reworded.
unremediable = set()
# (kind, subject, detail) for the verdict's own problem clauses. Kept as its own
# stream rather than folded into `skills.nul` because that record's five fields
# are a byte-level contract with every `read -r -d ''` chain that walks it — in
# bash and in the prune planner alike — and a sixth field would mean changing all
# of them to carry something none of them acts on.
notices = []

for lock_index, lock_path in enumerate(lock_paths):
    # OPEN `lock_path`, SAY `lock_labels[lock_index]`. Everything that leaves
    # this reader as text is the label, so bash never has to translate a path
    # back out of a spelling only python could produce.
    label = lock_labels[lock_index]
    # NOTHING THIS LOCK CONTRIBUTES TOUCHES THE MERGED STATE UNTIL IT HAS FULLY
    # VALIDATED. Staged into locals and committed in one go below, so "a
    # rejected lock contributes no rows and no claims" holds for a failure at
    # ANY point in its processing rather than only for one raised inside
    # `read_lock` — including a fetch slot, which is a network round trip a
    # refused lock has no business buying.
    if lock_index in UNDECODABLE:
        # Inside the loop, so it lands in `rejected` with a reason and degrades
        # only this lock — and above every other read, so nothing is fetched or
        # staged for a lock whose own path this run cannot name.
        unremediable.add(len(rejected))
        rejected.append((label, "lock: this path carries bytes that cannot be "
                                "rendered in a verdict, so it cannot be named "
                                "or matched against the repo that supplied it"))
        continue
    new_sources = []
    new_fetch_at = {}
    lock_rows = []
    lock_notices = []
    lock_claims = []
    try:
        local_sources, rows, claim = read_lock(lock_path)
        # EVERY source this lock declares gets a fetch slot, needed by a row or
        # not. That is today's behaviour and it is load-bearing in two
        # directions: a pinned registry nobody can reach is worth reporting even
        # when this run wanted nothing from it (the "no locked skill needed it"
        # clause exists for exactly that), and `fetched` is what the
        # all-sources-unreachable bail-out counts — build the list from ROWS
        # instead and a lock narrowed to zero rows produces an empty source
        # list, no fetches at all, and a bail-out that says "could not fetch"
        # with nothing named after it.
        local_index = {}
        for at, source in enumerate(local_sources):
            fetch_key = (source["url"], source["ref"])
            if fetch_key in fetch_at:
                local_index[at] = fetch_at[fetch_key]
            elif fetch_key in new_fetch_at:
                local_index[at] = new_fetch_at[fetch_key]
            elif len(sources) + len(new_sources) < MAX_FETCHES:
                new_fetch_at[fetch_key] = len(sources) + len(new_sources)
                new_sources.append(source)
                local_index[at] = new_fetch_at[fetch_key]
            # else: no slot. Its rows are dropped and named just below.
        # Two rows for one destination INSIDE one lock is an authoring error the
        # generator refuses to write and ADR 0001 forbids, and it stays an error
        # whatever the digests say — which is why it is counted here, per lock,
        # rather than falling out of the cross-lock rule below.
        local_count = {}
        for _key, _digest, name, _relpath, _index in rows:
            local_count[name] = local_count.get(name, 0) + 1
        for key, digest, name, relpath, index in rows:
            if index not in local_index:
                lock_notices.append(("dropped", key,
                                     "%s@%s" % (local_sources[index]["name"],
                                                local_sources[index]["ref"])))
                continue
            lock_rows.append((lock_index, key, digest, local_index[index], relpath,
                              name, local_count[name] > 1))
        for bundle in sorted(claim):
            if only_bundle and bundle != only_bundle:
                continue
            lock_claims.append((local_sources[claim[bundle]]["url"], bundle))
    except Exception as exc:            # deliberately broad — see below
        # THE PER-LOCK BOUNDARY IS TOTAL, and `Exception` rather than
        # `LockRejected` is the whole point of it. `read_lock` catches
        # `(OSError, ValueError)` around `json.load`, which is not everything
        # `json.load` raises: a lock of `[` x 200000 raises RecursionError,
        # which is neither, so ONE hostile sibling crashed the reader and denied
        # delivery to every honest repo in the session — under a verdict reading
        # "could not read <every lock> (invalid JSON or a bad field)", which
        # tells fourteen blameless repos to regenerate their locks. Measured.
        #
        # A broad catch is right HERE specifically, and nowhere else in this
        # file: the unit of failure is one lock, the units are independent by
        # construction, and an exception class nobody anticipated is exactly the
        # case a boundary exists for. Narrowing it to the classes seen so far is
        # how this defect was written the first time.
        #
        # `Exception` and NOT a bare `except:` — SystemExit and
        # KeyboardInterrupt must still propagate. The whole-run `sys.exit` at
        # the bottom of this reader is a SystemExit, and swallowing it here
        # would turn "not one lock could be read" into a silent success.
        # CLAMPED, and the reason is amplification rather than tidiness. These
        # messages `%r`-quote lock CONTENT, and a skill key has no length
        # bound, so one padded key produced 200,775 bytes of
        # `additionalContext` — arriving while the session read
        # `1/1 … alpha installed`. `%r` escapes control characters, so no line
        # is forged; the prose simply lands verbatim and at any size. The cap
        # is stated once in MAX_REASON below and mirrors the bash-side
        # `clamp`, so a fragment is bounded whichever surface renders it.
        rejected.append((label, clamp_reason(str(exc) or exc.__class__.__name__)))
        # To stderr as well as to `rejected.nul`: stderr is $LOG, which is where
        # every verdict sends the operator, and it is the only surface that ever
        # states WHICH field was wrong.
        sys.stderr.write("%s (%s)\n" % (exc, label))
        continue
    # Only a lock that fully validated contributes anything at all.
    accepted.append(label)
    for fetch_key, at in new_fetch_at.items():
        fetch_at[fetch_key] = at
    sources.extend(new_sources)
    staged.extend(lock_rows)
    notices.extend(lock_notices)
    # The (registry, bundle) pairs the ACCEPTED locks declare — the exact scope
    # in which the orphan prune at the bottom is allowed to delete. Written from
    # `claim`, the routing map, rather than from rows, so that a bundle a lock
    # still declares but has emptied of skills reaps its old skills instead of
    # silently keeping them: no row would name that bundle at all.
    #
    # The UNION across accepted locks, which is HALF of what dissolves the
    # documented contention within a session: a run that sees every lock reaps
    # nothing another lock still wants.
    #
    # The other half is `authority_lost` far below, and naming it here is not
    # tidiness — this is the line a future editor touching prune scope reads
    # first, and "the union already handles this" reads as a licence to drop
    # that block. It is not: ACCEPTED is the word that breaks the guarantee. A
    # REJECTED lock is not accepted, so its own claim is absent while a sibling
    # declaring the identical (registry, bundle) still supplies the scope — and
    # the planner then reaps the rejected lock's skills. Measured, with an
    # isolating control. The union is NECESSARY here; it is not SUFFICIENT.
    #
    # NARROWED WITH THE ROWS, and that is the decision AGENTSKILLS_BUNDLE turns
    # on: narrowing means "install a subset", never "this subset is now the whole
    # truth". A run narrowed to one bundle claims authority over that bundle
    # only, so a debug flag can never reap the bundles it deliberately skipped.
    #
    # The planner reaches that same answer one step earlier — it short-circuits
    # an out-of-scope entry into a NAMED "narrowed" outcome before it ever
    # consults this set — so dropping this filter alone changes no behaviour
    # today, and no test can isolate it. Kept for two reasons anyway: it is what
    # makes the stream MEAN what its name says (the scope this run claims), and
    # it is the guard left standing if that branch is ever reordered or dropped.
    # Reverting BOTH is what reaps another bundle, and that is the mutation the
    # narrowing test fails on.
    #
    # Computed inside the try above and committed here, with the rows, so a lock
    # that failed anywhere in its processing cannot leave its claim behind
    # without the skills that claim was supposed to cover.
    claims.update(lock_claims)

# --- cross-lock destination arbitration ------------------------------------
# The install dir is FLAT, so one destination name is one directory with one
# owner. Three sub-cases, and conflating them breaks the ordinary input:
#
#   (a) benign     same name, same digest, DIFFERENT locks -> ONE install row
#   (b) conflict   same name, DIFFERENT digests            -> install NEITHER,
#                  unless every row is one registry's      -> `contest` (b')
#   (c) intra-lock one lock contributed two rows for it    -> as today, `dup`
#
# Formally: a name installs iff every row naming it agrees on one normalised
# digest AND no single lock contributed more than one row for it -- or, since
# ADR 0022, iff it is a (b') contest that bash resolves to one descendant pin.
#
# (a) IS THE COMMON CASE — the fleet's locks largely declare the same `adam`
# bundle at the same ref — so collapsing has to happen BEFORE anything counts
# names. A union that counted first would mark every shared skill a duplicate,
# `rm -rf` its destination and install nothing: `skills: 0/N` for the ordinary
# multi-repo session, which is worse than the bug this change fixes.
#
# (b) answers ADR 0005's open question, relocated from "which run wins over
# time" to "which row wins within one run". NEITHER. Serving bytes under a name
# whose own lock names different bytes breaks the integrity guarantee this file
# exists for, and there is no non-invented tiebreak between two pinned locks.
# Failing closed is PER NAME, so when two refs differ only in the skills that
# actually changed, every unchanged skill still unions cleanly — and it never
# regresses, because today a multi-repo session delivers nothing at all.
#
# (b') AMENDS THAT "NEITHER" FOR ONE SHAPE ONLY (ADR 0022). When every row for
# the name has the same `<bundle>/<skill>` key AND the same path inside the
# registry (a lock`s own `layout` decides that path, so one key can name two
# directories), comes from the same normalized
# registry URL, and pins at least two DIFFERENT 40-hex commits of it, the
# disagreement is usually one lock lagging the other: the registry re-pins its
# own lock the moment a skill changes, and consumer locks catch up only when a
# bumper re-pins them, so for hours or days every session attaching both got
# NEITHER copy. The registry`s own history can order those two pins, which is
# a tiebreak nobody invented. This reader cannot see that history -- nothing is
# fetched yet -- so it does not decide: it emits every row with status
# `contest`, exactly the rows (b) would have emitted as `dup`, and bash decides
# after the fetch. If the descendant is unique, provable, on the registry`s
# default branch, and holds the default branch`s current copy of the skill, its
# row installs
# and is verified against ITS OWN lock`s digest; anything else (diverged,
# undeterminable, two newest) turns the rows back into `dup` and the outcome is
# (b) to the byte. A different registry, a different key, a non-sha ref, or a
# single shared pin never becomes a contest at all.
FULL_SHA = re.compile(r"[0-9a-f]{40}")
by_name = {}
for row in staged:
    by_name.setdefault(row[5], []).append(row)

emitted = []
for name in sorted(by_name):
    group = sorted(by_name[name], key=lambda row: (row[0], row[1]))
    intra = any(row[6] for row in group)
    digests = {row[2] for row in group}
    if intra or len(digests) > 1:
        # ONE status for both, and one arm in the install loop: what the loop has
        # to DO is identical — remove the destination, install neither row — and
        # a second arm would be a second `rm -rf` in the most destructive loop in
        # this file for no behavioural difference. What differs is the REMEDY, so
        # (b) additionally emits a notice naming the locks that disagree and the
        # verdict reports the two apart; (c) is one lock to correct, (b) is two
        # to reconcile.
        contest = (not intra
                   and len({row[1] for row in group}) == 1
                   and len({row[4] for row in group}) == 1
                   and len({sources[row[3]]["url"] for row in group}) == 1
                   and len({row[3] for row in group}) > 1
                   and all(FULL_SHA.fullmatch(sources[row[3]]["ref"]) for row in group))
        if not intra:
            # The same notice text either way: a contest bash cannot resolve
            # must report exactly what (b) reports, so the kind is the only
            # difference and bash drops the notice for a contest it resolves.
            notices.append(("contest" if contest else "conflict", name,
                            ", ".join(sorted({lock_labels[row[0]] for row in group}))))
        if contest:
            # Which lock pinned which source, for the verdict`s note only. The
            # subject is `<source index>/<name>`: NAME admits no `/`, so bash
            # splits it unambiguously. Advisory, like every notice -- the
            # decision itself is driven by the counted `skills.nul` rows.
            for row in group:
                notices.append(("pin", "%d/%s" % (row[3], name), lock_labels[row[0]]))
        for row in group:
            emitted.append(((row[1], row[0]), (row[1], row[2], str(row[3]), row[4],
                                               "contest" if contest else "dup")))
    else:
        # Case (a): one row, the first in (lock_index, key) order.
        first = group[0]
        emitted.append(((first[1], first[0]),
                        (first[1], first[2], str(first[3]), first[4], "install")))

# Sorted by lock key, which for a single lock is exactly `sorted(skills)` — the
# order this reader has always emitted — and for several is still a total order
# that two identical runs reproduce byte for byte.
emitted.sort(key=lambda item: item[0])
rows = [record for _sort, record in emitted]

# Not one lock could be read. Bash renders its existing whole-run "could not read
# the lock" verdict, which carries $LEFT_IN_PLACE and runs no purge — so exiting
# BEFORE any stream is written is what makes that verdict true.
if not accepted:
    # WHY, not just THAT. Bash`s whole-run verdict was a fixed sentence —
    # "invalid JSON or a bad field; regenerate it with
    # scripts/generate_skills_lock.py" — and for a lock REFUSED on some other
    # ground that sentence is false in three ways at once: the lock is valid,
    # the remediation does nothing (so the operator regenerates a good lock
    # forever), and the path it prints may not even exist, because `emit`
    # scrubbed an undecodable byte out of it.
    #
    # The reasons already exist in `rejected`; they were simply never reachable
    # from the one verdict that needed them, because this reader exits BEFORE
    # writing its streams — deliberately, since that is what makes the
    # "nothing was touched" half of that verdict true. So they go to a small
    # ADVISORY file instead of a framed stream: bash reads it only to phrase the
    # verdict, no count is declared for it, and its absence falls back to the
    # old sentence. Nothing about the purge decision changes.
    #
    # Scrubbed and clamped like every other borrowed fragment: a label can carry
    # surrogates (which `open(encoding="utf-8")` would refuse outright) and a
    # reason has no length bound of its own.
    try:
        with open(os.path.join(out_dir, "why"), "w", encoding="utf-8",
                  newline="") as handle:
            reasons = "; ".join(
                "%s: %s" % (UNPRINTABLE.sub(" ", label), clamp_reason(reason))
                for label, reason in rejected)[:2000]
            if any(at not in unremediable for at in range(len(rejected))):
                reasons += "; regenerate it with scripts/generate_skills_lock.py"
            handle.write(reasons)
    except OSError:
        pass  # advisory only -- the verdict still prints, with its old wording
    sys.exit("lock: none of the %d discovered lock(s) could be read" % len(lock_paths))


# NUL-DELIMITED framing, plus a record count the bash side cross-checks. Every
# field written here was validated control-char-free above, so none can contain
# a NUL: the number of records and the number of fields per record are fixed by
# the writer and cannot be changed by any field's CONTENT — unlike the earlier
# positional, newline/tab-split TSV, where one hostile value forged whole rows.
def _write_records(path, records):
    # newline="" on every writer that bash reads back: python's text mode
    # translates "\n" to os.linesep, so on Windows the separators became CRLF
    # and bash read a trailing "\r" as part of the field. That is what made
    # `meta` fail its `^[0-9]+$` check and report a bogus framing error on
    # every Windows session. These files are a byte-level contract with bash;
    # the writer decides what is in them, not the platform.
    #
    # NO FIELD REACHES A NUL-FRAMED STREAM CARRYING A CONTROL CHARACTER, and the
    # rule lives HERE rather than at the one message that broke it. The claim
    # "no field's CONTENT can forge a record" was true only of fields that had
    # been VALIDATED, and one message — the "claimed by two sources" refusal —
    # interpolated a source's `registry` before any validation ran. Two NULs in
    # that registry split one 2-field rejection record into four fields, bash
    # read two records where python declared one, and the framing-mismatch
    # bail-out ran `purge_locked_destinations`: every honest repo's installed
    # skills deleted, by a sibling lock, with a verdict blaming the framing.
    # Measured.
    #
    # Fixing the one message would leave the next one to be written unguarded,
    # so the boundary is the fix and the message is tightened as well. A space
    # is the replacement because it cannot terminate a field, cannot start a
    # line, and leaves the reader something that still reads as text; `emit`'s
    # printf fallback already flattens the same bytes the same way for the same
    # reason. For every validated field — which is all of them on a healthy run
    # — this is a no-op.
    with open(path, "w", encoding="utf-8", newline="") as handle:
        for record in records:
            for field in record:
                handle.write(UNPRINTABLE.sub(" ", field))
                handle.write("\0")


_write_records(
    os.path.join(out_dir, "sources.nul"),
    [(s["name"], s["url"], s["ref"], s["layout"]) for s in sources],
)
_write_records(os.path.join(out_dir, "skills.nul"), rows)
_write_records(os.path.join(out_dir, "claims.nul"), sorted(claims))
# Which locks contributed, and which did not and why. The verdict needs both:
# `23/23` out of a multi-repo session says nothing about who supplied it, and a
# lock silently contributing nothing is the failure this whole file argues
# against.
_write_records(os.path.join(out_dir, "accepted.nul"), [(path,) for path in accepted])
_write_records(os.path.join(out_dir, "rejected.nul"), rejected)
_write_records(os.path.join(out_dir, "notices.nul"), notices)
# The verifiable python<->bash contract: the counts bash must read back. If
# bash reads a different number of COMPLETE records, the stream was truncated
# or desynced and every skill's source index is suspect.
with open(os.path.join(out_dir, "meta"), "w", encoding="utf-8",
          newline="") as handle:  # LF only -- see _write_records
    handle.write("%d\n%d\n%d\n%d\n" % (len(sources), len(rows), len(accepted), len(rejected)))
PY
then
  # THE REASON, WHEN THE READER LEFT ONE. The fixed sentence below is right for
  # a lock that genuinely would not PARSE and wrong for one that was REFUSED —
  # and "regenerate it" is worse than unhelpful there, because it is an
  # instruction that cannot work. A lone repo whose DIRECTORY NAME cannot be
  # decoded is the measured case: its lock is valid, the reader refuses it
  # because the scrubbed label would no longer match the path bash wrote (which
  # silently disables the C3 shadowing guard for that repo), and the old verdict
  # told the operator to regenerate a file that was never the problem.
  why=""
  if [ -s "$tmp/why" ]; then why="$(cat "$tmp/why" 2>/dev/null)" || why=""; fi
  if [ -n "$why" ]; then
    # KEEPS THE WORDS "could not read", deliberately. What #139 asked for is the
    # REASON and an honest remediation, not new vocabulary — and that phrase is
    # the stable contract nineteen tests across two suites match on, including
    # the skills-doctor`s own "a lock this rejects is one the hook rejects too".
    # Changing it would have been an unrelated break dressed as a fix.
    emit "skills: DEGRADED — could not read any of the ${#LOCKS[@]} discovered $(plural "${#LOCKS[@]}" lock locks) ($why; details in $LOG)$LEFT_IN_PLACE"
  else
    emit "skills: DEGRADED — could not read $LOCK_LABEL (invalid JSON or a bad field; regenerate it with scripts/generate_skills_lock.py, details in $LOG)$LEFT_IN_PLACE"
  fi
fi

# A discovery scan that could not be completed claims authority over NOTHING.
# `claims.nul` is the scope the orphan prune deletes in, so emptying it turns
# every recorded install into a "keep" — the run still installs what it found and
# deletes nothing, which is the safe direction. See the enumeration block above
# for why a missed repo must not have its skills reaped.
if [ -n "$scan_incomplete" ] || [ "$unread_child_locks" -gt 0 ]; then
  : >"$tmp/claims.nul"
fi

# --- the lock's names are known from here on -------------------------------
# purge_locked_destinations — remove every install destination the lock names.
#
# The invariant: a verdict reporting a failure to install must not leave the
# PREVIOUS run's unverified bytes live in ~/.claude/skills for the model to load
# on turn one. The install loop already removed a destination on every path that
# skips a skill — but the bail-outs ABOVE it returned before any removal, so a
# seeded `alpha/SKILL.md` survived verbatim under "skills: DEGRADED — could not
# fetch …", which a reader takes to mean nothing was installed. Two of those
# bail-outs needed only an environment variable to reach.
#
# Reachable only once the lock has been READ — that read is what supplies the
# names. Above it the names are unknowable, and those verdicts say so
# ($LEFT_IN_PLACE) rather than implying a clean slate.
#
# Every removal is `${DEST:?}/$name` with $name re-validated here: these names
# arrive over the wire, and a destructive op must not trust one on its own. A
# '.'/'..'/empty or non-matching name is skipped, never removed — its
# `$DEST/$name` would be the install dir or its parent.
#
# ITS BLAST RADIUS WIDENED WITH THE UNION, and that is stated rather than gated.
# `skills.nul` is now the union across every accepted lock, so on a bail-out this
# removes every DISCOVERED repo's destinations, not just the one repo whose lock
# was read — ungated by provenance, exactly as before. Gating it is a separate
# argument with its own trade (the function exists so a verdict reporting a
# failed install cannot leave the previous run's UNVERIFIED bytes live, and its
# tests assert that ungated behaviour, provenance and all), so it is named as the
# next question rather than changed in the same breath as the union. Per-lock
# degradation already narrows it usefully: a REJECTED lock contributes no rows,
# so its names never enter this stream and are never purged.
purge_locked_destinations () {
  local key want index relpath status name
  [ -f "$tmp/skills.nul" ] || return 0
  while IFS= read -r -d '' key \
     && IFS= read -r -d '' want \
     && IFS= read -r -d '' index \
     && IFS= read -r -d '' relpath \
     && IFS= read -r -d '' status; do
    name="${key##*/}"
    case "$name" in "" | . | .. ) continue ;; esac
    if [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    fi
  done < "$tmp/skills.nul"
}

# Checked HERE, not with python3/HOME above, so that its failure path is one the
# purge can run on: git is what the next section needs, and by now the lock has
# named every destination.
if ! command -v git >/dev/null 2>&1; then
  purge_locked_destinations
  emit "skills: DEGRADED — git not found on PATH (needed to fetch the registry; install git)"
fi

# --- fetch every source at its pinned ref ----------------------------------
# `git clone --depth 1 --branch <SHA>` FAILS with exit 128 ("Remote branch
# <sha> not found in upstream origin") — --branch takes a ref NAME, so a clone
# structurally cannot pin to a commit. Pinning needs an explicit init + fetch
# of the object. Branches and tags still take the clone path. One function, so
# a second source cannot grow a second, wronger copy of that rule.
#
# Bounded in time, because a hook that HANGS blocks the session at least as hard
# as one that exits non-zero — the very failure this file's header argues is the
# one to avoid — and `git` against a TCP tarpit blocks forever by default (still
# running after 45s with no output). The bound is one overall wall-clock BUDGET
# for all fetches together, not a per-fetch limit, so that N sources cannot
# multiply the stall.
#
# The budget is enforced by `run_git` below, and it holds WITHOUT `timeout(1)`.
# It did not use to: `timeout` is absent on stock macOS and in a minimal
# container — precisely the bash-3.2 platform this hook targets — and there the
# cap simply did not apply, so a remote that accepted TCP and then stalled the
# TLS/connect phase hung the hook past 150s. git's own stall detector
# (GIT_HTTP_LOW_SPEED_*, set below) is NOT the second guard that was claimed for
# it: it measures TRANSFER throughput, so it never fires before the first byte,
# and it covers https only. It is kept because it also catches a transfer that
# starts and then crawls, which the budget alone would let run to the full 60s.
#
# Blowing the budget degrades exactly like an unreachable registry: the verdict
# names the source, and the session still starts.
# Seconds, for ALL sources together. Generous next to a `--depth 1` fetch of a
# skills registry, small next to a session a human is waiting on.
FETCH_BUDGET=60
fetch_deadline=$(( SECONDS + FETCH_BUDGET ))
export GIT_HTTP_LOW_SPEED_LIMIT="${GIT_HTTP_LOW_SPEED_LIMIT:-1000}"
export GIT_HTTP_LOW_SPEED_TIME="${GIT_HTTP_LOW_SPEED_TIME:-20}"
HAVE_TIMEOUT=0
if command -v timeout >/dev/null 2>&1; then HAVE_TIMEOUT=1; fi

# run_git <args>... — git, capped at whatever is left of the fetch budget.
#
# `timeout(1)` when it is there: simpler, and precise. When it is NOT — stock
# macOS, minimal containers — the cap is enforced here instead, because a
# deadline that silently does not apply on half the platforms is not a deadline.
# The fallback only has to be correct:
#
#   * git runs in the BACKGROUND and `wait` blocks on it, so the normal path
#     pays no polling latency and reports git's real exit status.
#   * a watchdog subshell kills it when the budget expires. It signals the
#     PROCESS GROUP: `git fetch` does the network in a helper child
#     (git-remote-https/curl), and killing only the parent orphans the helper —
#     the stall would survive the thing meant to end it.
#   * `set -m` (job control) is what makes a group killable at all: without it a
#     background job shares the shell's own process group, and `kill -- -$pid`
#     would either fail or signal this hook. It is turned on only around the two
#     launches and restored, so nothing else in the file changes behaviour.
#
# The watchdog gets its own group for the same reason — killing the subshell
# alone would leave its `sleep` running — and its fds go to /dev/null so a
# lingering child can never hold the descriptor a caller is being read through.
#
# Every group signal is `|| kill <pid>`. That is the belt for a platform where
# job control cannot be enabled and the group therefore does not exist: the
# deadline still lands on git itself, and the only thing lost is the reaping of
# its helper. Degrading to a late orphan is acceptable; degrading to no deadline
# is what this whole function exists to prevent.
#
# Every git here runs with EOL translation OFF. This hook decides whether to
# install a skill by comparing a sha256 of the fetched bytes against the one
# the lock recorded, so what it checks out has to be what the blob holds. With
# `core.autocrlf=true` — the Windows default — git rewrites every LF on the way
# out, so a lock generated anywhere else disagrees with every clone made here
# and nothing is ever installed. The registry's own `.gitattributes` is not
# enough to rely on: a federated source may not carry one.
GIT_VERBATIM=(-c core.autocrlf=false -c core.eol=lf)

run_git () {
  local left=$(( fetch_deadline - SECONDS ))
  if [ "$left" -lt 1 ]; then left=1; fi
  if [ "$HAVE_TIMEOUT" -eq 1 ]; then
    timeout -k 5 "$left" git "${GIT_VERBATIM[@]}" "$@"
    return $?
  fi
  local monitor=0 git_pid watchdog status
  case "$-" in *m*) monitor=1 ;; esac
  set -m
  git "${GIT_VERBATIM[@]}" "$@" &
  git_pid=$!
  ( sleep "$left"
    kill -TERM -"$git_pid" 2>/dev/null || kill -TERM "$git_pid" 2>/dev/null
    sleep 5
    kill -KILL -"$git_pid" 2>/dev/null || kill -KILL "$git_pid" 2>/dev/null
  ) >/dev/null 2>&1 </dev/null &
  watchdog=$!
  [ "$monitor" -eq 1 ] || set +m
  wait "$git_pid"
  status=$?
  kill -TERM -"$watchdog" 2>/dev/null || kill -TERM "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  return "$status"
}

fetch_source () {
  local dest="$1" url="$2" ref="$3"
  # </dev/null so a git child can never read this hook's own stdin (the
  # SessionStart JSON was drained at the top); keep git strictly
  # non-interactive regardless of surface.
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    { run_git init -q "$dest" \
      && run_git -C "$dest" remote add origin "$url" \
      && run_git -C "$dest" fetch --depth 1 -q origin "$ref" \
      && run_git -C "$dest" checkout -q FETCH_HEAD; } >>"$LOG" 2>&1 </dev/null
  else
    run_git clone --depth 1 --branch "$ref" -q "$url" "$dest" >>"$LOG" 2>&1 </dev/null
  fi
}

# source_commit <checkout> <ref> — the commit a fetched source resolved to, for
# the install record: 40 lowercase hex, or empty when it cannot be shown.
# A full-SHA ref is what was checked out, so it needs no git process. Otherwise
# HEAD is read with an explicit `--git-dir`, which turns off repository
# discovery, so a checkout missing its `.git` fails rather than resolving an
# enclosing repository's HEAD; GIT_CEILING_DIRECTORIES is only a second guard.
source_commit () {
  local dest="$1" ref="$2" commit=""
  if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
    commit="$ref"
  else
    commit="$(GIT_CEILING_DIRECTORIES="${dest%/*}" run_git --git-dir="$dest/.git" \
      rev-parse --verify -q 'HEAD^{commit}' 2>>"$LOG" </dev/null)" || commit=""
  fi
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || commit=""
  printf '%s' "$commit"
}

# --- read the framed source + skill records --------------------------------
# Records are NUL-delimited (never split on a field's own bytes) and python
# states its record counts in `meta` up front, so bash can DETECT a desync
# rather than silently resolving a skill against the wrong tree. `read -r -d ''`
# reads one NUL-terminated field; a complete source record is four of them.
#
# Four counts, not two: the union added two streams that the verdict reads back
# (which locks contributed, and which were refused and why), and a stream with
# no declared count is one whose truncation nothing would notice.
if ! { read -r NSOURCES && read -r NSKILLS && read -r NACCEPTED && read -r NREJECTED; } < "$tmp/meta" \
   || ! [[ "$NSOURCES" =~ ^[0-9]+$ ]] || ! [[ "$NSKILLS" =~ ^[0-9]+$ ]] \
   || ! [[ "$NACCEPTED" =~ ^[0-9]+$ ]] || ! [[ "$NREJECTED" =~ ^[0-9]+$ ]]; then
  purge_locked_destinations
  emit "skills: DEGRADED — could not read $LOCK_LABEL (framing error; regenerate it with scripts/generate_skills_lock.py, details in $LOG)"
fi

# Which discovered locks contributed, and which were refused. Both are read
# before anything is fetched, because the collision guard below needs the
# accepted locks' own directories and every verdict from here on names them.
ACCEPTED=()
if [ -f "$tmp/accepted.nul" ]; then
  while IFS= read -r -d '' accepted_lock; do
    ACCEPTED+=("$accepted_lock")
  done < "$tmp/accepted.nul"
fi
if [ "${#ACCEPTED[@]}" -ne "$NACCEPTED" ]; then
  purge_locked_destinations
  emit "skills: DEGRADED — could not read $LOCK_LABEL (accepted-lock framing mismatch: $NACCEPTED declared, ${#ACCEPTED[@]} read; see $LOG)"
fi

REJ_LOCK=()
REJ_WHY=()
if [ -f "$tmp/rejected.nul" ]; then
  while IFS= read -r -d '' rejected_lock && IFS= read -r -d '' rejected_why; do
    REJ_LOCK+=("$rejected_lock"); REJ_WHY+=("$rejected_why")
  done < "$tmp/rejected.nul"
fi
if [ "${#REJ_LOCK[@]}" -ne "$NREJECTED" ]; then
  purge_locked_destinations
  emit "skills: DEGRADED — could not read $LOCK_LABEL (rejected-lock framing mismatch: $NREJECTED declared, ${#REJ_LOCK[@]} read; see $LOG)"
fi

# Advisory records the verdict renders as problem clauses: a destination two
# locks disagree about, and a row dropped because the run had already reached
# its fetch cap. Deliberately WITHOUT a declared count — nothing acts on them,
# so a truncated stream can only under-report, and a framing bail-out here
# would trade a complete install for a missing sentence.
CONFLICT_NAME=()
CONFLICT_LOCKS=()
DROPPED_ROW=()
# A `contest` notice is entered as a conflict UNTIL bash proves otherwise (see
# "cross-lock contests" below), so an unresolved contest reports in exactly the
# position and words a conflict always has; `pin` says which lock pinned which
# source, for the note a resolved contest earns.
PIN_SUBJECT=()
PIN_LOCK=()
if [ -f "$tmp/notices.nul" ]; then
  while IFS= read -r -d '' notice_kind \
     && IFS= read -r -d '' notice_subject \
     && IFS= read -r -d '' notice_detail; do
    case "$notice_kind" in
      conflict|contest) CONFLICT_NAME+=("$notice_subject"); CONFLICT_LOCKS+=("$notice_detail") ;;
      dropped)  DROPPED_ROW+=("$notice_subject (from $notice_detail)") ;;
      pin)      PIN_SUBJECT+=("$notice_subject"); PIN_LOCK+=("$notice_detail") ;;
    esac
  done < "$tmp/notices.nul"
fi

# A RUN THAT CANNOT FULLY ACCOUNT FOR THE SESSION CLAIMS AUTHORITY OVER NOTHING.
#
# This is the rule the incomplete-child-scan branch above already states — "a
# discovery scan that misses a repo must not make that repo's skills reapable" —
# extended to every other way this run can end up holding less than the whole
# picture. `claims.nul` is the scope the orphan prune deletes in, so emptying it
# turns every recorded install into a "keep": the run still installs everything
# it found and removes nothing.
#
# It is not theoretical. Two routes were measured reaping skills a lock still
# names, both silent:
#
#   * A REJECTED or capped lock's skills are reaped by a SIBLING. The prune is
#     scoped by (registry, bundle), and in the fleet shape every lock declares
#     the same registry and the same `adam` bundle — so the sibling's claim
#     supplies exactly the scope the owner withheld, the owner's names are
#     absent from `skills.nul`, and they are deleted.
#   * A lock starved of a fetch slot at $MAX_FETCHES SELF-reaps: its rows are
#     dropped from `skills.nul` while its own claim still reaches `claims.nul`
#     from its routing map. No sibling needed.
#
# THE COST IS REAL AND IS THE RIGHT WAY ROUND, and it is bigger than "one run".
# This comment used to say a stale skill "stays one run longer", which is true
# only if the condition clears. A sibling DIRECTORY does not clear: one
# subdirectory that is not a git repository, holding a zero-byte file named
# `skills.lock`, sets $SKIPPED_CLAUSE on every run — so the orphan prune is
# disabled for every repo in that session, indefinitely, and a skill an operator
# has WITHDRAWN stays installed. Measured over five consecutive runs against one
# $HOME: the withdrawn skill was still there, with its original digest still in
# the install record, so nothing decays it out either.
#
# It is not silent — every arm feeds `problems`, which forces DEGRADED, and the
# verdict names the directory and states that nothing was removed — and that
# visibility is what makes the trade survivable rather than the trade being
# small. The
# alternative is deleting a repo's delivered skills because a DIFFERENT repo's
# lock is malformed, which is not a trade — it is the same "install a subset,
# never this subset is now the whole truth" rule the AGENTSKILLS_BUNDLE
# narrowing follows, and the reason `$scan_incomplete` already works this way.
authority_lost=""
if [ "${#REJ_LOCK[@]}" -gt 0 ]; then
  authority_lost="${#REJ_LOCK[@]} discovered $(plural "${#REJ_LOCK[@]}" lock locks) could not be read"
elif [ "${#DROPPED_LOCKS[@]}" -gt 0 ]; then
  authority_lost="${#DROPPED_LOCKS[@]} discovered $(plural "${#DROPPED_LOCKS[@]}" lock locks) went unread past the $MAX_LOCKS-lock cap"
elif [ "${#DROPPED_ROW[@]}" -gt 0 ]; then
  authority_lost="${#DROPPED_ROW[@]} $(plural "${#DROPPED_ROW[@]}" skill skills) went uninstalled past the registry-fetch cap"
elif [ -n "$SKIPPED_CLAUSE" ]; then
  # BOTH kinds of skipped child, summed. $SKIPPED_CLAUSE is set by either
  # `SKIPPED_CHILDREN` (nameable) or `unsafe_children` (counted, never named),
  # and it can be set by the second ALONE — so counting only the first would
  # render "0 child directories ... were not read" on exactly the run where the
  # count is the entire report.
  skipped_total=$(( ${#SKIPPED_CHILDREN[@]} + unsafe_children ))
  authority_lost="$skipped_total child $(plural "$skipped_total" directory directories) carrying a skills.lock $(plural "$skipped_total" was were) not read"
fi
if [ -n "$authority_lost" ]; then
  : >"$tmp/claims.nul"
fi

# is_conflicted <name> — true when two LOCKS named different digests for it.
#
# A linear scan over a list that holds one entry per conflicting DESTINATION,
# which in any healthy session is empty: bash 3.2 (still what macOS ships) has
# no associative arrays, and this is the same trade the record lookup in
# `may_replace` already makes.
is_conflicted () {
  local subject="$1" at=0
  while [ "$at" -lt "${#CONFLICT_NAME[@]}" ]; do
    if [ "${CONFLICT_NAME[$at]}" = "$subject" ]; then return 0; fi
    at=$((at + 1))
  done
  return 1
}

# The directories a repo-owned skill can win from: the project dir, plus every
# ACCEPTED lock's own repo. In a multi-repo session the project dir is the
# PARENT of the repos and has no `.claude/skills` at all, so the guard that
# exists for the C3 shadowing hazard would be inert there — a repo shipping both
# a lock naming X and its own `.claude/skills/X/SKILL.md` has made the more
# specific declaration, and overwriting it in the flat personal dir is exactly
# what the guard is for.
#
# The project dir is excluded from this list rather than repeated in it, so the
# guard below can still say plainly which directory won.
REPO_OWNED_DIRS=()
if [ "${#ACCEPTED[@]}" -gt 0 ]; then
  for accepted_lock in "${ACCEPTED[@]}"; do
    accepted_dir="${accepted_lock%/*}"
    if [ "$accepted_dir" = "$PROJECT_DIR_REAL" ]; then continue; fi
    seen_dir=0
    if [ "${#REPO_OWNED_DIRS[@]}" -gt 0 ]; then
      for existing_dir in "${REPO_OWNED_DIRS[@]}"; do
        if [ "$existing_dir" = "$accepted_dir" ]; then seen_dir=1; break; fi
      done
    fi
    if [ "$seen_dir" -eq 0 ]; then REPO_OWNED_DIRS+=("$accepted_dir"); fi
  done
fi

# Parallel indexed arrays rather than one associative array: bash 3.2 (still
# what macOS ships) has no associative arrays, and the indices here are the
# source numbers python already assigned to every skill row.
SRC_NAME=()
SRC_URL=()
SRC_REF=()
SRC_LAYOUT=()
while IFS= read -r -d '' name \
   && IFS= read -r -d '' url \
   && IFS= read -r -d '' ref \
   && IFS= read -r -d '' layout; do
  SRC_NAME+=("$name"); SRC_URL+=("$url"); SRC_REF+=("$ref"); SRC_LAYOUT+=("$layout")
done < "$tmp/sources.nul"
# The verifiable python<->bash contract: python said how many sources it wrote;
# if bash did not read exactly that many COMPLETE 4-field records, the stream
# desynced and every skill's source index is now suspect. Refuse, don't guess.
if [ "${#SRC_NAME[@]}" -ne "$NSOURCES" ]; then
  purge_locked_destinations
  emit "skills: DEGRADED — could not read $LOCK_LABEL (source framing mismatch: $NSOURCES declared, ${#SRC_NAME[@]} read; see $LOG)"
fi

SRC_SHORT=()
SRC_OK=()
SRC_COMMIT=()    # resolved commit per source, "" when failed or unknown
SRC_LOST=()      # ", "-joined skill names a failed source could not supply
SRC_LOST_N=()
fetched=0
unreachable=()
index=0
while [ "$index" -lt "${#SRC_NAME[@]}" ]; do
  name="${SRC_NAME[$index]}"
  url="${SRC_URL[$index]}"
  ref="${SRC_REF[$index]}"
  layout="${SRC_LAYOUT[$index]}"
  short="$ref"
  if [ "${#short}" -eq 40 ]; then short="${short:0:7}"; fi
  SRC_SHORT+=("$short"); SRC_LOST+=(""); SRC_LOST_N+=(0)
  if fetch_source "$tmp/reg-$index" "$url" "$ref"; then
    SRC_OK+=(1)
    SRC_COMMIT+=("$(source_commit "$tmp/reg-$index" "$ref")")
    fetched=$((fetched + 1))
  else
    SRC_OK+=(0)
    SRC_COMMIT+=("")
    unreachable+=("${name}@${ref}")
  fi
  echo "source[$index] name=$name ref=$ref layout=$layout ok=${SRC_OK[$index]}" >>"$LOG"
  index=$((index + 1))
done

# One unreachable registry degrades only its own skills — the rest still
# install. All of them unreachable is the old single-source failure, and keeps
# its verdict: there is nothing to install and nothing further to say — but the
# purge is what makes "nothing to install" also mean "nothing is installed".
if [ "$fetched" -eq 0 ]; then
  purge_locked_destinations
  emit "skills: DEGRADED — could not fetch $(join_names "${unreachable[@]}") (network, or a bad ref in $LOCK_LABEL; see $LOG)"
fi

# --- cross-lock contests: the newer pin of one registry (ADR 0022) ---------
# The reader marks a name `contest` when two or more locks name it at different
# digests but every row is the same `<bundle>/<skill>` from the same registry,
# pinned at different full commit SHAs. Usually that is one lock lagging the
# other: the registry re-pins its own lock the moment a skill changes and the
# consumer locks catch up later. Now that every source is fetched, the
# registry's own history can say which pin is newer, and that is the only
# tiebreak taken: the row from the lock whose ref DESCENDS from every other
# contesting ref installs, verified against that lock's own digest by the
# ordinary install path. No digest from a losing lock is used for the name.
#
# Everything this cannot PROVE stays the conflict it was before ADR 0022, with
# the same notice, the same `dup` arm and the same removal: a source that did
# not fetch, a ref that is not 40-hex, one source pinning two digests for the
# name, refs that have diverged, two incomparable "newest" refs, or ancestry
# that cannot be established inside the bounded history or the fetch budget.
# "Not shown to be an ancestor" never means "pick something else".
#
# HOW ANCESTRY IS FETCHED, AND BOUNDED. Every source is a `--depth 1` clone, so
# the history needed is not on disk. For a candidate descendant W, its own
# checkout is deepened with `--shallow-since` set to the OLDEST other
# contesting commit's committer time minus $CONTEST_MARGIN, through `run_git`,
# so it spends the same 60-second budget and gets the same process-group kill
# as the first fetch. The server sends only commits reachable from W, so an
# older pin that is present afterwards is reachable from it, and `merge-base
# --is-ancestor` confirms that locally. A pin outside that window -- a commit on
# the path dated before the cutoff -- is simply absent, `merge-base` exits 128,
# and the contest fails closed. The margin absorbs ordinary clock skew between
# committers; it is not a correctness bound, and getting it wrong can only cost
# an install, never choose the wrong one. A gap wider than $CONTEST_WINDOW
# between the candidate and the oldest other pin is not fetched across at all.
#
# DESCENT ALONE DOES NOT WIN. The winner must also be reachable from the
# registry's DEFAULT BRANCH (see `on_default_branch`): GitHub serves fork and
# pull-request commits by SHA through the upstream URL, so an unmerged commit
# whose parent is the honest pin would otherwise descend from it and win.
#
# NOR DOES BEING MERGED. The winner's tree at the skill's path must be the very
# tree the default branch's tip has there now (see `matches_default_head`), so a
# merged change the registry later reverted cannot win with withdrawn bytes.
#
# Every ref handed to git here is re-validated as 40 lowercase hex first, so no
# lock-supplied string can be read as an option. The reads (`log`, `merge-base`)
# are local and touch no network, so they call git directly; the one network
# call, the deepen, goes through `run_git`.
CONTEST_MARGIN=86400
# The widest gap, in seconds, between the newest candidate's commit time and the
# oldest other pin that this run will fetch history across. Committer dates are
# whatever the author wrote, so an older pin carrying a forged ancient date would
# otherwise turn the deepen into a full-history fetch; past this window the
# contest fails closed instead. Ninety days is far beyond any real bumper lag.
CONTEST_WINDOW=$(( 90 * 86400 ))
CT_NAME=()
CT_KEY=()
CT_RELPATH=()
CT_DIGEST=()
CT_INDEX=()
if [ -f "$tmp/skills.nul" ]; then
  while IFS= read -r -d '' key \
     && IFS= read -r -d '' want \
     && IFS= read -r -d '' index \
     && IFS= read -r -d '' relpath \
     && IFS= read -r -d '' status; do
    if [ "$status" = "contest" ]; then
      CT_NAME+=("${key##*/}"); CT_KEY+=("$key"); CT_RELPATH+=("$relpath")
      CT_DIGEST+=("$want"); CT_INDEX+=("$index")
    fi
  done < "$tmp/skills.nul"
fi

# Resolved contests: the name, the winning source index and the winning
# digest, plus whether the install loop has consumed the winning row yet (two
# locks at the newest pin are one install, as in case (a)).
WON_NAME=()
WON_INDEX=()
WON_DIGEST=()
WON_SEEN=()
WON_OK=()
# Sources already deepened, and the cutoff each was deepened to, so a second
# contested name between the same two pins costs no second fetch.
DEEP_INDEX=()
DEEP_CUT=()
DEFAULT_DIR=""
DEFAULT_HEAD=""
# The registry's DEFAULT BRANCH, fetched per registry URL into its own scratch
# repository: the URL, the directory, and the cutoff it was fetched to.
DEF_URL=()
DEF_DIR=()
DEF_CUT=()

# commit_time <source index> — the committer time of that source's pinned
# commit, as digits, or nothing.
commit_time () {
  local out
  out="$(git "${GIT_VERBATIM[@]}" -C "$tmp/reg-$1" log -1 --format=%ct "${SRC_REF[$1]}" -- 2>>"$LOG" </dev/null)" || return 1
  # 1-12 digits: a commit time, not an arbitrarily long number for $(( )).
  [[ "$out" =~ ^[0-9]{1,12}$ ]] || return 1
  printf '%s' "$out"
}

# deepen_to <source index> <epoch> — make that checkout's history reach back to
# <epoch>. Fails closed when the budget is spent.
deepen_to () {
  local at=0
  while [ "$at" -lt "${#DEEP_INDEX[@]}" ]; do
    if [ "${DEEP_INDEX[$at]}" = "$1" ] && [ "${DEEP_CUT[$at]}" -le "$2" ]; then return 0; fi
    at=$((at + 1))
  done
  if [ $(( fetch_deadline - SECONDS )) -lt 1 ]; then
    echo "contest: fetch budget spent before deepening source[$1]" >>"$LOG"
    return 1
  fi
  run_git -C "$tmp/reg-$1" fetch -q --shallow-since="@$2" origin "${SRC_REF[$1]}" \
    >>"$LOG" 2>&1 </dev/null || return 1
  DEEP_INDEX+=("$1"); DEEP_CUT+=("$2")
}

# on_default_branch <source index> <epoch> — is that source's pinned commit
# reachable from its registry's DEFAULT BRANCH (the remote's HEAD)?
#
# Descending from the honest pin is not enough on its own. GitHub serves every
# object in a repository's fork network by SHA through the upstream URL, so a
# lock pinning an unmerged pull-request or fork commit whose parent is the
# honest pin fetches cleanly, descends from it, and would otherwise WIN. A
# commit the registry has actually merged is reachable from its default branch;
# an unmerged one is not. So the remote's `HEAD` -- asked for by name, never a
# hardcoded `main` -- is fetched into a SEPARATE scratch repository, bounded by
# `--shallow-since` at the winner's commit time minus the margin, and the
# winner must be an ancestor of what came back. A separate repository, because
# only objects reachable from that HEAD arrive there: the winner being present
# at all is what reachability means, and an absent winner makes `merge-base`
# exit 128, which fails closed like every other undetermined case.
on_default_branch () {
  local src="$1" cut="$2" url="${SRC_URL[$1]}" at=0 dir="" fetched_cut="" head
  if [ "$cut" -lt 1 ]; then cut=1; fi
  while [ "$at" -lt "${#DEF_URL[@]}" ]; do
    if [ "${DEF_URL[$at]}" = "$url" ]; then dir="${DEF_DIR[$at]}"; fetched_cut="${DEF_CUT[$at]}"; break; fi
    at=$((at + 1))
  done
  if [ -z "$dir" ]; then
    dir="$tmp/default-${#DEF_URL[@]}"
    { run_git init -q "$dir" && run_git -C "$dir" remote add origin "$url"; } \
      >>"$LOG" 2>&1 </dev/null || return 1
    DEF_URL+=("$url"); DEF_DIR+=("$dir"); DEF_CUT+=("")
  fi
  if [ -z "$fetched_cut" ] || [ "$fetched_cut" -gt "$cut" ]; then
    if [ $(( fetch_deadline - SECONDS )) -lt 1 ]; then
      echo "contest: fetch budget spent before fetching the default branch of source[$src]" >>"$LOG"
      return 1
    fi
    run_git -C "$dir" fetch -q --shallow-since="@$cut" origin HEAD \
      >>"$LOG" 2>&1 </dev/null || return 1
    DEF_CUT[at]="$cut"
  fi
  head="$(git "${GIT_VERBATIM[@]}" -C "$dir" rev-parse --verify --quiet FETCH_HEAD 2>>"$LOG" </dev/null)" || return 1
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
  DEFAULT_DIR="$dir"; DEFAULT_HEAD="$head"
  git "${GIT_VERBATIM[@]}" -C "$dir" merge-base --is-ancestor "${SRC_REF[$src]}" "$head" \
    >>"$LOG" 2>&1 </dev/null
}

# matches_default_head <source index> <relpath> — does that source's pinned
# commit hold the SAME tree at <relpath> as the default branch's tip, fetched by
# the `on_default_branch` call just before this one?
#
# Being merged is not being current. A newer commit that the registry later
# REVERTED descends from the honest pin and sits on the default branch, and would
# otherwise win with exactly the bytes the registry withdrew. So the winner wins
# only if its copy of the skill is what the registry ships TODAY: the tree object
# id at <relpath> must be identical in both. Missing on either side, or a path
# that is not a plain relative one, fails closed.
matches_default_head () {
  local mine theirs
  case "/$2/" in */../*|*/./*|*//*) return 1 ;; esac
  [[ "$2" =~ ^[A-Za-z0-9._/-]+$ ]] || return 1
  mine="$(git "${GIT_VERBATIM[@]}" -C "$tmp/reg-$1" rev-parse --verify --quiet "${SRC_REF[$1]}:$2" 2>>"$LOG" </dev/null)" || return 1
  theirs="$(git "${GIT_VERBATIM[@]}" -C "$DEFAULT_DIR" rev-parse --verify --quiet "$DEFAULT_HEAD:$2" 2>>"$LOG" </dev/null)" || return 1
  [[ "$mine" =~ ^[0-9a-f]{40}$ ]] && [ "$mine" = "$theirs" ] || return 1
  # THE SAME TREE IS NOT YET THE SAME BYTES. A `.gitattributes` at the root or
  # in any parent directory of <relpath> (eol=crlf, working-tree-encoding,
  # ident) changes what checkout writes, and the tree id above cannot see it --
  # a merged-then-reverted root `.gitattributes` would otherwise install bytes
  # today`s default branch does not produce. So each of those files must be the
  # same blob on both sides, or absent on both. One inside <relpath> is part of
  # its tree, so it is already covered.
  # The root `.lfsconfig` the same way: it can point a checkout at different
  # LFS content without touching the tree either.
  mine="$(git "${GIT_VERBATIM[@]}" -C "$tmp/reg-$1" rev-parse --verify --quiet "${SRC_REF[$1]}:.lfsconfig" 2>>"$LOG" </dev/null)" || mine=""
  theirs="$(git "${GIT_VERBATIM[@]}" -C "$DEFAULT_DIR" rev-parse --verify --quiet "$DEFAULT_HEAD:.lfsconfig" 2>>"$LOG" </dev/null)" || theirs=""
  [ "$mine" = "$theirs" ] || return 1
  local dir="" rest="$2" attr
  while :; do
    attr="${dir}.gitattributes"
    mine="$(git "${GIT_VERBATIM[@]}" -C "$tmp/reg-$1" rev-parse --verify --quiet "${SRC_REF[$1]}:$attr" 2>>"$LOG" </dev/null)" || mine=""
    theirs="$(git "${GIT_VERBATIM[@]}" -C "$DEFAULT_DIR" rev-parse --verify --quiet "$DEFAULT_HEAD:$attr" 2>>"$LOG" </dev/null)" || theirs=""
    [ "$mine" = "$theirs" ] || return 1
    case "$rest" in */*) ;; *) break ;; esac
    dir="$dir${rest%%/*}/"
    rest="${rest#*/}"
  done
}

# resolve_contest <name> — record the winning row for <name> in WON_*, or fail.
resolve_contest () {
  local subject="$1" at=0 idx url="" key0="" rel0="" d seen i ids=() digs=() times=() t
  local cand best best_t oldest other ok tried=()
  while [ "$at" -lt "${#CT_NAME[@]}" ]; do
    if [ "${CT_NAME[$at]}" = "$subject" ]; then
      idx="${CT_INDEX[$at]}"
      [[ "$idx" =~ ^[0-9]+$ ]] && [ "$idx" -lt "${#SRC_NAME[@]}" ] || return 1
      [ "${SRC_OK[$idx]}" -eq 1 ] || return 1
      [[ "${SRC_REF[$idx]}" =~ ^[0-9a-f]{40}$ ]] || return 1
      if [ -z "$url" ]; then url="${SRC_URL[$idx]}"; fi
      [ "${SRC_URL[$idx]}" = "$url" ] || return 1
      # One `<bundle>/<skill>` key, as the reader already required: the same
      # skill name from two bundles is two different skills, not two pins.
      if [ -z "$key0" ]; then key0="${CT_KEY[$at]}"; fi
      [ "${CT_KEY[$at]}" = "$key0" ] || return 1
      # One path inside the registry, as the reader already required: a lock`s
      # own `layout` can route the same key to a different directory.
      if [ -z "$rel0" ]; then rel0="${CT_RELPATH[$at]}"; fi
      [ "${CT_RELPATH[$at]}" = "$rel0" ] || return 1
      seen=0
      i=0
      while [ "$i" -lt "${#ids[@]}" ]; do
        if [ "${ids[$i]}" = "$idx" ]; then
          seen=1
          # One source naming two digests for one name has nothing to order.
          [ "${digs[$i]}" = "${CT_DIGEST[$at]}" ] || return 1
        fi
        i=$((i + 1))
      done
      if [ "$seen" -eq 0 ]; then ids+=("$idx"); digs+=("${CT_DIGEST[$at]}"); fi
    fi
    at=$((at + 1))
  done
  [ "${#ids[@]}" -ge 2 ] || return 1
  for d in "${ids[@]}"; do
    t="$(commit_time "$d")" || return 1
    times+=("$t")
  done
  # Candidates newest-first by committer time; at most one can descend from all
  # the others, so the first that is proven wins and the rest are not tried.
  while [ "${#tried[@]}" -lt "${#ids[@]}" ]; do
    best=""; best_t=-1
    i=0
    while [ "$i" -lt "${#ids[@]}" ]; do
      cand=0
      if [ "${#tried[@]}" -gt 0 ]; then
        for d in "${tried[@]}"; do if [ "$d" = "$i" ]; then cand=1; fi; done
      fi
      if [ "$cand" -eq 0 ] && [ "${times[$i]}" -gt "$best_t" ]; then best="$i"; best_t="${times[$i]}"; fi
      i=$((i + 1))
    done
    tried+=("$best")
    oldest=""
    i=0
    while [ "$i" -lt "${#ids[@]}" ]; do
      if [ "$i" != "$best" ] && { [ -z "$oldest" ] || [ "${times[$i]}" -lt "$oldest" ]; }; then
        oldest="${times[$i]}"
      fi
      i=$((i + 1))
    done
    # Dates must run forward: a candidate older than another pin cannot be its
    # descendant in any history this hook is willing to believe.
    if [ "$best_t" -lt "$oldest" ]; then
      echo "contest: $subject candidate source[${ids[$best]}] is dated before another pin" >>"$LOG"
      continue
    fi
    if [ $(( best_t - oldest )) -gt "$CONTEST_WINDOW" ]; then
      echo "contest: $subject spans more than the $CONTEST_WINDOW-second window from source[${ids[$best]}]" >>"$LOG"
      continue
    fi
    oldest=$(( oldest - CONTEST_MARGIN ))
    if [ "$oldest" -lt 1 ]; then oldest=1; fi
    deepen_to "${ids[$best]}" "$oldest" || continue
    ok=1
    i=0
    while [ "$i" -lt "${#ids[@]}" ]; do
      if [ "$i" != "$best" ]; then
        other="${ids[$i]}"
        if ! git "${GIT_VERBATIM[@]}" -C "$tmp/reg-${ids[$best]}" merge-base --is-ancestor \
             "${SRC_REF[$other]}" "${SRC_REF[${ids[$best]}]}" >>"$LOG" 2>&1 </dev/null; then
          ok=0
          break
        fi
      fi
      i=$((i + 1))
    done
    if [ "$ok" -eq 1 ] && ! on_default_branch "${ids[$best]}" $(( best_t - CONTEST_MARGIN )); then
      echo "contest: $subject pin at source[${ids[$best]}] is not on the registry's default branch" >>"$LOG"
      ok=0
    fi
    if [ "$ok" -eq 1 ] && ! matches_default_head "${ids[$best]}" "$rel0"; then
      echo "contest: $subject pin at source[${ids[$best]}] differs from the default branch tip at $rel0" >>"$LOG"
      ok=0
    fi
    if [ "$ok" -eq 1 ]; then
      WON_NAME+=("$subject"); WON_INDEX+=("${ids[$best]}")
      WON_DIGEST+=("${digs[$best]}"); WON_SEEN+=(0); WON_OK+=(0)
      echo "contest: $subject resolved to source[${ids[$best]}], which descends from every other pin" >>"$LOG"
      return 0
    fi
  done
  echo "contest: $subject left in conflict (no pin provably descends from every other)" >>"$LOG"
  return 1
}

if [ "${#CT_NAME[@]}" -gt 0 ]; then
  contest_done=()
  at=0
  while [ "$at" -lt "${#CT_NAME[@]}" ]; do
    subject="${CT_NAME[$at]}"
    seen=0
    if [ "${#contest_done[@]}" -gt 0 ]; then
      for done_name in "${contest_done[@]}"; do
        if [ "$done_name" = "$subject" ]; then seen=1; break; fi
      done
    fi
    if [ "$seen" -eq 0 ]; then
      contest_done+=("$subject")
      resolve_contest "$subject" || true
    fi
    at=$((at + 1))
  done
fi

# classify_contest_row <name> <index> <digest> — sets $contest_role for one `contest`
# row: `winner` (install it), `loser` (another row of a resolved contest, so
# skip it without touching the destination), or `conflict` (unresolved). For a
# winner, $contest_won_at is its WON_* slot, so a verified install can be noted.
classify_contest_row () {
  local at=0
  contest_role="conflict"
  contest_won_at=""
  while [ "$at" -lt "${#WON_NAME[@]}" ]; do
    if [ "${WON_NAME[$at]}" = "$1" ]; then
      contest_role="loser"
      if [ "${WON_SEEN[$at]}" -eq 0 ] && [ "${WON_INDEX[$at]}" = "$2" ] \
         && [ "${WON_DIGEST[$at]}" = "$3" ]; then
        WON_SEEN[at]=1
        contest_role="winner"
        contest_won_at="$at"
      fi
      return 0
    fi
    at=$((at + 1))
  done
}

# A resolved contest is not a conflict: drop its provisional conflict entry,
# keeping every other entry in its original order.
if [ "${#WON_NAME[@]}" -gt 0 ]; then
  kept_name=()
  kept_locks=()
  at=0
  while [ "$at" -lt "${#CONFLICT_NAME[@]}" ]; do
    won=0
    for won_name in "${WON_NAME[@]}"; do
      if [ "$won_name" = "${CONFLICT_NAME[$at]}" ]; then won=1; break; fi
    done
    if [ "$won" -eq 0 ]; then
      kept_name+=("${CONFLICT_NAME[$at]}"); kept_locks+=("${CONFLICT_LOCKS[$at]}")
    fi
    at=$((at + 1))
  done
  CONFLICT_NAME=()
  CONFLICT_LOCKS=()
  if [ "${#kept_name[@]}" -gt 0 ]; then
    CONFLICT_NAME=("${kept_name[@]}"); CONFLICT_LOCKS=("${kept_locks[@]}")
  fi
fi

# --- the digest ------------------------------------------------------------
# digest_dir <dir> — print the sha256 digest of one installed skill directory.
#
# INLINE, and deliberately so: see the header. This hook never executes anything
# it fetched, and the previous design — look for `scripts/generate_skills_lock.py`
# beside the hook, then in the project, then in ANY fetched registry — handed the
# integrity check itself to whichever repo answered first. There is no $GEN
# lookup left to fall back through.
#
# This is a SECOND copy of the algorithm, which the original design avoided on
# the sound grounds that an independently written copy drifts. It is therefore
# not independent: it mirrors `digest_skill_dir` in
# scripts/generate_skills_lock.py line for line (see the module docstring's
# "The digest" section for the specification), and
# `test_the_hooks_digest_agrees_with_the_generators_on_a_tricky_skill` asserts
# the two produce the same digest for a non-trivial directory. Change one, change the other, and
# let that test say so.
digest_dir () {
  # `-I` (isolated): see the header. This is the invocation the isolation
  # matters most for — without it a `hashlib.py` in the project directory is the
  # hasher, and every digest in the lock verifies against whatever it says.
  python3 -I - "$1" 2>>"$LOG" <<'DIGEST_PY'
import hashlib, pathlib, sys

# The skill directory ITSELF may not be a link either (ADR 0012): resolving it
# first would digest the TARGET's bytes under this skill's name. Checked before
# resolve(), which would erase the answer; the generator refuses the same in
# collect_skills, and this side must be the stricter of the two.
if pathlib.Path(sys.argv[1]).is_symlink():
    sys.exit("symlinked skill directory: %s" % sys.argv[1])
root = pathlib.Path(sys.argv[1]).resolve()
if not root.is_dir():
    sys.exit("not a directory: %s" % sys.argv[1])
entries = []
for candidate in root.rglob("*"):
    # A SYMLINK IS REFUSED, NOT DIGESTED — the mirror of the guard in
    # `digest_skill_dir`, and the fuller reasoning lives there. `is_file()`
    # FOLLOWS symlinks, so a symlink to a DIRECTORY and a DANGLING symlink
    # both answered false here and contributed NO manifest entry at all,
    # which let two different installed trees carry one digest.
    #
    # This side is the one that matters most: the hook consumes locks
    # authored elsewhere, so per E4 it must be the stricter of the two.
    # Exiting here prints nothing on stdout, and every caller of `digest_dir`
    # already treats an empty answer as a failed measurement — `may_replace`
    # by its `-n "$have"` guard, the install loop by the `$got` = `$want`
    # comparison — so a symlink-bearing skill fails integrity, its bytes are
    # removed rather than left live, and the verdict says so. Fail-closed.
    if candidate.is_symlink():
        sys.exit("symlink in skill directory: %s"
                 % candidate.relative_to(root).as_posix())
    if not candidate.is_file():
        continue  # directories carry no bytes
    entries.append((candidate.relative_to(root).as_posix(), candidate))
manifest = "".join(
    f"{relpath}\0{hashlib.sha256(file_path.read_bytes()).hexdigest()}\n"
    for relpath, file_path in sorted(entries, key=lambda entry: entry[0])
)
print(hashlib.sha256(manifest.encode("utf-8")).hexdigest())
DIGEST_PY
}

# --- install + verify ------------------------------------------------------
mkdir -p "$DEST" || { purge_locked_destinations; emit "skills: DEGRADED — could not create $DEST (check permissions on \$HOME)"; }

# --- what this hook may overwrite ------------------------------------------
# $DEST is the USER's directory. The orphan prune at the bottom has always known
# that — it removes a stale skill only when the install RECORD says this hook
# put it there and its bytes are still exactly what was installed. The install
# loop below did not: it opened by unconditionally `rm -rf`-ing its destination,
# before consulting anything, so a hand-placed ~/.claude/skills/<name> sharing a
# name with a locked skill was destroyed and the verdict still read
# `skills: N/N … — OK`. That is the shadowing hazard C3 documented on the
# personal-store side and never closed on this one.
#
# The bound on that blast radius today is an ACCIDENT — the hook does not fire
# in a multi-repo session (#84) — and every proposal that fixes #84 removes it.
# So the same test the prune uses is applied here, BEFORE the first removal:
# what this hook cannot show it installed, it does not overwrite either.
#
# Deliberately NOT extended to `purge_locked_destinations`: that function exists
# so a verdict reporting a failed install cannot leave the previous run's
# UNVERIFIED bytes live, and its tests assert exactly that, provenance and all.
# Gating it is a separate argument with its own trade, not part of this one.
RECORD="$DEST/.skills-bootstrap-installed.json"

# The (name, digest) pairs the record claims as this hook's own installs.
#
# Its exit status is deliberately IGNORED: a record that is missing (first run),
# unreadable, or malformed yields no stream, hence no attributions, hence an
# install loop that overwrites nothing — the safe direction of the same rule.
# The corruption itself is still reported, by the planner below, which fails on
# the identical file and sets $record_unreadable.
#
# `-I` (isolated): see the header. This decides which of the user's directories
# the loop below may `rm -rf`, so a `json.py` or `re.py` in the project dir must
# not be what reads and validates it.
RECORD_PATH="$RECORD" TMP_DIR="$tmp" python3 -I - >>"$LOG" 2>&1 <<'RECORDED_PY'
import json, os, re, stat, sys

NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
DIGEST = re.compile(r"[0-9a-f]{64}")


def open_nonblocking(path, flags):
    # A FIFO left at the record's path would block a plain open until a writer
    # appeared; non-blocking, it opens at once and the fstat below refuses it.
    return os.open(path, flags | getattr(os, "O_NONBLOCK", 0))


try:
    with open(os.environ["RECORD_PATH"], encoding="utf-8",
              opener=open_nonblocking) as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            sys.exit(3)
        record = json.load(handle)
except FileNotFoundError:
    record = {"installed": []}          # first run: nothing was ever recorded
except (OSError, ValueError):
    sys.exit(3)
if not isinstance(record, dict) or not isinstance(record.get("installed"), list):
    sys.exit(3)

rows = []
for entry in record["installed"]:
    if not isinstance(entry, dict):
        continue                        # one bad entry is skipped, not fatal
    name, digest = entry.get("name"), entry.get("digest")
    if not isinstance(name, str) or not isinstance(digest, str):
        continue
    # The lock reader's charsets, applied again on the way OUT of a file sitting
    # in a directory anyone with the user's shell can write. A name that cannot
    # be validated can never be shown safe to overwrite.
    if NAME.fullmatch(name) and DIGEST.fullmatch(digest):
        rows.append((name, digest))

with open(os.path.join(os.environ["TMP_DIR"], "recorded.nul"), "w",
          encoding="utf-8", newline="") as handle:  # LF only -- see above
    for row in rows:
        for field in row:
            handle.write(field)
            handle.write("\0")
RECORDED_PY

# Parallel indexed arrays, scanned linearly: this targets bash 3.2, which has no
# associative arrays, and a lock holds tens of skills rather than thousands.
REC_NAME=()
REC_DIGEST=()
if [ -f "$tmp/recorded.nul" ]; then
  while IFS= read -r -d '' rec_name && IFS= read -r -d '' rec_digest; do
    REC_NAME+=("$rec_name")
    REC_DIGEST+=("$rec_digest")
  done < "$tmp/recorded.nul"
fi

# may_replace <name> <locked-digest> — is $DEST/<name> this hook's to overwrite?
#
# True in exactly three cases, and false for everything else:
#
#   * nothing is there — there is no directory to destroy;
#   * what IS there already digests to the digest the lock names, so replacing
#     it cannot change a byte anyone would notice. Provenance is irrelevant when
#     the outcome is content-identical, and this is the clause that keeps an
#     UNREADABLE record a one-run blind spot rather than a permanent stall: with
#     no attributions at all, the skills already correctly installed still
#     re-install, and the run rewrites the record it could not read. Without it,
#     one corrupt file would refuse every skill forever — and the only other way
#     out of that, "overwrite freely when the record is unreadable", hands the
#     whole guard to anyone who can corrupt one file;
#   * the record claims that exact name AND the bytes on disk still digest to
#     what was installed — this hook's own prior install, untouched. Replacing
#     it is how an UPDATE is delivered, so this case must stay.
#
# Everything else — never installed by this hook, installed but EDITED since
# (the user has taken ownership of it), or unmeasurable — is somebody else's.
#
# `-n "$have"` is not redundant with either equality: `digest_dir` prints NOTHING
# when it fails, so two empty strings would compare EQUAL and hand back a
# directory nothing was ever measured against.
may_replace () {
  local want_name="$1" locked="$2" at=0 recorded="" have
  if [ ! -e "$DEST/$want_name" ] && [ ! -L "$DEST/$want_name" ]; then return 0; fi
  have="$(digest_dir "$DEST/$want_name")"
  [ -n "$have" ] || return 1
  if [ "$have" = "$locked" ]; then return 0; fi
  while [ "$at" -lt "${#REC_NAME[@]}" ]; do
    if [ "${REC_NAME[$at]}" = "$want_name" ]; then recorded="${REC_DIGEST[$at]}"; break; fi
    at=$((at + 1))
  done
  [ -n "$recorded" ] && [ "$have" = "$recorded" ]
}

# --- skills an account plugin already delivers (adam-agentskills#116) -------
# In a claude.ai cloud session the account's enabled plugins are synced into
# ~/.claude/plugins/synced/<bucket>/<plugin>/ before SessionStart hooks run (the
# fleet-guidance hook itself arrives that way). A locked skill that such a
# plugin also ships then loads twice: once as `<name>` from this hook, once as
# `<plugin>:<name>` from the plugin, costing its description twice and leaving
# it unclear which copy a session used. So a skill is NOT installed here when a
# synced plugin delivers the same <bundle>/<name> from the marketplace named
# after the lock source's repository. It is reported, and the hook's own prior
# copy is removed, through the collision arm below.
#
# Claude mode only: Codex never loads Claude's synced plugins, and on a durable
# machine this hook has already exited. The manifest is read as data with
# `python3 -I`; a name is matched only if the plugin's own skill directory is a
# real directory holding a SKILL.md file. Anything unreadable matches nothing,
# so the failure direction is the old behavior: the skill installs (twice).
PLUGIN_DELIVERED=()
# Only with CLAUDE_PROJECT_DIR set: without it PROJECT_DIR may be a child repo
# whose settings Claude Code never loads, so an off switch could be missed.
if [ "$MODE_CODEX_CLOUD" -eq 0 ] && [ -n "${CLAUDE_PROJECT_DIR:-}" ] \
   && [ -d "$HOME/.claude/plugins/synced" ]; then
  while IFS= read -r -d '' entry; do
    PLUGIN_DELIVERED+=("$entry")
  done < <(SYNCED_ROOT="$HOME/.claude/plugins/synced" \
             USER_SETTINGS="$HOME/.claude/settings.json" \
             PROJECT_SETTINGS="$CLAUDE_PROJECT_DIR/.claude/settings.json" \
             LOCAL_SETTINGS="$CLAUDE_PROJECT_DIR/.claude/settings.local.json" \
             python3 -I - 2>>"$LOG" <<'SYNCED_PY'
import json, os, re, stat, sys
root = os.environ["SYNCED_ROOT"]
SAFE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\Z")


def load(path):
    """JSON from a regular file only: a FIFO or device must not block the hook.

    lstat first, then a non-blocking open checked again with fstat, the way the
    install-record reader does it. Anything else, or bad JSON, is None.
    """
    try:
        if not stat.S_ISREG(os.lstat(path).st_mode):
            return None
        fd = os.open(path, os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
        with os.fdopen(fd, encoding="utf-8") as fh:
            if not stat.S_ISREG(os.fstat(fh.fileno()).st_mode):
                return None
            return json.load(fh)
    except (OSError, ValueError, RecursionError):
        return None


# enabledPlugins, lowest precedence first (user, project, local), the later file
# winning per key. A plugin some settings file turns off is not loaded, so it
# delivers nothing and the hook installs the skill as before.
# A settings file that exists but cannot be read might be the one that turns a
# plugin off, so it makes the whole answer unknown: deliver nothing, install.
enabled = {}
for path in (os.environ["USER_SETTINGS"], os.environ["PROJECT_SETTINGS"],
             os.environ["LOCAL_SETTINGS"]):
    if not os.path.lexists(path):
        continue
    data = load(path)
    if not isinstance(data, dict):
        sys.exit(0)
    value = data.get("enabledPlugins", {})
    if not isinstance(value, dict):
        sys.exit(0)
    enabled.update(value)
out = []
try:
    buckets = [b for b in sorted(os.listdir(root)) if not b.startswith(".")]
except OSError:
    buckets = []
# One signed-in account, one bucket. Several mean this cannot tell which account
# the session loads, so it trusts none of them.
if len(buckets) != 1:
    buckets = []
for bucket in buckets:
    base = os.path.join(root, bucket)
    if bucket.startswith(".") or os.path.islink(base) or not os.path.isdir(base):
        continue
    data = load(os.path.join(base, "manifest.json"))
    plugins = data.get("plugins") if isinstance(data, dict) else None
    if not isinstance(plugins, list):
        continue
    for plugin in plugins:
        if not isinstance(plugin, dict):
            continue
        name, market = plugin.get("name"), plugin.get("marketplaceName")
        if not (isinstance(name, str) and isinstance(market, str)
                and SAFE.match(name) and SAFE.match(market)):
            continue
        # The only preference ever observed on a loaded plugin; anything else
        # is not known to load, so it delivers nothing.
        if plugin.get("installationPreference") != "available" \
                or plugin.get("enabled") not in (None, True):
            continue
        if enabled.get(f"{name}@synced") is False \
                or enabled.get(f"{name}@{market}") is False:
            continue
        skills = os.path.join(base, name, "skills")
        if os.path.islink(os.path.join(base, name)) or os.path.islink(skills) \
                or not os.path.isdir(skills):
            continue
        for skill in sorted(os.listdir(skills)):
            sdir = os.path.join(skills, skill)
            if SAFE.match(skill) and not os.path.islink(sdir) \
                    and os.path.isfile(os.path.join(sdir, "SKILL.md")) \
                    and not os.path.islink(os.path.join(sdir, "SKILL.md")):
                out.append(f"{market}/{name}/{skill}")
sys.stdout.write("".join(f"{line}\0" for line in sorted(set(out))))
SYNCED_PY
  )
fi

# delivered_by_plugin <source index> <lock key> — does a synced plugin ship it?
# The marketplace a source is served as is its repository's name: the last path
# segment of the source URL, less any `.git`.
delivered_by_plugin() {
  [ "${#PLUGIN_DELIVERED[@]}" -gt 0 ] || return 1
  local url="${SRC_URL[$1]}" market entry
  url="${url%/}"
  market="${url##*/}"
  market="${market%.git}"
  for entry in "${PLUGIN_DELIVERED[@]}"; do
    [ "$entry" = "$market/$2" ] && return 0
  done
  return 1
}

total=0
rows_read=0
ok=0
mismatch=()
collision=()
via_plugin=()
duplicate=()
absent=()
shadowed=()

# `relpath` is where this skill sits inside its source's tree, already resolved
# (layout + bundle + name) and validated by the lock reader above — bash never
# assembles a path out of lock fields itself. Records are NUL-delimited: five
# `read -r -d ''` fields per row, never split on a field's own bytes.
#
# EVERY path that skips a skill removes its destination first, and every removal
# is `${DEST:?}/$name` with $name re-validated in bash immediately below — so a
# verdict that says a skill is unavailable MEANS it is not there, and no
# destructive op trusts a name that arrived over the wire alone.
while IFS= read -r -d '' key \
   && IFS= read -r -d '' want \
   && IFS= read -r -d '' index \
   && IFS= read -r -d '' relpath \
   && IFS= read -r -d '' status; do
  rows_read=$((rows_read + 1))
  contest_won_at=""
  # A `contest` row (ADR 0022) becomes an ordinary row before anything else
  # here looks at it: the winner of a resolved contest is an `install` row,
  # every other row of that contest is skipped BEFORE the may_replace gate and
  # every removal -- it neither counts nor touches the destination the winner
  # owns -- and an unresolved contest is `dup`, which is case (b) exactly.
  if [ "$status" = "contest" ]; then
    classify_contest_row "${key##*/}" "$index" "$want"
    case "$contest_role" in
      loser)  continue ;;
      winner) status="install" ;;
      *)      status="dup" ;;
    esac
  fi
  total=$((total + 1))
  name="${key##*/}"

  # Re-check $name in bash, before any rm -rf/cp uses it. The lock reader
  # already rejects a key whose skill part is '.'/'..' or non-leading-alnum
  # (the 'adam/..' escape that made $name '..' and turned the install `cp` into
  # a write to $HOME/.claude), so this is belt-and-braces — the destructive ops
  # must not rely SOLELY on a wire value. A '.'/'..'/empty name is NOT removed
  # (its `$DEST/$name` would be the install dir or its parent); it is skipped.
  case "$name" in
    "" | . | .. )
      absent+=("$name")
      continue
      ;;
  esac
  if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    absent+=("$name")
    continue
  fi

  # Ahead of EVERY `rm -rf` below, which is what lets those stay as they are:
  # past this point $DEST/$name either does not exist (the removal is a no-op)
  # or is this hook's own prior install (replacing it is the whole delivery
  # mechanism — a locked skill must still be able to receive an update). A
  # directory that is neither is not removed, not overwritten, and not silently
  # skipped: the skill is dropped from this run and NAMED in the verdict, so
  # "your hand-placed skill won" is something the reader is told rather than
  # something they infer from a count.
  if ! may_replace "$name" "$want"; then
    shadowed+=("$name")
    continue
  fi

  # The python<->bash source-index contract: a row's index must name a source
  # bash actually read. Out of range means the framing desynced — remove any
  # stale copy and refuse, rather than resolve against an arbitrary tree.
  if ! [[ "$index" =~ ^[0-9]+$ ]] || [ "$index" -ge "${#SRC_NAME[@]}" ]; then
    rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    absent+=("$name")
    continue
  fi

  if [ "$status" = "dup" ]; then
    rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    # Two rows wanting one destination, in one of two shapes, and the removal is
    # the same for both — which is why this is ONE arm and not two: a second
    # `rm -rf` in this loop for no behavioural difference is a second arm to
    # audit. What differs is the REMEDY, so they are reported apart. Two of ONE
    # lock's bundles shipping the same skill basename is one lock to correct;
    # two LOCKS naming different digests for one destination is two locks to
    # reconcile, and it is reported by the conflict clause below — which names
    # them, because "alpha was not installed" would otherwise send the reader to
    # whichever lock they thought of first.
    if ! is_conflicted "$name"; then
      duplicate+=("$key")
    fi
    continue
  fi
  if [ "${SRC_OK[$index]}" -ne 1 ]; then
    # Remove first: a verdict that reports this skill unavailable must not
    # leave a stale, unverified copy of it live in the session.
    rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    # Bare `[index]` on the left: an assignment subscript is an arithmetic
    # context, where `$index` is redundant (shellcheck SC2004).
    SRC_LOST_N[index]=$(( SRC_LOST_N[index] + 1 ))
    if [ -z "${SRC_LOST[$index]}" ]; then
      SRC_LOST[index]="$name"
    else
      SRC_LOST[index]="${SRC_LOST[$index]}, $name"
    fi
    continue
  fi

  src="$tmp/reg-$index/$relpath"
  # A skill root that is a SYMLINK is refused here too, on the fetched tree,
  # before anything is copied (ADR 0008, ADR 0012), and reported as absent: it
  # is no skill directory. `digest_dir` refuses one as well, but it measures the
  # COPY, and on Windows the copy is not a link: on PR #177's Windows run a link
  # to a sibling skill installed as a verified copy of it with that refusal in
  # place (measured), consistent with MSYS `cp -R` materialising a native
  # symlink as a deep copy (inferred). With core.symlinks=false the link is a
  # file, which the SKILL.md test already fails. Folded into this arm rather
  # than given its own, so the install loop's deleting arms stay the ones
  # skills-doctor's SKILL.md counts.
  if [ ! -f "$src/SKILL.md" ] || [ -L "$src" ]; then
    if [ -L "$src" ]; then
      printf 'refused symlinked skill root: %s\n' "$relpath" >>"$LOG"
    fi
    rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    absent+=("$name")
    continue
  fi
  # Collision guard. Personal ~/.claude/skills shadows the project's
  # .claude/skills (C3), so a stale personal copy would keep shadowing the
  # repo-owned skill. Remove it so repo-owned actually wins; the skip is
  # reported.
  #
  # The project dir first, then every accepted lock's own repo. In a multi-repo
  # session the project dir is the PARENT of the repos, so it has no
  # `.claude/skills` and the project-dir arm alone would be INERT — the guard
  # would silently stop existing in exactly the shape that made it reachable.
  # A repo shipping both a lock naming X and its own `.claude/skills/X/SKILL.md`
  # has made the more specific declaration about X, and overwriting that in the
  # flat personal dir is the C3 hazard this exists for.
  #
  # OPEN POLICY QUESTION, recorded rather than answered: under a union, ONE
  # repo's project-owned skill now suppresses delivery of a locked skill the
  # OTHER repos in the session asked for. Near-dead in practice — adam-agentskills
  # ships no `.claude/skills` at all — and the alternative (let a locked skill
  # overwrite a repo's own declaration) is the failure the guard was written for,
  # so the conservative arm is kept and the question is named.
  #
  # WHICH directory won is named only when it is not the project dir. That is
  # not squeamishness about the clause's length: with one lock the winner is
  # always the project dir and the sentence must stay the one it has always
  # been, while in a multi-repo session "repo-owned" no longer identifies a
  # single repo and a bare name would leave the reader unable to find the file
  # they have to move.
  owner=""
  if [ -f "$PROJECT_DIR/$PROJECT_SKILLS_DIR/$name/SKILL.md" ]; then
    owner="$PROJECT_DIR"
  elif [ "${#REPO_OWNED_DIRS[@]}" -gt 0 ]; then
    for repo_dir in "${REPO_OWNED_DIRS[@]}"; do
      if [ -f "$repo_dir/$PROJECT_SKILLS_DIR/$name/SKILL.md" ]; then owner="$repo_dir"; break; fi
    done
  fi
  # Repo-owned is asked first so its collision is still reported; only then
  # does an account plugin that ships the skill take the place of this install.
  if [ -z "$owner" ] && delivered_by_plugin "$index" "$key"; then
    owner="plugin"
  fi
  if [ -n "$owner" ]; then
    rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    if [ "$owner" = "plugin" ]; then
      # Delivered, just not by this hook: counted as available, and named in
      # a note rather than a problem, because nothing is missing.
      ok=$((ok + 1))
      via_plugin+=("$key")
    elif [ "$owner" = "$PROJECT_DIR" ]; then
      collision+=("$name")
    else
      collision+=("$name ($owner)")
    fi
    continue
  fi

  rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
  if ! cp -R "$src" "$DEST/$name" >>"$LOG" 2>&1; then
    absent+=("$name")
    continue
  fi
  got="$(digest_dir "$DEST/$name")"
  if [ "$got" = "$want" ]; then
    ok=$((ok + 1))
    # The install record's raw material: what this hook put there, which
    # (registry, bundle) it came from, and the digest it had at install — the
    # one just VERIFIED, so it is the digest of the bytes now on disk rather
    # than a second measurement of them. Read on the NEXT run to tell "this
    # hook installed it and nobody has touched it since" (safe to remove once
    # the lock stops naming it) from "somebody else's, or edited" (never).
    printf '%s\0%s\0%s\0%s\0' \
      "$name" "${SRC_URL[$index]}" "${key%%/*}" "$want" >>"$tmp/installed.nul"
    # Its source commit, in a stream of its own that only the record writer
    # reads: a short or missing one can drop refs and nothing else.
    printf '%s\0%s\0' "$name" "${SRC_COMMIT[$index]}" >>"$tmp/installed_refs.nul"
    if [ -n "$contest_won_at" ]; then WON_OK[contest_won_at]=1; fi
  else
    # Integrity FAILED: leave nothing behind. The unverified bytes must not
    # stay in ~/.claude/skills for the model to load on turn one.
    rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
    mismatch+=("$name")
  fi
done < "$tmp/skills.nul"

# The other half of the framing contract: python said how many skill rows it
# wrote; bash must have processed exactly that many complete 5-field records.
# `rows_read`, not `total`: a resolved contest's losing rows are read but not
# counted as skills, so only the raw count can be held to the declared one.
if [ "$rows_read" -ne "$NSKILLS" ]; then
  # Including whatever this run just installed: the framing is what says which
  # rows were even meant to exist, so none of it is trustworthy now.
  purge_locked_destinations
  emit "skills: DEGRADED — could not read $LOCK_LABEL (skill framing mismatch: $NSKILLS declared, $rows_read read; see $LOG)"
fi

# --- skills that have LEFT the lock ----------------------------------------
# `purge_locked_destinations` removes what the lock NAMES. Nothing removed what
# it no longer names, and nothing ran on the success path at all: a skill
# dropped from the lock — withdrawn, renamed, or retired BECAUSE it was wrong —
# stayed live in ~/.claude/skills indefinitely while the verdict read
# `skills: N/N … — OK`, and a rename left BOTH names loaded. Reproduced before
# this was written: run 1 with a two-skill lock, run 2 with a one-skill lock,
# and the dropped skill's body still sat there under `skills: 1/1 … — OK`.
#
# The obvious fix — delete whatever in $DEST the lock does not name — would be a
# far worse bug than the leak. ~/.claude/skills is the USER's directory: a
# developer populates it by hand, and the claude.ai account-sync channel writes
# into `synced/`. So removal is driven by a RECORD OF THIS HOOK'S OWN INSTALLS,
# and a directory is removed only when ALL FOUR of these hold:
#
#   * the record says this hook installed it, under that exact name;
#   * its bytes are still EXACTLY what this hook installed (digest unchanged);
#   * the lock still declares the (registry, bundle) it was installed from; and
#   * the lock no longer names it.
#
# Everything else is left alone, and the two cases a reader would otherwise have
# to guess at get named in the verdict: a skill left in place because it was
# EDITED since install — the user has taken ownership, and deleting their work
# to satisfy a lock they may not control is the worse failure — and skills left
# alone because AGENTSKILLS_BUNDLE narrowed this run away from their bundle.
#
# SCOPED PER (registry, bundle) because two repos on one machine SHARE
# ~/.claude/skills: unscoped, repo B's run reaps every skill repo A installed,
# since none of A's names appear in B's lock. KNOWN RESIDUAL, deliberately not
# resolved: two repos declaring the SAME (registry, bundle) at different pinned
# refs with different skill sets still contend, each run removing what the other
# installed. Neither lock is more authoritative than the other, so a tiebreak
# here could only be invented — the limit is stated rather than guessed at.
#
# WITHIN one session the union NARROWS that contention, and this comment used to
# say it "dissolves it outright". That was wrong, and ADR 0007 retracts the same
# sentence in its own words: `claims.nul` is the union across every ACCEPTED
# lock, so a lock that is rejected, dropped past the cap or starved of a fetch
# slot withholds its claim while a sibling declaring the identical
# (registry, bundle) still supplies it — and this planner then reaps the skills
# the withholding lock still names. No second session needed. Measured on the
# fleet's own shape, with isolating controls.
#
# WHAT MAKES THE PROPERTY TRUE TODAY IS `authority_lost` ABOVE, not the union: a
# run that cannot fully account for the session empties this stream and prunes
# nothing. Read that block before changing anything here.
#
# What survives is the CROSS-SESSION case — a union session installs the union,
# a later single-repo session reaps the names its own lock lacks, the next union
# session reinstalls them — which is the same mechanism, the same bound (the
# symmetric difference of the two name sets) and the same names as the A-then-B
# churn above.
#
# A `lock` provenance field in the install record would fix that residual too,
# and this comment used to call it what "fixing it needs". ADR 0007 now records
# the narrower rule as the better fix and says the provenance field is NOT owed
# — it reuses a principle this file already states rather than adding a
# record-schema change to its most destructive path.
# $RECORD is set above the install loop, which now reads it too — the same file,
# for the same question, asked once per direction: may this be overwritten, and
# may this be removed.
removed=()
left=()
narrowed=()
record_unreadable=0
record_unwritable=0

# The plan, computed where the JSON already is: which recorded installs are
# candidates for removal, which are carried forward untouched, and which this
# run is deliberately not deciding about. Written NUL-framed into $tmp like
# every other python->bash stream here, so no field's content can forge a
# record.
#
# DEGRADES TO PRUNING NOTHING, never to pruning everything. A missing record is
# a first run (no entries, exit 0). A record that is unreadable, is not JSON, or
# is not the shape this writes exits 3 and produces no plan at all. A truncated
# stream drops trailing records, which can only mean FEWER removals. And a
# single malformed entry is skipped rather than failing the file, for the same
# reason in miniature: an entry that cannot be validated can never be shown safe
# to delete.
#
# `-I` (isolated): see the header. As exposed as the lock reader — a `json.py`
# in the project directory would otherwise be what decides which of the user's
# directories this hook is about to `rm -rf`.
if ! RECORD_PATH="$RECORD" TMP_DIR="$tmp" python3 -I - >>"$LOG" 2>&1 <<'PLAN_PY'
import json, os, re, stat, sys

record_path = os.environ["RECORD_PATH"]
tmp_dir = os.environ["TMP_DIR"]
# Read straight from the environment, and used ONLY to compare against a
# recorded bundle name — never echoed into a verdict, never part of a path.
only_bundle = os.environ.get("AGENTSKILLS_BUNDLE") or ""

NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
DIGEST = re.compile(r"[0-9a-f]{64}")
CONTROL = re.compile(r"[\s\x00-\x1f\x7f]")


def read_records(path, width):
    """The NUL-framed records in `path`, as `width`-field tuples.

    A trailing INCOMPLETE record is dropped rather than padded — bash's
    `read -r -d ''` chain ends on a short record the same way, and reading too
    little can only prune too little.
    """
    try:
        with open(path, encoding="utf-8") as handle:
            fields = handle.read().split("\0")
    except OSError:
        return []
    if fields and fields[-1] == "":
        fields.pop()                    # the NUL terminating the final field
    return [tuple(fields[at:at + width])
            for at in range(0, len(fields) - width + 1, width)]


# What the lock names right now (post-narrowing: exactly the rows the install
# loop just processed) and which (registry, bundle) pairs it declares.
locked = {key.rsplit("/", 1)[-1]
          for key, _digest, _index, _relpath, _status
          in read_records(os.path.join(tmp_dir, "skills.nul"), 5)}
claims = set(read_records(os.path.join(tmp_dir, "claims.nul"), 2))

def open_nonblocking(path, flags):
    # As in the install-record reader: a FIFO opens at once and is refused.
    return os.open(path, flags | getattr(os, "O_NONBLOCK", 0))


try:
    with open(record_path, encoding="utf-8", opener=open_nonblocking) as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            sys.exit(3)
        record = json.load(handle)
except FileNotFoundError:
    record = {"installed": []}          # first run: nothing was ever recorded
except (OSError, ValueError):
    sys.exit(3)
if not isinstance(record, dict) or not isinstance(record.get("installed"), list):
    sys.exit(3)

plan = []
for entry in record["installed"]:
    if not isinstance(entry, dict):
        continue
    name = entry.get("name")
    registry = entry.get("registry")
    bundle = entry.get("bundle")
    digest = entry.get("digest")
    if not all(isinstance(field, str) for field in (name, registry, bundle, digest)):
        continue
    # The lock reader's charsets, applied again on the way OUT of a file that
    # sits in a directory anyone with the user's shell can write. A registry is
    # only compared and re-recorded — never fetched from here — so it needs no
    # URL shape, but it must not carry a NUL or it could forge records below.
    if not NAME.fullmatch(name) or not NAME.fullmatch(bundle):
        continue
    if not DIGEST.fullmatch(digest) or CONTROL.search(registry):
        continue
    if name in locked:
        # The lock still names it, so the install loop above already decided
        # what happens to that directory; bash records THIS run's outcome for
        # it, and a stale record of an earlier one must not outlive that.
        continue
    if only_bundle and bundle != only_bundle:
        plan.append(("narrowed", name, registry, bundle, digest))
    elif (registry, bundle) in claims:
        plan.append(("candidate", name, registry, bundle, digest))
    else:
        # Another repo's lock installed it, or this lock never declared that
        # bundle. Not ours to remove, and not ours to forget either.
        plan.append(("keep", name, registry, bundle, digest))

with open(os.path.join(tmp_dir, "plan.nul"), "w", encoding="utf-8",
          newline="") as handle:  # LF only -- see above
    for row in plan:
        for field in row:
            handle.write(field)
            handle.write("\0")
PLAN_PY
then
  record_unreadable=1
fi

if [ "$record_unreadable" -eq 0 ] && [ -f "$tmp/plan.nul" ]; then
  while IFS= read -r -d '' action \
     && IFS= read -r -d '' name \
     && IFS= read -r -d '' registry \
     && IFS= read -r -d '' bundle \
     && IFS= read -r -d '' digest; do
    if [ "$action" != "candidate" ]; then
      if [ "$action" = "narrowed" ]; then narrowed+=("$name"); fi
      printf '%s\0%s\0%s\0%s\0' "$name" "$registry" "$bundle" "$digest" >>"$tmp/keep.nul"
      continue
    fi
    # The same rule `purge_locked_destinations` follows, for the same reason: a
    # name reaching a destructive op is re-validated in bash immediately before
    # it, and a '.'/'..'/empty or non-matching one is SKIPPED, never removed —
    # its `$DEST/$name` would be the install dir or its parent. This name comes
    # out of a JSON file rather than off the wire, which is no reason to trust
    # it more.
    case "$name" in "" | . | .. ) continue ;; esac
    if ! [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then continue; fi
    # `synced/` is the claude.ai account-sync channel's own directory. Nothing
    # this hook installs is ever called that, so a record saying otherwise is
    # wrong by construction — and the account store is not ours to delete under
    # any lock.
    #
    # FOLDED, not compared: on a case-insensitive filesystem `Synced` IS that
    # directory, and this loop is a `rm -rf`. See `names_the_account_store`.
    if names_the_account_store "$name"; then continue; fi
    # Already gone — removed by hand, or by an earlier run. Nothing to remove,
    # and nothing left to keep a record of.
    if [ ! -d "$DEST/$name" ]; then continue; fi
    got="$(digest_dir "$DEST/$name")"
    # `-n "$digest"` is not redundant with the equality: `digest_dir` prints
    # NOTHING when it fails, so two empty strings would compare EQUAL and delete
    # a directory nothing was ever measured against.
    if [ -n "$digest" ] && [ "$got" = "$digest" ]; then
      rm -rf "${DEST:?}/$name" >>"$LOG" 2>&1
      removed+=("$name")
      continue
    fi
    # EDITED since this hook installed it (or unmeasurable, which gets the same
    # answer): the user owns it now, so it stays and is NAMED instead. The
    # record keeps the ORIGINAL install digest on purpose — re-recording the
    # edited one would make the next run's comparison succeed and delete the
    # user's work one run later, and the notice would fall silent after one run
    # while the withdrawn skill stayed loaded.
    left+=("$name")
    printf '%s\0%s\0%s\0%s\0' "$name" "$registry" "$bundle" "$digest" >>"$tmp/keep.nul"
  done < "$tmp/plan.nul"
fi

# Rewritten from what is true NOW: this run's verified installs plus the entries
# carried forward untouched. Keyed by NAME, because the install dir is FLAT — a
# name is one directory with one owner, the same rule that makes two lock rows
# sharing a destination an error — and this run's install wins the key, since it
# is what just wrote those bytes.
#
# Each entry also records `ref`: for this run's installs, the commit its source
# resolved to (installed_refs.nul); for a carried-forward entry, the previous
# record's ref for that same name AND digest; otherwise null. `sources` lists
# the distinct (registry, ref) pairs behind non-null refs. Refs are
# informational, so any failure reading them drops refs and nothing else.
#
# Staged in $DEST and moved into place with os.replace: a crashed or half-written
# run leaves the PREVIOUS record intact rather than a truncated one, and the
# write can never follow a symlink left at that path. Carries no timestamp —
# two runs installing the same thing must produce a byte-identical file — and
# when the existing record is a regular file with exactly those bytes it is
# left untouched, so its mtime and inode do not move on an unchanged run.
#
# It is rewritten even when the record could not be READ, which is what makes
# that state self-healing in one run. The cost is that entries from before the
# corruption are forgotten, so a skill that left the lock during that window is
# left alone forever rather than removed — the safe direction of the same rule:
# what this hook cannot show it installed, it does not delete.
if ! RECORD_PATH="$RECORD" TMP_DIR="$tmp" python3 -I - >>"$LOG" 2>&1 <<'RECORD_PY'
import json, os, re, stat, tempfile

record_path = os.environ["RECORD_PATH"]
tmp_dir = os.environ["TMP_DIR"]
COMMIT = re.compile(r"[0-9a-f]{40}")
PREVIOUS_LIMIT = 1024 * 1024


def read_records(path, width):
    """As in the planner above — two processes, so no module to share it."""
    try:
        with open(path, encoding="utf-8") as handle:
            fields = handle.read().split("\0")
    except OSError:
        return []
    if fields and fields[-1] == "":
        fields.pop()
    return [tuple(fields[at:at + width])
            for at in range(0, len(fields) - width + 1, width)]


def read_regular(path, limit):
    """`path`'s bytes if it is a regular file of at most `limit` bytes, else None.

    lstat first, so a FIFO is never opened and a symlink never followed; the
    non-blocking open and the fstat after it cover a swap between the two.
    """
    try:
        info = os.lstat(path)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            return None
        flags = (os.O_RDONLY | getattr(os, "O_NONBLOCK", 0)
                 | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0))
        with os.fdopen(os.open(path, flags), "rb") as handle:
            if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
                return None
            data = handle.read(limit + 1)
    except OSError:
        return None
    return data if len(data) <= limit else None


# This run's source commit per installed name, from complete NUL-terminated
# (name, ref) pairs only: an unterminated trailing field is dropped.
try:
    with open(os.path.join(tmp_dir, "installed_refs.nul"), encoding="utf-8") as handle:
        fields = handle.read().split("\0")[:-1]
    refs = {fields[at]: fields[at + 1] for at in range(0, len(fields) - 1, 2)
            if COMMIT.fullmatch(fields[at + 1])}
except Exception:
    refs = {}

# The previous record's refs, keyed by (name, digest), for carried-forward
# entries. Any failure here means no carry-over, never a failed write.
carried = {}
try:
    previous = read_regular(record_path, PREVIOUS_LIMIT)
    if previous is not None:
        for entry in json.loads(previous)["installed"]:
            if not isinstance(entry, dict):
                continue
            name, digest, ref = entry.get("name"), entry.get("digest"), entry.get("ref")
            if (isinstance(name, str) and isinstance(digest, str)
                    and isinstance(ref, str) and COMMIT.fullmatch(ref)):
                carried[(name, digest)] = ref
except Exception:
    carried = {}

entries = {}
# Carried-forward first, this run's installs second, so a name claimed by both
# resolves to the run that actually wrote the directory.
for name, registry, bundle, digest in read_records(
        os.path.join(tmp_dir, "keep.nul"), 4):
    entries[name] = {"name": name, "registry": registry, "bundle": bundle,
                     "digest": digest, "ref": carried.get((name, digest))}
for name, registry, bundle, digest in read_records(
        os.path.join(tmp_dir, "installed.nul"), 4):
    entries[name] = {"name": name, "registry": registry, "bundle": bundle,
                     "digest": digest, "ref": refs.get(name)}

installed = [entries[name] for name in sorted(entries)]
sources = sorted({(entry["registry"], entry["ref"])
                  for entry in installed if entry["ref"] is not None})
payload = {"version": 1, "installed": installed,
           "sources": [{"registry": registry, "ref": ref}
                       for registry, ref in sources]}
# LF only: the install record is a JSON artifact a human reads and another
# run parses. Its bytes should not depend on which platform wrote it.
data = (json.dumps(payload, indent=2) + "\n").encode("utf-8")

# Unchanged: leave the existing file alone rather than replace it with a copy.
if read_regular(record_path, len(data)) == data:
    raise SystemExit(0)

directory = os.path.dirname(record_path) or "."
staged_fd, staged = tempfile.mkstemp(
    dir=directory, prefix=".skills-bootstrap-installed.", suffix=".tmp")
try:
    with os.fdopen(staged_fd, "wb") as handle:
        handle.write(data)
    os.replace(staged, record_path)
except BaseException:
    try:
        os.unlink(staged)
    except OSError:
        pass
    raise
RECORD_PY
then
  record_unwritable=1
fi

# --- verdict ---------------------------------------------------------------
# Every source is named, including one that could not be fetched: the reader
# needs to know which registries this lock draws on, and the problem list right
# after says which of them broke.
FROM=()
problems=()
index=0
while [ "$index" -lt "${#SRC_NAME[@]}" ]; do
  FROM+=("${SRC_NAME[$index]}@${SRC_SHORT[$index]}")
  if [ "${SRC_OK[$index]}" -ne 1 ]; then
    if [ "${SRC_LOST_N[$index]}" -gt 0 ]; then
      problems+=("could not fetch ${SRC_NAME[$index]}@${SRC_SHORT[$index]} (${SRC_LOST_N[$index]} $(plural "${SRC_LOST_N[$index]}" skill skills) unavailable: ${SRC_LOST[$index]}; see $LOG)")
    else
      # Unreachable, but this session wanted nothing from it — AGENTSKILLS_BUNDLE
      # narrowed the lock past its bundles. Still reported (a pinned registry
      # nobody can reach is worth knowing) but not counted as a loss, and never
      # rendered as the nonsense "0 skills unavailable: ".
      problems+=("could not fetch ${SRC_NAME[$index]}@${SRC_SHORT[$index]} (no locked skill needed it; see $LOG)")
    fi
  fi
  index=$((index + 1))
done

if [ "${#mismatch[@]}" -gt 0 ]; then
  problems+=("${#mismatch[@]} digest $(plural "${#mismatch[@]}" mismatch mismatches) ($(join_names "${mismatch[@]}"))")
fi
if [ "${#collision[@]}" -gt 0 ]; then
  problems+=("${#collision[@]} $(plural "${#collision[@]}" collision collisions) skipped, repo-owned wins ($(join_names "${collision[@]}"))")
fi
if [ "${#duplicate[@]}" -gt 0 ]; then
  problems+=("${#duplicate[@]} lock rows share a destination name, none installed ($(join_names "${duplicate[@]}"))")
fi
# The cross-lock conflict, reported by DESTINATION and by the locks that
# disagree — not merely by the skill. "alpha was not installed" sends a reader
# looking at one lock; "these two locks name different bytes for alpha" is the
# thing they can act on, and with fourteen repos attached it is the only way to
# find them.
if [ "${#CONFLICT_NAME[@]}" -gt 0 ]; then
  conflict_pairs=()
  at=0
  while [ "$at" -lt "${#CONFLICT_NAME[@]}" ]; do
    conflict_pairs+=("${CONFLICT_NAME[$at]} (${CONFLICT_LOCKS[$at]})")
    at=$((at + 1))
  done
  problems+=("${#CONFLICT_NAME[@]} destination $(plural "${#CONFLICT_NAME[@]}" name names) claimed at different digests by different locks, none installed ($(join_names "${conflict_pairs[@]}"))")
fi
# A lock that contributed NOTHING is the failure this file argues against, so it
# is named with its reason rather than left to be inferred from a count. The
# other locks in the session still installed: one bad lock among fourteen
# attached repos must not deny delivery to the other thirteen.
if [ "${#REJ_LOCK[@]}" -gt 0 ]; then
  rejected_pairs=()
  at=0
  while [ "$at" -lt "${#REJ_LOCK[@]}" ]; do
    rejected_pairs+=("${REJ_LOCK[$at]}: ${REJ_WHY[$at]}")
    at=$((at + 1))
  done
  problems+=("${#REJ_LOCK[@]} discovered $(plural "${#REJ_LOCK[@]}" lock locks) rejected, contributing nothing ($(join_names "${rejected_pairs[@]}"))")
fi
# Both caps are NAMED rather than silent, for the reason every cap here is: a
# truncation nobody is told about looks exactly like a registry that had nothing
# to give.
if [ "${#DROPPED_LOCKS[@]}" -gt 0 ]; then
  problems+=("${#DROPPED_LOCKS[@]} discovered $(plural "${#DROPPED_LOCKS[@]}" lock locks) past the $MAX_LOCKS-lock cap $(plural "${#DROPPED_LOCKS[@]}" was were) not read ($(join_names "${DROPPED_LOCKS[@]}"))")
fi
# A child that HAD a lock and was refused by the discovery trust rules. It
# degrades for the ordinary reason: a repo in this session declared skills and
# got none, which is the state this file exists to make knowable rather than
# leave to be inferred from a count. Rendered far above, where the no-lock
# verdict also needs it.
if [ -n "$SKIPPED_CLAUSE" ]; then
  problems+=("$SKIPPED_CLAUSE")
fi
if [ "${#DROPPED_ROW[@]}" -gt 0 ]; then
  problems+=("${#DROPPED_ROW[@]} $(plural "${#DROPPED_ROW[@]}" skill skills) dropped, this run had already reached its registry-fetch cap ($(join_names "${DROPPED_ROW[@]}"))")
fi
if [ "${#absent[@]}" -gt 0 ]; then
  problems+=("${#absent[@]} not installed ($(join_names "${absent[@]}"))")
fi
# A locked skill this run did NOT deliver, because delivering it would have meant
# destroying a directory of the user's. It degrades the verdict for the ordinary
# reason — the lock names it and it is not installed — and says which way the
# conflict was resolved, since the fix (move or delete your copy, or drop the
# row from the lock) is the reader's to choose, not this hook's.
if [ "${#shadowed[@]}" -gt 0 ]; then
  problems+=("${#shadowed[@]} shadowed — refusing to overwrite a directory this hook did not install, or that was edited since ($(join_names "${shadowed[@]}"))")
fi
# A skill still LIVE that the lock no longer names is exactly the condition this
# file exists to make knowable — "content that should not be there is, and
# nothing says so" — so it DEGRADES the verdict rather than riding along as a
# footnote. A removal does not: once it has happened the installed set matches
# the lock, which is the clean state, and the note below is the record of the
# action that got there.
if [ "${#left[@]}" -gt 0 ]; then
  problems+=("${#left[@]} $(plural "${#left[@]}" skill skills) no longer in the lock left in place, edited since install ($(join_names "${left[@]}"))")
fi
# Reported for the same reason an unreachable registry nobody needed is: this
# run could not tell whether stale skills are live, and staying quiet about that
# is the bug the section above was written to end.
if [ "$record_unreadable" -eq 1 ]; then
  problems+=("could not read the install record $RECORD, so no stale skill could be removed this run (see $LOG)")
fi
if [ "$record_unwritable" -eq 1 ]; then
  problems+=("could not write the install record $RECORD, so a later run cannot remove what this one installed (see $LOG)")
fi
# The same shape as the unreadable-record clause above, one level up: this run
# could not enumerate the project's children, so it does not know which repos
# were in the session and has claimed authority over nothing. Everything it did
# find still installed; nothing was removed.
if [ -n "$scan_incomplete" ]; then
  problems+=("could not fully enumerate $PROJECT_DIR ($scan_incomplete), so some repo's lock may have been missed and no stale skill could be removed this run")
fi
# The same shape again, one cause along: this run READ the session but could not
# account for all of it, so it pruned nothing. Suppressed when the clause above
# already fired — both are the identical statement about the identical decision,
# and saying it twice reads as two separate failures.
#
# What is NOT said here is which skill was spared: nothing was removed, so there
# is no action to report. The clause names why the run declined, which is the
# part the reader can fix.
# A PROJECT THAT DID NOT LOOK AT ITS CHILDREN CANNOT ACCOUNT FOR THE SESSION.
# Its own clause rather than a share of the one above, because nothing failed
# here: discovery is "own lock if the project has one, else every child
# repository`s", so taking the own-lock branch means the children were never
# enumerated — and none of the `authority_lost` conditions can fire either,
# since all four are about things the walk FOUND. That combination used to reap
# every skill the child repos had installed under a clean `— OK`.
#
# Says what it did NOT read, and does not pretend the scan broke: an operator
# told "could not fully enumerate" would go looking for a permissions problem
# that is not there.
if [ "$unread_child_locks" -gt 0 ]; then
  problems+=("$PROJECT_DIR has its own skills.lock, so the $unread_child_locks child $(plural "$unread_child_locks" repository repositories) carrying one $(plural "$unread_child_locks" was were) not read and no stale skill was removed this run")
fi
if [ -n "$authority_lost" ] && [ -z "$scan_incomplete" ] && [ "$unread_child_locks" -eq 0 ]; then
  problems+=("$authority_lost, so this run could not tell which skills the session still wants and no stale skill was removed")
fi

# Notes, not problems: something this run DID, or deliberately did not do, on a
# run that is otherwise exactly as healthy as its counts say. They are appended
# after the OK/DEGRADED word, and only when non-empty, so the ordinary all-clear
# case — nothing removed, nothing narrowed — still ends at `— OK` with nothing
# extra to read.
# The note a resolved contest earns -- only for a winner that actually
# installed and verified. One that failed its own digest is a mismatch, and is
# reported as one, not as an install.
RESOLVED=()
at=0
while [ "$at" -lt "${#WON_NAME[@]}" ]; do
  if [ "${WON_OK[$at]}" -ne 1 ]; then
    at=$((at + 1))
    continue
  fi
  newer=()
  behind=()
  i=0
  while [ "$i" -lt "${#PIN_SUBJECT[@]}" ]; do
    if [ "${PIN_SUBJECT[$i]#*/}" = "${WON_NAME[$at]}" ]; then
      pin_dir="${PIN_LOCK[$i]%/*}"
      pin_repo="$(clamp "${pin_dir##*/}")"
      if [ "${PIN_SUBJECT[$i]%%/*}" = "${WON_INDEX[$at]}" ]; then
        newer+=("$pin_repo")
      else
        behind+=("$pin_repo")
      fi
    fi
    i=$((i + 1))
  done
  if [ "${#newer[@]}" -gt 0 ] && [ "${#behind[@]}" -gt 0 ]; then
    RESOLVED+=("${WON_NAME[$at]} from $(join_names "${newer[@]}") over $(join_names "${behind[@]}")")
  else
    RESOLVED+=("${WON_NAME[$at]}")
  fi
  at=$((at + 1))
done

notes=()
if [ "${#removed[@]}" -gt 0 ]; then
  notes+=("removed ${#removed[@]} $(plural "${#removed[@]}" skill skills) no longer in the lock ($(join_names "${removed[@]}"))")
fi
if [ "${#RESOLVED[@]}" -gt 0 ]; then
  notes+=("installed the newer pin of ${#RESOLVED[@]} $(plural "${#RESOLVED[@]}" skill skills) where one lock is behind another on the same registry ($(join_names "${RESOLVED[@]}"))")
fi
if [ "${#narrowed[@]}" -gt 0 ]; then
  notes+=("AGENTSKILLS_BUNDLE narrowed this run to one bundle, leaving ${#narrowed[@]} other-bundle $(plural "${#narrowed[@]}" skill skills) alone ($(join_names "${narrowed[@]}"))")
fi
if [ "${#via_plugin[@]}" -gt 0 ]; then
  notes+=("left ${#via_plugin[@]} $(plural "${#via_plugin[@]}" skill skills) to the account's synced plugins, whose copies already load and are not digest-checked against the lock ($(join_names "${via_plugin[@]}"))")
fi
suffix=""
if [ "${#notes[@]}" -gt 0 ]; then
  for note in "${notes[@]}"; do suffix="$suffix; $note"; done
fi

# Who contributed. `23/23 from <registry>` out of a multi-repo session says
# nothing about WHICH of the attached repos asked for those 23, and a union whose
# inputs are invisible is one nobody can audit. Repo directory BASENAMES, because
# the full lock paths are already in every problem clause that needs them and a
# fourteen-path list in the headline is a sentence nobody finishes.
#
# EMPTY with one lock, deliberately: the single-lock verdict is byte-for-byte the
# one this hook has always emitted, and the ordinary case must not acquire noise
# to describe a shape it is not in.
ACROSS=""
if [ "${#ACCEPTED[@]}" -gt 1 ]; then
  lock_names=()
  for accepted_lock in "${ACCEPTED[@]}"; do
    accepted_dir="${accepted_lock%/*}"
    lock_names+=("${accepted_dir##*/}")
  done
  ACROSS=" across ${#ACCEPTED[@]} locks ($(join_names "${lock_names[@]}"))"
fi

echo "installed=$ok/$total sources=$(join_names "${FROM[@]}") locks=${#ACCEPTED[@]} dest=$DEST" >>"$LOG"

if [ "${#problems[@]}" -eq 0 ]; then
  emit "skills: $ok/$total from $(join_names "${FROM[@]}")$ACROSS — OK$suffix" success
fi
emit "skills: $ok/$total from $(join_names "${FROM[@]}")$ACROSS — DEGRADED: $(join_names "${problems[@]}")$suffix"
