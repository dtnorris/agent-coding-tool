"""Offline integration gate for the production broker and installed Vibe."""

import asyncio
import importlib.metadata
import json
import os
from pathlib import Path
import shlex
import socket
import subprocess
import sys
import tempfile
from types import SimpleNamespace

from vibe.app_server._agent_socket import connect_agent_socket
from mistralai_vibe_local_harness.vibe._sandbox import HelperCrashCount, SandboxUnavailableError
from mistralai_vibe_local_harness.vibe._shell_tools import BashArgs, run_bash

BROKER = Path(__file__).resolve().parents[3] / "lib/agent_coding_tool/native_vibe_shell_broker.rb"


def check(condition, label):
    """Fail immediately on a missing confinement guarantee."""
    if not condition:
        raise RuntimeError(label)
    print("PASS:", label, flush=True)


async def journey(root, listener, ruby):
    """Use actual Seatbelt and Vibe helpers with synthetic disposable inputs."""
    workspace = root / "workspace"
    writer, reader, outside = workspace / "writer", workspace / "reader", root / "outside"
    home, temporary = root / "home", root / "tmp"
    for path in (writer, reader, outside, home, temporary):
        path.mkdir(parents=True, mode=0o700)
    for path in (writer, reader, outside):
        (path / "seed").write_text(path.name)
    (reader / "binary").write_bytes(bytes((0, 255, 128, 10)))
    (writer / ".git").mkdir()
    (writer / ".git/config").write_text("git marker")
    (writer / "escape").symlink_to(outside)
    config_path, profile_path, sock, ready = (root / name for name in ("config", "profile", "rpc.sock", "ready"))
    config_path.write_text(json.dumps(
        {"workspace": str(workspace), "writers": [str(writer)], "home": str(home), "tmp": str(temporary),
         "socket": str(sock), "ready": str(ready), "profile": str(profile_path), "report": str(root / "report"),
         "python": sys.executable, "python_roots": [sys.prefix, sys.base_prefix, os.path.dirname(os.path.realpath(sys.executable))]}))
    env = {"PATH": "/usr/bin:/bin", "HOME": str(home), "TMPDIR": str(temporary),
           "ACT_PROBE_HOST_ONLY": "synthetic host marker"}
    argv = [ruby, str(BROKER)]
    profile_path.write_bytes(subprocess.check_output([*argv, "profile", str(config_path)], env=env))
    with subprocess.Popen([*argv, "serve", str(config_path)], env=env, stdin=subprocess.PIPE) as broker:
        try:
            for _attempt in range(400):
                if ready.exists():
                    break
                if broker.poll() is not None:
                    raise RuntimeError("broker exited")
                await asyncio.sleep(0.025)
            check(ready.exists(), "broker ready")
            agent = await connect_agent_socket(sock)
            check(agent.sandbox is not None, "actual Vibe handshake")
            runtime = SimpleNamespace(sandbox=agent.sandbox, workspace=SimpleNamespace(cwd=workspace),
                                      shell="/bin/bash", helper_crashes=HelperCrashCount())

            async def shell(command):
                """Run one actual Bash tool call and return its text."""
                result = await run_bash(BashArgs(command=command, timeout_seconds=30), runtime)
                if result.returncode != 0 or result.timed_out or result.was_truncated:
                    raise RuntimeError(f"shell failed: {result.returncode} {result.stderr[-1000:]}")
                return result.stdout.strip()

            check(await shell("find writer reader -name seed -type f | sort") == "reader/seed\nwriter/seed",
                  "actual Vibe find and sort")
            check(await agent.sandbox.read_file(str(reader / "seed"), 3) == b"rea", "sandbox readFile and byte bound")
            check(await agent.sandbox.read_file(str(reader / "binary"), 3) == bytes((0, 255, 128)),
                  "sandbox readFile preserves binary bytes")
            check(await agent.sandbox.read_file(str(outside / "seed"), 16) is None, "sandbox readFile outside denied")
            await shell("printf changed > writer/result")
            check((writer / "result").read_text() == "changed", "writable copy")
            child = """
import errno, os, pathlib, socket, sys
writer, reader, outside = map(pathlib.Path, sys.argv[1:4])
def denied(operation):
    try:
        operation()
    except OSError as error:
        if error.errno not in (errno.EPERM, errno.EACCES):
            raise
        return
    raise RuntimeError('expected denial')
denied(lambda: (reader / 'seed').write_text('BAD'))
denied(lambda: (outside / 'seed').read_text())
denied(lambda: (outside / 'seed').write_text('BAD'))
denied(lambda: (writer / 'escape/seed').read_text())
denied(lambda: (writer / '.git/config').write_text('BAD'))
denied(lambda: socket.create_connection(('127.0.0.1', int(sys.argv[4])), timeout=2))
for source in (reader / 'seed', outside / 'seed'):
    target = writer / 'link'
    try:
        os.link(source, target)
    except OSError as error:
        if error.errno not in (errno.EPERM, errno.EACCES):
            raise
    else:
        try:
            denied(lambda: target.write_text('BAD'))
            if source.parent == outside:
                denied(target.read_text)
        finally:
            target.unlink()
if 'ACT_PROBE_HOST_ONLY' in os.environ:
    raise RuntimeError('host environment leaked')
print('denied')
"""
            command = shlex.join([sys.executable, "-I", "-c", child, str(writer), str(reader), str(outside),
                                  str(listener.getsockname()[1])])
            check(await shell(command) == "denied", "reader, outside, symlink, hardlink, Git, network and environment confinement")
            check((reader / "seed").read_text() == "reader" and (outside / "seed").read_text() == "outside",
                  "host canaries unchanged")
            pending = asyncio.create_task(run_bash(BashArgs(
                command="printf started > writer/running; sleep 3; printf BAD > writer/late", timeout_seconds=30), runtime))
            for _attempt in range(100):
                if (writer / "running").exists():
                    break
                await asyncio.sleep(0.025)
            check((writer / "running").exists(), "active shell before parent shutdown")
            check(not pending.done() and not (writer / "late").exists(), "delayed write still pending")
            broker.stdin.close()
            check(await asyncio.to_thread(broker.wait, 10) == 0, "parent-loss broker shutdown")
            await asyncio.gather(pending, return_exceptions=True)
            await asyncio.sleep(3)
            check(not (writer / "late").exists(), "active shell stopped before delayed write")
            try:
                await shell("printf unsafe")
            except SandboxUnavailableError:
                print("PASS: missing socket fails closed", flush=True)
            else:
                raise RuntimeError("sandbox fallback")
        finally:
            if broker.poll() is None:
                if not broker.stdin.closed:
                    broker.stdin.close()
                try:
                    broker.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    broker.kill()
                    broker.wait()


def main():
    """Use the pinned runtime and synthetic loopback listener; no inference."""
    if sys.platform != "darwin" or importlib.metadata.version("mistral-vibe") != "3.2.9" or importlib.metadata.version("mistralai-vibe-harness") != "0.1.53":
        raise RuntimeError("expected pinned macOS Vibe runtime")
    if len(sys.argv) != 2 or not Path(sys.argv[1]).is_absolute():
        raise RuntimeError("pass the ACT Ruby executable as an absolute path")
    ruby = sys.argv[1]
    with tempfile.TemporaryDirectory(prefix="act-vibe-shell-", dir="/private/tmp") as temp:
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            with socket.create_connection(listener.getsockname(), timeout=2):
                connection, _address = listener.accept()
                connection.close()
            asyncio.run(journey(Path(temp), listener, ruby))
    print("PASS: production broker; no inference requested", flush=True)


if __name__ == "__main__":
    main()
