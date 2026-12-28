"""A private, synthetic Bifrost socket, so CLI tests never reach the real app or Calendar."""
import json
import os
from pathlib import Path
import socket
import struct
import tempfile
import threading


def success(result):
    return {"version": 1, "ok": True, "result": result}


def failure(code, message):
    return {"version": 1, "ok": False, "error": {"code": code, "message": message}}


def read_exact(connection, length):
    data = b""
    while len(data) < length:
        part = connection.recv(length - len(data))
        if not part:
            raise EOFError("Incomplete test bridge request")
        data += part
    return data


class FakeBridge:
    """Answer each request with `reply(request)`. Run the CLI with `environment` to use it."""

    def __init__(self, reply):
        self.reply = reply
        self.requests = []
        self.errors = []

    def __enter__(self):
        self.directory = tempfile.TemporaryDirectory(prefix="bifrost-cli-", dir="/tmp")
        home = self.directory.name
        runtime = Path(home) / ".bifrost" / "run"
        runtime.mkdir(parents=True, mode=0o700)
        self.path = str(runtime / "bridge.sock")
        self.listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.listener.bind(self.path)
        os.chmod(self.path, 0o600)
        self.listener.listen(16)
        self.environment = dict(os.environ, HOME=home, CFFIXED_USER_HOME=home)
        self.worker = threading.Thread(target=self.serve, daemon=True)
        self.worker.start()
        return self

    def serve(self):
        try:
            while True:
                connection, _ = self.listener.accept()
                with connection:
                    header = connection.recv(4)
                    if not header:  # Explicit shutdown connection, after the CLI exits.
                        return
                    header += read_exact(connection, 4 - len(header))
                    request = json.loads(read_exact(connection, struct.unpack("!I", header)[0]))
                    self.requests.append(request)
                    payload = json.dumps(self.reply(request)).encode()
                    connection.sendall(struct.pack("!I", len(payload)) + payload)
        except Exception as error:
            self.errors.append(error)

    def __exit__(self, kind, value, traceback):
        with self.directory, self.listener:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as shutdown:
                shutdown.connect(self.path)
            self.worker.join(timeout=5)
            assert not self.worker.is_alive(), "Test bridge did not stop"
            assert not self.errors, (self.errors, self.requests)
