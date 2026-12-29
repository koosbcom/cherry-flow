"""A small Valkey client (PING, GET, SET with EX) over RESP, so the image needs no client library."""

import socket
import ssl


class CacheError(RuntimeError):
    pass


def _command(*parts):
    out = [f"*{len(parts)}\r\n".encode()]
    for part in parts:
        data = part if isinstance(part, bytes) else str(part).encode()
        out.append(f"${len(data)}\r\n".encode() + data + b"\r\n")
    return b"".join(out)


class _Reader:
    def __init__(self, sock):
        self.sock = sock
        self.buffer = b""

    def _fill(self):
        chunk = self.sock.recv(65536)
        if not chunk:
            raise CacheError("connection closed")
        self.buffer += chunk

    def line(self):
        while b"\r\n" not in self.buffer:
            self._fill()
        line, self.buffer = self.buffer.split(b"\r\n", 1)
        return line

    def exact(self, size):
        while len(self.buffer) < size + 2:
            self._fill()
        data, self.buffer = self.buffer[:size], self.buffer[size + 2:]
        return data

    def reply(self):
        line = self.line()
        kind, rest = line[:1], line[1:]
        if kind == b"+":
            return rest.decode()
        if kind == b"-":
            raise CacheError(rest.decode())
        if kind == b":":
            return int(rest)
        if kind == b"$":
            size = int(rest)
            return None if size < 0 else self.exact(size)
        raise CacheError(f"unexpected reply {line[:20]!r}")


class Valkey:
    """One connection per command: slower, but nothing to reconnect after the cache restarts."""

    def __init__(self, host, port=6379, tls=False, timeout=2.0, connect=socket.create_connection):
        self.host, self.port, self.tls, self.timeout, self.connect = host, int(port), tls, timeout, connect

    def _call(self, *parts):
        sock = self.connect((self.host, self.port), timeout=self.timeout)
        try:
            if self.tls:
                sock = ssl.create_default_context().wrap_socket(sock, server_hostname=self.host)
            sock.settimeout(self.timeout)
            sock.sendall(_command(*parts))
            return _Reader(sock).reply()
        finally:
            sock.close()

    def ping(self):
        return self._call("PING") == "PONG"

    def get(self, key):
        return self._call("GET", key)

    def set(self, key, value, ex):
        return self._call("SET", key, value, "EX", int(ex)) == "OK"
