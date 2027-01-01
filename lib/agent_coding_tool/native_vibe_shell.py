"""Host-owned Vibe protocol-v2 broker; only Seatbelt children execute requests."""

import asyncio
import base64
import json
import math
import os
import pwd
from pathlib import Path
import signal
import stat
import sys

SANDBOX = "/usr/bin/sandbox-exec"
# Vibe's socket protocol bounds replies. Do not truncate structured replies.
MAX_REQUEST = 64 * 1024 * 1024
MAX_REPLY = 64 * 1024 * 1024
READ_FILE = """
import base64, os, stat, sys
try:
    fd = os.open(sys.argv[1], os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, 'rb') as source:
        if stat.S_ISREG(os.fstat(source.fileno()).st_mode):
            print(base64.b64encode(source.read(int(sys.argv[2]))).decode('ascii'))
        else:
            print('null')
except (FileNotFoundError, PermissionError, NotADirectoryError):
    print('null')
"""


def profile(config):
    """Return a deny-default macOS policy for the approved copy and toolchain."""
    def rule(operations, path, kind="subpath"):
        """Serialize one path rule without interpolating policy syntax."""
        return f"({operations} ({kind} {json.dumps(str(path))}))"

    rules = [
        "(version 1)", "(deny default)", "(allow file-read-metadata)",
        "(allow sysctl-read)", "(allow process-fork)", "(allow process-exec)",
        "(allow process-info* (target self))", "(allow signal (target self))",
        '(allow file-read-data (literal "/"))',
        '(allow file-read* file-write-data (literal "/dev/null"))',
        '(allow file-read* (literal "/dev/random") (literal "/dev/urandom"))',
    ]
    runtime = {Path(path) for path in (
        "/System/Library", "/usr/lib", "/usr/share", "/private/var/db/dyld",
        "/bin", "/usr/bin", "/usr/sbin", "/opt/homebrew/bin",
        "/opt/homebrew/sbin", "/opt/homebrew/Cellar", "/opt/homebrew/opt",
        "/opt/homebrew/lib", "/opt/homebrew/share", "/opt/homebrew/Frameworks",
        sys.prefix, sys.base_prefix, str(Path(sys.executable).resolve().parent),
    )}
    for path in sorted(runtime, key=str):
        if path.is_dir():
            for location in sorted({path, path.resolve()}, key=str):
                if location in (Path("/"), Path(pwd.getpwuid(os.getuid()).pw_dir), Path("/Users"),
                                Path("/private/tmp"), Path("/opt"), Path("/opt/homebrew")):
                    raise ValueError("unsafe runtime root")
                rules.append(rule("allow file-read* file-map-executable", location))
    for path in (config["workspace"], config["home"], config["tmp"]):
        rules.append(rule("allow file-read*", path))
    for path in [*config["writers"], config["home"], config["tmp"]]:
        rules.append(rule("allow file-write*", path))
    rules.extend([
        r'(deny file-read* file-write* (regex #".*/[.]git(/|$)"))',
        "(deny network*)",
    ])
    return "\n".join(rules) + "\n"


class Broker:
    """Serve the Vibe socket with a separate credential-free child environment."""

    def __init__(self, config):
        """Bind the prepared profile, workspace and private transport paths."""
        self.config = config
        self.workspace = Path(config["workspace"])
        self.env = {
            "HOME": config["home"], "ZDOTDIR": config["home"],
            "TMPDIR": config["tmp"], "LANG": "C", "LC_ALL": "C",
            "PATH": "/usr/bin:/bin:/usr/sbin:/opt/homebrew/bin:/opt/homebrew/sbin",
            "SHELL": "/bin/bash",
        }
        self.tasks = set()
        self.initialized = False
        self.executions = 0
        self.shutdown_failed = False

    def cwd(self, value):
        """Allow the helper's root cwd or a canonical directory in the copy."""
        path = Path(value)
        if not path.is_absolute():
            raise ValueError("relative sandbox cwd")
        path = path.resolve(strict=True)
        if not path.is_dir() or not (path == Path("/") or path.is_relative_to(self.workspace)):
            raise ValueError("sandbox cwd outside workspace")
        return path

    async def run(self, argv, cwd, timeout):
        """Spawn only Seatbelt, bounding reply bytes and cleaning its process group."""
        self.executions += 1
        child = await asyncio.create_subprocess_exec(
            SANDBOX, "-f", self.config["profile"], *argv,
            cwd=self.cwd(cwd), env=self.env, stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            start_new_session=True,
        )

        async def drain(stream):
            """Drain bounded transport bytes; reject rather than truncate JSON."""
            data = bytearray()
            while chunk := await stream.read(65536):
                data.extend(chunk)
                if len(data) > MAX_REPLY:
                    raise ValueError("sandbox reply exceeds transport bound")
            return bytes(data)

        tasks = [asyncio.create_task(drain(child.stdout)),
                 asyncio.create_task(drain(child.stderr)),
                 asyncio.create_task(child.wait())]
        try:
            out, err, _status = await asyncio.wait_for(asyncio.gather(*tasks), timeout)
        finally:
            # Also kills ordinary background descendants after normal exit.
            # Vibe's shell helper supervises its own separately grouped shell.
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            try:
                await asyncio.wait_for(child.wait(), 5)
            except asyncio.TimeoutError:
                self.shutdown_failed = True
                raise RuntimeError("sandbox child did not stop")
        if len(out) + len(err) > MAX_REPLY:
            raise ValueError("sandbox reply exceeds transport bound")
        return {"exitCode": child.returncode,
                "stdout": out.decode("utf-8", errors="replace"),
                "stderr": err.decode("utf-8", errors="replace")}

    async def dispatch(self, method, params):
        """Translate only the three protocol-v2 sandbox operations."""
        if method == "agent/initialize":
            if params != {"protocolVersion": 2, "vibeVersion": "3.2.9"}:
                raise ValueError("unsupported sandbox handshake")
            if self.initialized:
                raise ValueError("duplicate sandbox handshake")
            self.initialized = True
            return {"protocolVersion": 2, "workspace": str(self.workspace),
                    "python": sys.executable, "tools": []}
        if not self.initialized:
            raise ValueError("sandbox handshake required")
        if method == "sandbox/execute":
            if set(params) != {"command", "cwd", "timeout"} or not isinstance(params["command"], str):
                raise ValueError("invalid sandbox execute request")
            timeout = params["timeout"]
            if timeout is not None and (isinstance(timeout, bool) or not isinstance(timeout, (int, float))
                                        or not math.isfinite(timeout) or timeout <= 0):
                raise ValueError("invalid sandbox timeout")
            return await self.run(["/bin/sh", "-c", params["command"]], params["cwd"], timeout)
        if method == "sandbox/readFile":
            if set(params) != {"path", "maxBytes"} or type(params["maxBytes"]) is not int or not isinstance(params["path"], str):
                raise ValueError("invalid sandbox read request")
            maximum = params["maxBytes"]
            if not 0 <= maximum <= MAX_REPLY // 2:
                raise ValueError("sandbox read exceeds transport bound")
            # Never open a model-selected path in the host process.
            path = Path(params["path"])
            if not path.is_absolute():
                raise ValueError("relative sandbox read path")
            result = await self.run(
                [sys.executable, "-I", "-S", "-c", READ_FILE, str(path), str(maximum)], "/", None)
            if result["exitCode"] != 0:
                raise ValueError("sandbox read failed")
            content = result["stdout"].strip()
            if content != "null":
                base64.b64decode(content, validate=True)
            return {"contentBase64": None if content == "null" else content}
        raise ValueError("unsupported sandbox method")

    async def handle(self, reader, writer):
        """Process one request; protocol/launch errors never trigger host execution."""
        task = asyncio.current_task()
        self.tasks.add(task)
        request = {}
        try:
            try:
                request = json.loads(await reader.readline())
                if request["jsonrpc"] != "2.0" or type(request["params"]) is not dict:
                    raise ValueError("invalid sandbox request")
                result = await self.dispatch(request["method"], request["params"])
                reply = {"result": result}
            except asyncio.TimeoutError:
                reply = {"error": {"code": -32001, "message": "sandbox command timed out"}}
            except (ValueError, TypeError, KeyError, OSError):
                # No model-provided command text or private environment in error logs.
                reply = {"error": {"code": -32000, "message": "sandbox request failed"}}
            reply.update(jsonrpc="2.0", id=request.get("id") if isinstance(request, dict) else None)
            wire = (json.dumps(reply) + "\n").encode()
            if len(wire) > MAX_REPLY:
                wire = (json.dumps({"jsonrpc": "2.0", "id": reply["id"],
                                    "error": {"code": -32000, "message": "sandbox reply exceeds transport bound"}}
                                   ) + "\n").encode()
            writer.write(wire)
            await writer.drain()
        finally:
            self.tasks.discard(task)
            writer.close()
            await writer.wait_closed()

    async def serve(self):
        """Advertise readiness only after a physically sandboxed smoke command."""
        result = await self.run(["/bin/sh", "-c", "printf ready"], str(self.workspace), 10)
        if result["exitCode"] != 0 or result["stdout"] != "ready":
            raise RuntimeError("Seatbelt startup probe failed")
        stop = asyncio.Event()
        loop = asyncio.get_running_loop()
        for number in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(number, stop.set)
        loop.add_reader(sys.stdin.fileno(), stop.set)
        server = await asyncio.start_unix_server(
            self.handle, path=self.config["socket"], limit=MAX_REQUEST)
        os.chmod(self.config["socket"], 0o600)
        Path(self.config["ready"]).touch(mode=0o600, exist_ok=False)
        async with server:
            await stop.wait()
        tasks = tuple(self.tasks)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        with Path(self.config["report"]).open("x") as report:
            json.dump({"initialized": self.initialized, "executions": self.executions,
                       "shutdown_failed": self.shutdown_failed}, report)
        if self.shutdown_failed:
            raise RuntimeError("sandbox command cleanup failed")


def main():
    """Generate a profile or serve the bound host configuration; no inference."""
    if sys.platform != "darwin":
        raise RuntimeError("native Vibe shell requires macOS Seatbelt")
    os.umask(0o077)
    mode, filename = sys.argv[1:]
    config = json.loads(Path(filename).read_text())
    if mode == "profile":
        sys.stdout.write(profile(config))
    elif mode == "serve":
        if Path(config["profile"]).read_text() != profile(config):
            raise RuntimeError("sandbox profile drift")
        asyncio.run(Broker(config).serve())
    else:
        raise ValueError("unknown broker operation")


if __name__ == "__main__":
    main()
