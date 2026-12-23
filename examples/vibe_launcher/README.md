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
  accepted Vibe version is 3.2.7.
- Rechecks source HEAD, remote, clean status, file bytes/modes, and Git index
  bytes after the attempt. Evidence is retained rather than automatically cleaned.
- Strictly parses the export, outcome/exit mapping, limits, effective safety
  config, and final response. Warnings, subagents, unknown fields, truncation,
  missing evidence, and config drift fail closed.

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

The evidence directory must be absolute and must not already exist. Preflight
runs Git inspection plus Vibe `--version` and `--help`; it does not start a
headless prompt. It writes `result.json` conforming to
`vibe-launcher-evidence/v1`, raw bounded captures, source/workspace snapshots,
and artifact SHA-256 records. Exact-byte `AGENTS.md` approval also retains
`approved-agents-md.json` as a hashed evidence artifact.

The authorization object requires these top-level fields and accepts one
optional field:

- `schema`: `vibe-launcher-authorization/v1`.
- `repository`: absolute realpath `path`, 40-character `head`, and `remote_url`.
- `executables`: absolute realpath `git` and `vibe` paths with SHA-256 hashes;
  Vibe also declares version `3.2.7`.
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
