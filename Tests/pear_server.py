"""A stand-in for Pear Desktop's API Server plugin. Prints its port."""
import base64, hashlib, json, struct, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

song = {"title": "One", "artist": "Artist", "album": None, "isPaused": False,
        "elapsedSeconds": 10, "songDuration": 200, "imageSrc": None}
titles = ["One", "Two", "Three"]
sockets = []


def push(message):
    data = json.dumps(message).encode()
    for socket in sockets:
        socket.write(b"\x81" + (bytes([len(data)]) if len(data) < 126 else b"\x7e" + struct.pack(">H", len(data))) + data)
        socket.flush()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def answer(self, status, body=None):
        data = json.dumps(body).encode() if body is not None else b""
        self.send_response(status)
        if status != 204:
            self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def next(self):
        song["title"] = titles[titles.index(song["title"]) + 1]
        song["elapsedSeconds"] = 0
        push({"type": "VIDEO_CHANGED", "song": song, "position": 0})

    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/skip":
            self.next()
            return self.answer(200, {})
        if url.path == "/api/v1/ws":
            # Like the real server, only the query counts here.
            if parse_qs(url.query).get("token") != ["secret"]:
                return self.answer(401)
            key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
            self.send_response(101)
            self.send_header("Upgrade", "websocket")
            self.send_header("Connection", "Upgrade")
            self.send_header("Sec-WebSocket-Accept", base64.b64encode(hashlib.sha1(key.encode()).digest()).decode())
            self.end_headers()
            sockets.append(self.wfile)
            push({"type": "PLAYER_INFO", "song": song, "isPlaying": True, "position": 10})
            while self.rfile.read(1):
                pass
            return
        if self.headers.get("Authorization") != "Bearer secret":
            return self.answer(401)
        self.answer(200, song)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if self.path == "/auth/XNotch":
            return self.answer(200, {"accessToken": "secret"})
        if self.headers.get("Authorization") != "Bearer secret":
            return self.answer(401)
        if self.path == "/api/v1/toggle-play":
            song["isPaused"] = not song["isPaused"]
        elif self.path == "/api/v1/next":
            self.next()
        elif self.path == "/api/v1/seek-to":
            song["elapsedSeconds"] = json.loads(body)["seconds"]
        self.answer(204)


server = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
