#!/usr/bin/env bash
# Run the actual Vibe/Seatbelt journey once, outside Ruby acceptance and coverage.
set -euo pipefail
cd "$(dirname "$0")/.."
vibe_python="${ACT_CI_VIBE_PYTHON:-$HOME/.local/share/uv/tools/mistral-vibe/bin/python}"
if [[ "$vibe_python" != /* || ! -x "$vibe_python" ]]; then
  echo "Vibe confinement: install the pinned Vibe runtime on this agent or set ACT_CI_VIBE_PYTHON to its absolute interpreter path" >&2
  exit 1
fi
# Cover the hidden CLI option before the separate Python protocol journey.
vibe_cli="$(dirname "$vibe_python")/vibe"
env -i PATH=/usr/bin:/bin "$vibe_cli" --agent-socket /dev/null --version
act_ruby="$(env -i PATH="$PATH" ruby --disable-gems -rrbconfig -e 'print RbConfig.ruby')"
env -i PATH=/usr/bin:/bin "$vibe_python" -I -B \
  examples/vibe_launcher/test/native_shell_confinement.py "$act_ruby"
