"""A server with strict encryption (TDS 8.0) that takes one sign-in with a token apart and
refuses it as SQL Server does. Prints its port, then a line that starts with "FAIL" for all that is wrong.

usage: entra-server.py certificate key token echo(0|1)
"""
import socket, ssl, struct, sys

expected, echo = sys.argv[3], int(sys.argv[4])
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.minimum_version = ssl.TLSVersion.TLSv1_2
context.load_cert_chain(sys.argv[1], sys.argv[2])
context.set_alpn_protocols(["tds/8.0"])


def refused():
    print("refused", flush=True)
    sys.exit()


def message(stream):
    data, packets = b"", 0
    while True:
        try:
            header = stream.read(8)
        except OSError:
            refused()
        if len(header) < 8:
            refused()
        kind, status, length = struct.unpack(">BBH", header[:4])
        data, packets = data + stream.read(length - 8), packets + 1
        if status & 1:
            return kind, data, packets


def send(stream, data):
    stream.write(struct.pack(">BBHHBB", 4, 1, len(data) + 8, 0, 1, 0) + data)
    stream.flush()


def check(name, ok):
    print(("ok   " if ok else "FAIL ") + name, flush=True)


listener = socket.create_server(("127.0.0.1", 0))
listener.settimeout(20)
print(listener.getsockname()[1], flush=True)
try:
    connection = context.wrap_socket(listener.accept()[0], server_side=True)
except OSError:
    refused()
connection.settimeout(20)
stream = connection.makefile("rwb")
check("ALPN is tds/8.0", connection.selected_alpn_protocol() == "tds/8.0")

kind, data, _ = message(stream)
options, at = {}, 0
while data[at] != 0xFF:
    option, offset, length = struct.unpack(">BHH", data[at:at + 5])
    options[option], at = data[offset:offset + length], at + 5
check("the pre-login says that a token follows", kind == 0x12 and options.get(6) == b"\x01")
check("its options do not overlap", sum(map(len, options.values())) == len(data) - at - 1)
reply = [(0, bytes([17, 0, 0, 0, 0, 0])), (1, b"\x02"), (4, b"\x00"), (6, bytes([echo]))]
head, body, start = b"", b"", len(reply) * 5 + 1
for option, value in reply:
    head += struct.pack(">BHH", option, start + len(body), len(value))
    body += value
send(stream, head + b"\xff" + body)

kind, data, packets = message(stream)
check("the login says its length", kind == 0x10 and struct.unpack("<I", data[:4])[0] == len(data))
check("it is over several packets", packets > 1)
check("it has extensions and is no Windows sign-in", data[27] & 0x10 and not data[25] & 0x80)
check("it has no user and no password", data[42:44] == b"\0\0" and data[46:48] == b"\0\0")
at = struct.unpack("<I", data[struct.unpack("<H", data[56:58])[0]:][:4])[0]
features = {}
while data[at] != 0xFF:
    length = struct.unpack("<I", data[at + 1:at + 5])[0]
    features[data[at]], at = data[at + 5:at + 5 + length], at + 5 + length
check("the features end where the login does", at == len(data) - 1)
auth = features.get(2, b"\0" * 5)
check("it is a security token, and the echo is right", auth[0] == (1 << 1 | echo))
check("the token is whole", struct.unpack("<I", auth[1:5])[0] == len(auth) - 5 and auth[5:].decode("utf-16-le") == expected)
check("UTF-8 is still asked for", features.get(10) == b"\x01")

text = "Login failed for user '<token-identified principal>'."
error = struct.pack("<IBBH", 18456, 1, 14, len(text)) + text.encode("utf-16-le") + b"\0\0" + struct.pack("<I", 1)
send(stream, b"\xaa" + struct.pack("<H", len(error)) + error + b"\xfd\x02\0\0\0" + b"\0" * 8)
print("done", flush=True)
