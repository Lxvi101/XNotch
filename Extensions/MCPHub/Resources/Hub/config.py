import ctypes
import json
import os
import tempfile
from pathlib import Path

ROOT = Path.home() / "Library/Application Support/XNotch/mcp"


def save(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data.encode())
        tmp.flush()
        os.fsync(tmp.fileno())
    os.replace(tmp.name, path)


class Keychain:
    def __init__(self):
        self.lib = ctypes.CDLL(str(Path(__file__).with_name("native.dylib")))

    def put(self, account, launch):
        data = json.dumps(launch).encode()
        if len(data) >= 1048576 or self.lib.store_launch(account.encode(), data):
            raise RuntimeError("Could not save server settings in Keychain")

    def get(self, account):
        buf = ctypes.create_string_buffer(1048576)
        if self.lib.load_launch(account.encode(), buf, len(buf)):
            raise RuntimeError("Could not read server settings from Keychain")
        return json.loads(buf.value)
