"""A pretend P600 for testing on macOS: a small PTP/IP camera at 192.168.1.1.

It has its own tiny TCP stack on a utun interface, so the Mac's real TCP code (the same kernel
code as the iPhone's) talks to a camera that sends only a few packets at a time.
Run as root. The real camera's behaviour is partly unknown; each option is one suspicion.
"""
import argparse, hashlib, heapq, os, random, select, socket, struct, subprocess, time

parser = argparse.ArgumentParser()
parser.add_argument("--window", type=int, default=4, help="packets sent before waiting for an ACK")
parser.add_argument("--delay", type=float, default=4, help="ms added to every packet sent")
parser.add_argument("--loss", type=float, default=0, help="chance of losing a data packet")
parser.add_argument("--stale", type=float, default=0,
                    help="seconds new connections are ignored after a session ends without CloseSession")
parser.add_argument("--quick-close", action="store_true",
                    help="ignore connections for a minute if a session is closed within a second")
parser.add_argument("--no-partial", action="store_true", help="no GetPartialObject")
parser.add_argument("--fail-over", type=int, default=0,
                    help="answer 0x2007 to transfers larger than this many bytes")
parser.add_argument("--stall-at", type=int, default=0,
                    help="go silent once, after this many photo bytes in one session")
args = parser.parse_args()

ME, PHONE, MSS = "192.168.1.1", "192.168.1.2", 1460
PHOTO = b"\xff\xd8" + random.Random(1).randbytes(3_499_998)
THUMB = b"\xff\xd8" + random.Random(2).randbytes(9_998)
HANDLES = list(range(1, 21))

tun = socket.socket(socket.PF_SYSTEM, socket.SOCK_DGRAM, 2)
tun.connect("com.apple.net.utun_control")
name = tun.getsockopt(2, 2, 20).rstrip(b"\0").decode()
subprocess.check_call(["ifconfig", name, PHONE, ME, "mtu", "1500", "up"])
print("ready on", name, flush=True)

queue, counter = [], 0  # (time, n, function)
conns = {}
blocked_until = 0
stalled = False


def later(seconds, func):
    global counter
    counter += 1
    heapq.heappush(queue, (time.monotonic() + seconds, counter, func))


def checksum(data):
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack(f"!{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


class Conn:
    def __init__(self, port, seq):
        self.port, self.rcv = port, (seq + 1) & 0xFFFFFFFF
        self.una = self.nxt = self.end = 1000  # sequence numbers; `end` is the end of `out`
        self.out, self.inbox = bytearray(), bytearray()
        self.peer_window = 65535
        self.dup, self.last_progress = 0, time.monotonic()
        self.events = self.in_session = self.silent = False
        self.opened, self.tx_photo = 0, 0

    def emit(self, flags, seq, data=b"", options=b""):
        header = struct.pack("!HHIIBBHHH", 15740, self.port, seq, self.rcv,
                             (20 + len(options)) // 4 << 4, flags, 65535, 0, 0) + options
        pseudo = socket.inet_aton(ME) + socket.inet_aton(PHONE) + struct.pack("!BBH", 0, 6, len(header) + len(data))
        check = checksum(pseudo + header + data)
        tcp = header[:16] + struct.pack("!H", check) + header[18:] + data
        ip = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(tcp), 0, 0, 64, 6, 0,
                         socket.inet_aton(ME), socket.inet_aton(PHONE))
        ip = ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
        if data and random.random() < args.loss:
            return
        later(args.delay / 1000, lambda: tun.send(struct.pack("!I", socket.AF_INET) + ip + tcp))

    def write(self, kind, payload=b""):
        self.out += struct.pack("<II", 8 + len(payload), kind) + payload
        self.end += 8 + len(payload)
        self.pump()

    def pump(self):
        while not self.silent and self.nxt < self.end:
            room = min(args.window * MSS, self.peer_window) - (self.nxt - self.una)
            size = min(MSS, self.end - self.nxt)
            if room < size:
                break
            at = self.nxt - self.una
            self.emit(0x18 if self.nxt + size == self.end else 0x10, self.nxt, bytes(self.out[at:at + size]))
            if self.nxt == self.una:
                self.last_progress = time.monotonic()
            self.nxt += size

    def acked(self, ack, window, pure):
        self.peer_window = window
        if self.una < ack <= self.nxt:
            del self.out[:ack - self.una]
            self.una, self.dup, self.last_progress = ack, 0, time.monotonic()
        elif ack == self.una and pure and self.nxt > self.una:
            self.dup += 1
            if self.dup == 3:
                self.nxt = self.una
        self.pump()

    def tick(self):
        if self.nxt > self.una and time.monotonic() - self.last_progress > 0.4:
            self.nxt, self.last_progress = self.una, time.monotonic()
            self.pump()


def reply(conn, tx, data=None, code=0x2001):
    if data is not None:
        conn.write(9, struct.pack("<IQ", tx, len(data)))
        for i in range(0, len(data), 65536):
            conn.write(12 if i + 65536 >= len(data) else 10, struct.pack("<I", tx) + data[i:i + 65536])
    conn.write(7, struct.pack("<HI", code, tx))


def ended(clean):
    global blocked_until
    if not clean and args.stale:
        blocked_until = time.monotonic() + args.stale


def photo_reply(conn, tx, data):
    global stalled
    if args.fail_over and len(data) > args.fail_over:
        conn.write(9, struct.pack("<IQ", tx, len(data)))
        conn.write(12, struct.pack("<I", tx) + data[:args.fail_over])
        conn.write(7, struct.pack("<HI", 0x2007, tx))
        return
    conn.tx_photo += len(data)
    reply(conn, tx, data)
    if args.stall_at and not stalled and conn.tx_photo > args.stall_at:
        stalled = True

        def silence():
            conn.silent = True
        later(0.1, silence)


def handle(conn, kind, body):
    global blocked_until
    if kind == 1:
        conn.write(2, struct.pack("<I", 1) + bytes(16) + "P600\0".encode("utf-16le") + struct.pack("<I", 0x10000))
    elif kind == 3:
        conn.events = True
        conn.write(4)
        conn.write(13)
    elif kind == 6:
        _, op, tx = struct.unpack("<IHI", body[:10])
        params = struct.unpack(f"<{(len(body) - 10) // 4}I", body[10:])
        if op == 0x1002:
            conn.in_session, conn.opened = True, time.monotonic()
            reply(conn, tx)
        elif op == 0x1003:
            conn.in_session = False
            if args.quick_close and time.monotonic() - conn.opened < 1:
                blocked_until = time.monotonic() + 60
            print("session closed properly", flush=True)
            reply(conn, tx)
        elif op == 0x1007:
            reply(conn, tx, struct.pack(f"<I{len(HANDLES)}I", len(HANDLES), *HANDLES))
        elif op == 0x1008:
            text = f"DSCN{params[0]:04}.JPG\0"
            reply(conn, tx, struct.pack("<IHHI", 1, 0x3801, 0, len(PHOTO)) + bytes(40)
                  + bytes([len(text)]) + text.encode("utf-16le") + bytes(3))
        elif op == 0x100A:
            reply(conn, tx, THUMB)
        elif op == 0x1009:
            photo_reply(conn, tx, PHOTO)
        elif op == 0x101B and not args.no_partial:
            photo_reply(conn, tx, PHOTO[params[1]:params[1] + params[2]])
        else:
            reply(conn, tx, code=0x2005)


def packet(data):
    if data[0] >> 4 != 4 or data[9] != 6:
        return
    tcp = data[(data[0] & 15) * 4:struct.unpack("!H", data[2:4])[0]]
    port, dport, seq, ack, offset, flags, window = struct.unpack("!HHIIBBH", tcp[:16])
    if dport != 15740:
        return
    body = tcp[(offset >> 4) * 4:]
    if flags & 2:
        if time.monotonic() < blocked_until:
            return
        if port not in conns:
            print(f"SYN window={window} flags={flags:#x} options={tcp[20:(offset >> 4) * 4].hex()}", flush=True)
            conns[port] = Conn(port, seq)
            conns[port].nxt = conns[port].una = conns[port].end = 1001
        conns[port].emit(0x12, 1000, options=struct.pack("!BBH", 2, 4, MSS))
        return
    conn = conns.get(port)
    if not conn:
        return
    if flags & 4 or flags & 1:
        if conn.in_session:
            ended(clean=False)
        conn.rcv = (seq + len(body) + 1) & 0xFFFFFFFF
        if flags & 1:
            conn.emit(0x11, conn.nxt)
        del conns[port]
        return
    conn.acked(ack, window, not body)
    if body:
        if seq == conn.rcv:
            conn.rcv = (conn.rcv + len(body)) & 0xFFFFFFFF
            conn.inbox += body
        conn.emit(0x10, conn.nxt)
        while len(conn.inbox) >= 8:
            length, kind = struct.unpack("<II", conn.inbox[:8])
            if len(conn.inbox) < length:
                break
            message = bytes(conn.inbox[8:length])
            del conn.inbox[:length]
            handle(conn, kind, message)


while True:
    wait = max(0, min(0.05, queue[0][0] - time.monotonic())) if queue else 0.05
    if select.select([tun], [], [], wait)[0]:
        packet(tun.recv(65535)[4:])
    while queue and queue[0][0] <= time.monotonic():
        heapq.heappop(queue)[2]()
    for conn in list(conns.values()):
        conn.tick()
