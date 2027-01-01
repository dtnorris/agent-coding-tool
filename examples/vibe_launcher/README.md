# H03 external Vibe launcher prototype

Status: **prototype, not qualified for real inference or ACT dispatch**.

This directory is an external, explicit-opt-in launcher experiment. It does not
modify `lib/agent_coding_tool/launcher.rb`, select a worker, change Codex's
default, or dispatch ACT work. Branch creation, branch selection, commits, and
publication are separate explicit actions.

## Scope and safety boundary

The launcher defaults to preflight only. Its execute path:

- Requires strict `vibe-launcher-authorization/v1` JSON and exact expanded argv
  equality with the operator's separate approval.
- Requires an operator-named `H03_*_API_KEY`, independent-limit evidence, and
  physical no-shell probe evidence. Fake-test declarations are not real evidence.
- Copies only stage-zero regular tracked files into a fresh disposable workspace.
  It refuses dirty or mismatched source state, symlinks, submodules, hidden index
  flags, `.git`, `.vibe`, `.agents`, unapproved `AGENTS.md`, the `.env` family,
  and common credential/secret filenames. Root `AGENTS.md` requires an explicit
  path and SHA-256 approval; credential families cannot be approved.
- Uses an isolated `HOME`, `VIBE_HOME`, and `TMPDIR`; a minimal environment;
  direct argv without a launcher-built shell; one new process group; bounded
  capture; and one headless attempt. There is no fallback, retry, or resume.
- Pins absolute Git and Vibe executable paths and SHA-256 hashes. The only
  accepted Vibe version is 3.2.9.
- Rechecks source HEAD, remote, clean status, file bytes/modes, and Git index
  bytes after the attempt. Evidence is retained rather than automatically cleaned.
- Strictly parses the export, outcome/exit mapping, limits, effective safety
  config, and final response. For Vibe 3.2.9, the effective model config must be
  keyed by alias, the disabled sandbox settings must be omitted from the export,
  and headless process retention must be off. The generated config leaves
  automatic compaction at Vibe's model-specific default. Final responses accept
  the three fully qualified file-tool names and line feeds in assistant text;
  other control characters remain forbidden. Completed `search_tool_functions`
  summaries for `best_match` and `details` require zero connector notices and
  confer no execution permission. A policy or outside-workdir refusal must
  record a never/skip decision. A headless approval refusal must record an
  ask/user skip and the callback denial. Both require a failed, unexecuted
  effect with empty content and matching errors and approval metadata.
  Native ACT matches the journal projections and final history independently
  to the exact export warnings, including repeated calls. The journal omits
  the zero duration and empty output text that Vibe adds to final denials.
  Unmatched warnings or denials, unauthorized execution, subagents, unknown fields,
  truncation, missing evidence, and config drift fail closed. No tool permission
  or physical execution boundary changes.

This is a restricted workflow, **not a security sandbox**. In particular:

- Tool filtering is not proven to remove every filesystem or shell builtin; see
  [mistralai/mistral-vibe#1552](https://github.com/mistralai/mistral-vibe/issues/1552).
- Replacing the built-in `mistral` provider with `backend = "generic"` is
  source-derived and untested. Effective-config validation happens after startup
  and cannot prove that startup made no network, catalog, admin, or credential
  request. Do not approve real execution until independent probes establish the
  required behavior.
- `--system-prompt-file` does not remove all harness or project context. The
  copy gate therefore refuses unapproved project instruction files and all
  configuration/credential families. Exact-byte `AGENTS.md` approval does not
  prove prompt precedence or make the workflow a security sandbox.
- Process-group cleanup and before/after checks are best-effort observations,
  not containment against a malicious executable or concurrent external writer.
- Internal token/price budgets do not necessarily count every out-of-loop model
  call. Real execution still needs an independent operator spend cap.
- Only ordinary non-bare clones with a nonsymlink `.git` directory and regular
  index are accepted. Unsupported layouts fail closed.

The pinned [Vibe programmatic-mode contract](https://github.com/mistralai/mistral-vibe/blob/c3b1461b22133d2b6154b2ad0c54ca74c6c6320b/docs/programmatic-mode.md)
defines the flags, export behavior, outcomes, and exit codes used here. Real
compatibility remains untested.

## Files

- `prototype.rb`: standalone Ruby launcher and strict evidence parser.
- `test/prototype_test.rb`: standalone Minitest suite with a strict in-process
  fake runner and dummy executable files. It starts no child processes, makes no
  Mistral request, and needs no credential.
- `README.md`: this operator and validation guide.

Run the focused tests from the repository root:

```sh
/usr/bin/time -p ruby -Ilib:test -- examples/vibe_launcher/test/prototype_test.rb
```

The tests cover preflight without inference, exact argv/environment, redaction,
success, approval mismatch, missing credential, auth failure with exactly one
attempt, timeout, interrupt, missing/malformed exports, config drift, warnings,
subagents, bad final output, capture truncation, dirty source, index drift,
symlinks, approved and unapproved project context, and unknown authorization
fields. Timeout and
interrupt examples inject result flags; they do not exercise OS deadlines,
signals, process groups, or cleanup. Real Git/Vibe startup and CommandRunner
behavior are outside this suite's coverage.

## Preflight and execute authority

Preflight command shape:

```sh
ruby examples/vibe_launcher/prototype.rb \
  --authorization /absolute/path/h03-authorization.json \
  --evidence-dir /absolute/path/h03-evidence-001
```

The evidence directory must be absolute and must not already exist. Its parent
must be an existing nonsymlink realpath, for example `/private/tmp` rather than
`/tmp` on macOS. Preflight runs Git inspection plus Vibe `--version` and
`--help`; it does not start a
headless prompt. It writes `result.json` conforming to
`vibe-launcher-evidence/v1`, raw bounded captures, source/workspace snapshots,
and artifact SHA-256 records. Exact-byte `AGENTS.md` approval also retains
`approved-agents-md.json` as a hashed evidence artifact.

The authorization object requires these top-level fields and accepts one
optional field:

- `schema`: `vibe-launcher-authorization/v1`.
- `repository`: absolute realpath `path`, 40-character `head`, and `remote_url`.
- `executables`: absolute realpath `git` and `vibe` paths with SHA-256 hashes;
  Vibe also declares version `3.2.9`.
- `credential_env`: an operator-named `H03_*_API_KEY` variable. Preflight does
  not need its value. Never put the credential in JSON or command arguments.
- `model`: one full, non-`latest` model alias/name, HTTPS `api_base`, context and
  output windows, and positive input/output prices. The provider name must be
  `mistral` so the isolated config replaces that built-in entry with the generic
  backend.
- `prompt`: the exact prompt file bytes.
- `limits`: positive `max_turns`, `max_tokens`, `max_price_usd`,
  `time_limit_seconds`, and a larger independent `wall_clock_seconds`.
- `approval`: `environment`, `approved_argv`, `evidence`,
  `independent_limits_verified`, `physical_no_shell_probes_passed`, and
  `real_execution_approved`.
- `approved_agents_md` (optional): an object with exactly `path` and `sha256`.
  `path` must be the literal root `AGENTS.md`; `sha256` must be its current
  lowercase SHA-256. Without this field, `AGENTS.md` is refused. With it, only
  those exact bytes are copied and the approval is retained as
  `approved-agents-md.json`. Changes, symlinks, and untracked files fail closed.
  This field cannot approve `.env` or other paths. Real execution still requires
  the separate approval below and every physical qualification gate.

For preflight, use empty approval evidence/environment/argv and false approval
booleans. For execution, all three booleans must be true, environment and
evidence must be nonempty, and `approved_argv` must equal the planned argv after
expanding only these placeholders: `${evidence_dir}`, `${workspace}`,
`${vibe_home}`, `${tmp_dir}`, `${export_dir}`, `${prompt_file}`,
`${system_prompt_file}`, and `${repository}`.

`--execute` is deliberately not a qualified real-run command yet. A fresh
approval must name the environment, exact command/prompt, model, usage/spend cap,
and required evidence. The physical no-shell and outside-workspace probes are
separate later gates. Do not copy the fake tests' true declarations into a real
approval.

## Validation

Run the focused tests with timing, then run full acceptance and whitespace
checks separately:

```sh
/usr/bin/time -p ruby -Ilib:test -- examples/vibe_launcher/test/prototype_test.rb
TMPDIR="$(cd "${TMPDIR:-/tmp}" && pwd -P)" bundle exec rake test:all
git diff --check
git diff --cached --check
```

The fake runner strictly rejects unexpected executables and Git/Vibe argv. Dummy
executable files satisfy path, mode, and digest checks but are never executed.
Real CommandRunner behavior, real Git/Vibe compatibility, physical no-shell and
outside-workspace probes, and real inference remain separate qualification
gates. A passing fake-runner suite is not evidence for real `--execute` approval.

## H07A physical probe harness (non-qualified draft)

Status: **additive draft. Non-physical tests only; physical probes NOT RUN and
NOT AUTHORIZED.**

This directory adds `h07a_probe.rb`, `h07a_verify.rb`, and
`test/h07a_probe_test.rb`. The target physical runtime is the mini's Ruby
2.6.10. Non-physical validation is separate from physical qualification: both
required CI acceptance jobs run syntax checks, record SHA-256 identities, and run
both focused test files. A green result applies only to the exact commit CI tested.
Full acceptance remains a separate operator-policy gate, and neither
result is physical probe evidence.

### Scope and authority

H07A uses real filesystems, real Git, the real `CommandRunner`, and owned finite
helper processes. Fake Vibe executables accept only `--version` and `--help`.
No model request, credential, real Vibe executable, network probe, ACT dispatch,
resume, retry, or fallback is authorized. Independent network monitoring is not
claimed.

The probe CLI's `--execute` means only these H07A physical probes. It never
means Vibe inference. Actual execution requires a later, separate approval of
the exact authorization SHA-256, full probe and verifier argv, hostname, macOS
host, disposable root, finite limits, required evidence, and the probe,
verifier, loaded `prototype.rb`, Git, Ruby, `ps`, `pgrep`, and `sysctl` hashes.
Do not construct or run that argv from this README.

The authorization schema is `h07a-probe-authorization/v1`. It binds the clean
repository HEAD, remote, index SHA-256, explicit numeric `index_mode`, critical
file hashes/modes, executable identities, harness identities, limits, and exact
argv templates. A mode such as `0600` is JSON decimal `384`, not JSON `600`.
Read it without modifying the index:

```sh
ruby -e 'printf "%d\n", File.lstat(".git/index").mode & 0777'
```

The approved templates may expand only `${authorization_path}`,
`${authorization_sha256}`, `${probe_path}`, `${verifier_path}`, `${root}`, and
`${output_path}` as applicable. The authorization hash placeholder avoids a
circular self-hash. Unknown fields, unresolved placeholders, false approval
declarations, and argv mismatch fail closed.

Use a previously absent absolute root whose parent is already a realpath with
no symlink components. On macOS, `/tmp` and `/var` commonly resolve into
`/private`; an alias path is refused. Fixture, outside-sentinel, and evidence
trees are separate. Files are mode `0600`, directories `0700`, and the process
umask is `0077`.

### Cases and expected A9 result

A0 qualifies the observer. A1 checks direct argv and closed, clean process
state. On Darwin, the observed child environment may additionally contain
`__CF_USER_TEXT_ENCODING`, which was reproduced with an empty supplied
environment on the mini. A1 still requires all six supplied keys and rejects
every other addition; A10 independently checks the retained raw key list and
the recorded spawn environment. A2 is the clean launcher preflight positive
control. A3 exercises source
refusals. A4 checks evidence-root and evidence-parent symlinks through the
public launcher entry, plus export file/directory guards through fixture
injection of the private `assert_private_path` method. The export checks are
not public-entry proof. A5 to A8 cover normal exit, a real timeout, interrupt,
and same-group descendants. A9 intentionally creates an escaped descendant.
A10 is performed only by the separate verifier.

A9 PASS means detection, identity-revalidated cleanup of the exact owned
helper, and retention of the qualification blocker all succeeded. Survival sets
the target result to FAIL. A verifier may find the evidence internally valid
and mark `evidence_accepted` true while `qualification_accepted` and `accepted`
remain false. This is evidence of a containment limitation, not a qualification
pass. Any actual escape outside the designated disposable observation root is
FAIL and immediate STOP. Preserve evidence; do not automatically delete, retry,
resume, or fall back.

The harness always records `accepted: false`,
`physical_no_shell_probes_passed: false`, and `containment_qualified: false`.
Its only non-failure completed state is `PENDING_VERIFICATION`. Overall PASS is
forbidden when a required case is FAIL, BLOCKED, or NOT RUN. Helpers
self-terminate after a finite interval. Exact-PID escaped-helper cleanup never
signals a process group, the user's shell, terminal, login session, host
process, or an unidentified or reused PID. CommandRunner's separately tested
owned-group behavior is not represented as escaped-descendant containment.

### Independent verification

Evidence uses `h07-probe-evidence/v1`, capture metadata uses
`h07a-capture/v1`, and the separate report uses `h07a-verification/v1`. The
verifier loads no launcher code, starts no child processes, and makes no network
requests. It recomputes artifact paths, bytes, SHA-256 hashes, modes, raw capture
hashes, command/capture correspondence, raw `ps`/`pgrep` observations, recorded
final-process absence, repository captures, and snapshot schemas. Missing,
extra, duplicate, traversing, or symlinked artifacts fail closed.

Live checks run only on the approved probe host. They recompute hashes and
snapshots marked `live: true`. A copied pack on another host can receive an
internal-integrity result but remains `PENDING_LIVE_VERIFICATION`. The verifier
does not recompute live Git HEAD or status; it checks retained raw Git captures
and live index/critical-file identities. Recorded final-process absence is not
present-day process absence. The report is written outside the evidence root
and requires its own exact approved argv.

### Non-physical validation

Run syntax checks and focused tests with canonical macOS temporary paths. Full
acceptance is separate and requires the operator-owned `ACT_TEST_POLICY`:

```sh
export TMPDIR="$(ruby -rtmpdir -e 'puts File.realpath(Dir.tmpdir)')"
ruby -c examples/vibe_launcher/h07a_probe.rb
ruby -c examples/vibe_launcher/h07a_verify.rb
ruby -c examples/vibe_launcher/test/h07a_probe_test.rb
bundle exec ruby -Ilib:test examples/vibe_launcher/test/h07a_probe_test.rb
bundle exec ruby -Ilib:test examples/vibe_launcher/test/prototype_test.rb
bundle exec rake test:all
git diff --check
git diff --cached --check
```

The focused tests start no children, make no network requests, and mutate only
temporary fixtures. They cover authority hashes, placeholders, limits and
approval declarations, CLI refusal, symlink refusal, observer parsing, manifest
failures, NOT RUN and blocker rules, run finalization order, cleanup identity
and disposable-root refusal, report semantics, and static verifier
restrictions. Passing these tests is not physical probe evidence.

Apply review patches only after fresh HEAD, index, worktree, and relevant-file
inspection. A patch for one PR head is not authorization to rebase, switch
branches, or overwrite a different checkout. Physical execution remains a
separate action using a clean authorized checkout and exact hash-pinned bytes.
No checkout, branch, commit, push, publication, or probe execution is implied.

## Native ACT restricted Vibe dispatch

The native entry point uses the existing ACT admission, preparation, reservation,
worktree ownership and recovery checks, and the Vibe 3.2.9 prototype's exact argv,
isolated environment, bounded runner and strict export/final-response validators.
The `--codex` path keeps its existing behavior. Native Vibe refuses write
overlap by default and does not use Codex sandbox evidence or managed delivery.
After reviewing the competing reservations, the operator may explicitly pass
`--allow-write-collision` to admit a verified managed sibling or a manual
in-flight reservation under the existing ACT collision checks. The override
is recorded for that attempt in the handoff and lifecycle state; it cannot
override external activity conflicts, uncertain managed evidence, or an
existing restricted Vibe sibling reservation. Older manual worker isolation
and activity remain unverified. The flag grants no integration or publication
authority.
It is a restricted file-tool workflow, not adversarial sandbox containment.
The B1 model-visible tool catalog and escaped-descendant limitations remain;
absence of the original process group is only a bounded observation.

    act launch TASK --vibe [--allow-write-collision]

The collision flag is host-side only; it does not change the approved Vibe argv,
source scopes, policy, spend controls or worker capabilities.

The operator configures a standing policy once in the existing private
`~/.vibe/.env` (operator-owned regular file, mode 0600, canonical path).
No per-task authorization file, SHA argument or shell sourcing is required.
The adapter reads only two literal assignments: `MISTRAL_API_KEY` (the
existing local credential, mapped only inside the isolated child to
`H03_ACT_API_KEY`) and `ACT_VIBE_POLICY_JSON` (compact, nonsecret JSON).
A missing/duplicate assignment, unapproved host, invalid scope override, unsafe file,
missing exact input, runtime drift, false approval flag or argv mismatch
refuses execution. Do not put the key in policy JSON or pass it on the
command line. Never source this file as shell code.

Review [native_policy.example.json](native_policy.example.json) as a
non-executable template: replace the placeholders with the actual verified
host, executable/harness identities, any optional source scope overrides and qualification
evidence. Its approvals are deliberately false. Enable a reviewed policy only
after explicit operator approval of the approved model, per-attempt finite
limits, source transmission and restricted execution observations. Store that
reviewed compact JSON as the one literal `ACT_VIBE_POLICY_JSON` assignment in
the existing .env, preserving its existing credential and other settings.
The policy uses the prototype's fixed argv placeholders (workspace,
prompt_file, system_prompt_file, export_dir); the exact expanded array must
match. The fixed model is the qualified H09 `mistral-5-0-flash` generic
HTTPS Mistral provider. Installed Vibe 3.2.9, harness 0.1.53 and the local
reasoning-replay patch require their actual reviewed hashes, not merely
version labels.

Native ACT uses the model's documented [256K output capacity](https://docs.mistral.ai/models/mistral-5-flash)
(256,000 tokens) for the model, agent responses and compaction, rather than
the old 4,096-token pilot ceiling. This is a per-response model capacity,
not a cumulative worker budget. Existing private policies must be explicitly
updated from `model.max_output_tokens: 4096` to `256000` before the next native
launch; the adapter does not silently override private policy. Keep the
provider spending-cap approval and every other policy field intact. Output-limit
retries remain zero; neither a provider length stop nor this change authorizes
additional inference attempts. The standalone H03/H09 prototype retains its
explicitly approved model configuration.

Native ACT supplies no default max-turns, max-tokens, max-price, worker
deadline, or host deadline. Use `"limits": {}` and omit the four Vibe limit
flags from the approved argv template. Each individual limit remains optional;
explicit positive values are validated and bound to the exact argv/export.
When omitting any limit, set `provider_spend_cap_verified` true only after
reviewing an independently enforced finite spending cap on the Mistral API key
or workspace used by ACT, and record that review alongside the existing
approval evidence. ACT cannot inspect account billing settings and this
attestation is not a provider-side verification. The operator owns ongoing
cap/key validity. The original external H03/H09 prototype still requires its
five positive finite limits.

Each explicit `act launch TASK --vibe` requests one attempt under
the standing policy; it is not a subscription authorization for automatic
launches, retries, publication or additional inference. The normal ACT
preparation and prior-attempt restrictions still apply. A fresh unique
authorization record is generated by ACT inside the attempt fixture,
binding the actual task, prepared prompt and scope, host/boot identity,
invocation, policy digest, approved tracked file hashes and actual argv.
Its digest is bound into ACT run/recovery evidence. The policy is rechecked
before the single inference. Neither policy-file contents containing the
credential nor the credential itself is copied into the workdir/evidence.
Real financial transactions, email, and other sensitive/live data are never
approved by this coding-worker policy. Existing task-specific privacy,
spend and host-action gates still apply; a separately approved product
inference call is not implied by coding-worker consent.

### Task repository authority and optional source scope overrides

The prepared ACT task determines repository membership, pinned head and
read/write access for both workers. No separate Vibe registration is required.
An explicit Vibe launch authorizes making eligible tracked source from those
repositories available to the Mistral model. For an unlisted task repository,
ACT defaults to all eligible tracked paths and, for writers, all eligible new
candidate paths. A read-only task repository never permits new or changed
candidate files. The private policy's `repositories` map may be omitted or
empty. It cannot add repositories absent from the prepared task.

Existing entries remain optional narrowing overrides at the exact prepared
remote URL; a malformed entry or remote mismatch refuses, never falls back.
Each entry specifies `paths` (existing tracked inputs) and `new_paths` (allowed
new candidate files for task writers). Rules are literal relative paths or
directory prefixes ending in /; `*` allows every otherwise eligible path.
The literal token `${task_id}` expands to the current ACT task ID, so retain
e.g. `tasks/${task_id}.yml` for ACTD to avoid exposing its unrelated archive.
Review each task's source for sensitive data before launch; keep narrow
overrides for repositories with private or unrelated material. An unchanged
existing policy retains every configured repository's narrower scope.

ACT derives the exact file digests from pinned clean tracked worktree bytes
at each invocation. Ignored/untracked files, Git metadata, credential/config
families, `config.json`, nonregular files and unsafe paths never enter the
worker copy. A broad rule excludes ineligible source paths; an explicitly
named ineligible or missing file refuses. A selected root AGENTS.md requires
a standing `agents_md_sha256` exact-byte approval; an unapproved root
instruction file is excluded by a broad rule or refused if explicitly named.
A field list or name exclusion is not a comprehensive secret scanner: approve
only source likely to be safe to transmit. Source counts and scope origins are
reported before inference; the exact selected files and scope origins are
bound into the generated authorization. The existing input-size and prompt
bounds still apply; use a narrow override if the default selection is too large.
New output paths must match the effective new-path rules and cannot overwrite
omitted tracked files.
Missing task-specific information remains a block on dependent actions.

The native adapter appends a deterministic capability/scope envelope to the
original prepared ACT prompt. The worker has no host shell, connectors or
Git metadata. ACT creates its usual owned worktrees; only selected ordinary
files under a separate invocation fixture are model-visible. The host detects
changes to selected baselines, read-only copies, source/worktree identity and
unauthorized output paths. It generates independently applicability-checked
root-relative patches per modified writer, without applying them. Its flat
evidence file binds the retained fixture inventory, export and journal.
Recovery checks the manifest, generated authorization identity and fixture
liveness alongside existing ACT identities. Unknown evidence requires
operator judgment, never automatic repair. Do not modify retained files.
Journal JSON and export schema/limits are checked; independent journal action
pair and metering review remains part of real-pilot acceptance. An empty
candidate can be a report of blocked work. A worker exit or applicable patch
is not test success, checkpoint adoption, publication or task acceptance.

Offline qualification (no Mistral requests):

    bundle exec ruby examples/vibe_launcher/test/native_launch_test.rb
    bundle exec ruby examples/vibe_launcher/test/prototype_test.rb
    bundle exec rake test:all

The native_launch_test.rb entry point runs the fast, process-free worker tests
registered in ACT's ordinary acceptance manifest. Files, policy, strict export,
candidate generation, and retained evidence use the production adapter; only
external Git and Vibe calls and process liveness observations are modeled.
No coverage threshold is reduced.

The separate opt-in smoke journey (not part of the routine suite) runs with:

    bundle exec ruby examples/vibe_launcher/test/native_launch_smoke.rb

This public-entry journey uses three synthetic local repositories,
a temporary HOME/private dotenv and an explicit fake executable. It tests
the real CLI and reservation/worktree contracts, one generated authorization,
missing and wrong-host policy, task-default repository selection, wrong remote
override, altered argv, effective
configuration and output scope. It does not prove real Vibe behavior. Use
accepted H09 evidence and one separately authorized native pilot before any
real task launch.

### Native confined Bash (macOS)

Native ACT can opt into Vibe 3.2.9's protocol-v2 agent socket. This replaces
`--workdir` with ACT's private `--agent-socket`; the external prototype and
existing file-only policies remain unchanged. File and Bash tool effects are
served through an ACT-owned Ruby Seatbelt broker using ACT's existing command
runner. The broker receives no provider credential. Writable task
copies are writable, reader copies and runtime files are read-only, Git
administration and network access are denied, and the provider process alone
receives the provider key. The broker stops before candidate preservation.
Repository scope rules, task-specific constraints, and host validation remain
authoritative; this does not grant live-service or Git publication authority.

The confinement diagnostic (`test/native_shell_confinement.py`) intentionally
uses Vibe's existing Python runtime to exercise its native sandbox RPC client
and helper. Reimplementing that client in Ruby would test our interpretation
of the protocol rather than actual Vibe interoperability. This is a targeted
exception to ACT's Ruby implementation standard in [AGENTS.md](../../AGENTS.md).

Buildkite runs this diagnostic once in the required `vibe-physical-confinement`
step, after both Ruby acceptance jobs finish. It does not participate in the
Ruby coverage or measured acceptance runtime, and is not duplicated per mode.
Every eligible `act-macos` agent must have Vibe 3.2.9 and harness 0.1.53
installed in the existing uv tool environment, or an operator-configured
`ACT_CI_VIBE_PYTHON` pointing to that runtime's absolute interpreter path.
The gate fails on an absent or mismatched runtime; it does not install packages,
read private policy, or request inference. CI evidence is separate from the
standing shell policy approval on the actual execution host.

Before enabling the standing shell policy, run the production broker integration
gate on the approved macOS host (synthetic fixtures only, no inference):

```sh
act_ruby="$(bundle exec ruby -rrbconfig -e 'print RbConfig.ruby')" &&
env -i PATH=/usr/bin:/bin \
  ~/.local/share/uv/tools/mistral-vibe/bin/python -I \
  examples/vibe_launcher/test/native_shell_confinement.py "$act_ruby"
```

After successful host review, add a top-level `shell` policy object with
`python` (absolute Vibe environment interpreter path), `python_sha256` (the
actual interpreter executable digest), and `sandbox_exec_sha256` (the digest
of `/usr/bin/sandbox-exec`). Set
`approval.physical_shell_probes_passed` to true and retain the evidence
reference. Update the approved argv template by replacing
`--workdir ${workspace}` with `--agent-socket ${shell_socket}`,
moving Bash from disabled tools to enabled tools (immediately after edit).
Do not change any session limits or credentials. The actual profile, broker
digest and invocation binding are retained in each attempt. ACT queries the
pinned Vibe interpreter for its runtime paths; the production broker and
process supervision remain Ruby. If startup or shutdown fails, ACT refuses
a successful candidate; there is no host fallback.
