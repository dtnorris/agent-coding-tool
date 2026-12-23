# H03 external Vibe launcher prototype

Status: **prototype, not qualified for real inference or ACT dispatch**.

This directory is an external, explicit-opt-in launcher experiment. It does not
modify `lib/agent_coding_tool/launcher.rb`, select a worker, change Codex's
default, or dispatch ACT work. The proposed feature branch is
`feature/h03-vibe-launcher-prototype`; this patch does not create or switch to
that branch.

## Scope and safety boundary

The launcher defaults to preflight only. Its execute path:

- Requires strict `vibe-launcher-authorization/v1` JSON and exact expanded argv
  equality with the operator's separate approval.
- Requires an operator-named `H03_*_API_KEY`, independent-limit evidence, and
  physical no-shell probe evidence. Fake-test declarations are not real evidence.
- Copies only stage-zero regular tracked files into a fresh disposable workspace.
  It refuses dirty or mismatched source state, symlinks, submodules, hidden index
  flags, `.git`, `.vibe`, `.agents`, `AGENTS.md`, the `.env` family, and common
  credential/secret filenames.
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
  copy gate therefore refuses project instruction and configuration families.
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
- `test/prototype_test.rb`: standalone Minitest suite with generated fake Git and
  Vibe executables. It makes no Mistral request and needs no credential.
- `README.md`: this operator and validation guide.

Run the focused tests from the repository root:

```sh
ruby -Ilib:test -- examples/vibe_launcher/test/prototype_test.rb
```

The tests cover preflight without inference, exact argv/environment, redaction,
success, approval mismatch, missing credential, auth failure with exactly one
attempt, timeout, interrupt, missing/malformed exports, config drift, warnings,
subagents, bad final output, capture truncation, dirty source, index drift,
symlinks, project context, and unknown authorization fields.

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
and artifact SHA-256 records.

The authorization object requires exactly these top-level fields:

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

## Patch application and validation

The companion files are:

- `h03-vibe-launcher-prototype.patch`
- `h03-vibe-launcher-apply.json`

The JSON follows ACT's `agent-coding-tool-apply/v1` contract and binds baseline
`a237362f2549664fdc19981773ad052e006c141b`, remote
`git@github.com:dtnorris/agent-coding-tool.git`, the exact three paths, the
patch SHA-256, and these ordered validations:

1. Standalone `ruby_test` for `examples/vibe_launcher/test/prototype_test.rb`.
2. `bundle exec rake test:all`.
3. `git diff --check`.

Validation executes repository code with operator privileges and is not a
sandbox. Review the actual source, Git state, patch, and validation scope first.

### Separated direct-Git workflow

Use this workflow when application and testing must remain separate. Stop unless
the current branch is the separately authorized feature branch, the actual HEAD
and remote have been reviewed, the worktree has no proposal-path changes, and
the three destinations are absent. Baseline drift or unrelated dirty state needs
separate review; do not clean, stash, reset, or discard it.

Verify the downloaded patch hash against `patch.sha256` in the companion JSON.
Block 1 performs inspection and application only:

```bash
cd /Users/davidnorris/code
cd agent-coding-tool
git status --short
git branch --show-current
git rev-parse HEAD
git remote get-url origin
git diff -- examples/vibe_launcher
shasum -a 256 ~/Downloads/h03-vibe-launcher-prototype.patch
git apply --check ~/Downloads/h03-vibe-launcher-prototype.patch
git apply ~/Downloads/h03-vibe-launcher-prototype.patch
```

Block 2 performs post-application tests and inspection only. Run it separately
after Block 1 succeeds:

```bash
cd /Users/davidnorris/code
cd agent-coding-tool
git status --short
ruby -Ilib:test -- examples/vibe_launcher/test/prototype_test.rb
bundle exec rake test:all
git diff --check
git diff -- examples/vibe_launcher
git status --short
```

Stop on any mismatch or failure. Do not commit or push automatically. The
suggested local commit message, if separately authorized after validation, is
`Add external H03 Vibe launcher prototype`.

### ACT handoff alternative

Save both companion files in the same directory, then choose this route instead
of the direct-Git blocks:

```sh
act apply ~/Downloads/h03-vibe-launcher-apply.json
```

ACT supplies independent application, validation, and optional local-commit
prompts. It does not create or switch branches, push, open a PR, launch a worker,
or update lifecycle state. Declining validation leaves an applied, unvalidated
proposal. Reinvocation against an already applied patch refuses ordinary
applicability checks. See the repository's
[apply-handoff documentation](../../README.md#apply-a-worker-handoff) for the
complete consent and state-preservation contract.

## Verification status at production time

Observed: the three destination paths were absent in the inspected MacBook
checkout; ACT's apply parser and Rake tasks were inspected; the pinned Vibe CLI
documentation confirms repeatable tool flags.

Not run during artifact production: Ruby syntax/tests, Minitest, `git apply
--check`, patch reconstruction by Git, real Vibe preflight, physical no-shell or
outside-directory probes, real inference, and ACT application. The MacBook's
actual HEAD and clean/dirty state were not verified because the restricted
shell had no Git. These are operator validation gates, not completed claims.
