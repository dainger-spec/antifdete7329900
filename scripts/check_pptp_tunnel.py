#!/usr/bin/env python3
"""Start the real PPTP tunnel program with a scripted TCP and GRE peer."""
import argparse
import contextlib
import hashlib
import json
import os
import select
import socket
import struct
import sys
import subprocess
from pathlib import Path


def read_exact(sock, count):
    data = bytearray()
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise EOFError("connection closed")
        data += chunk
    return bytes(data)


# Generate known-good answers independently of the client's lwIP implementation.
# These primitives are used only by the synthetic server with a disposable password.
def md4(data):
    return subprocess.check_output(["/usr/bin/openssl", "dgst", "-md4", "-binary"], input=data)


def des_key(secret):
    bits = int.from_bytes(secret, "big")
    return bytes(((bits >> (7 * n)) & 127) << 1 for n in reversed(range(8)))


def arc4(key, data):
    table = list(range(256))
    j = 0
    for i in range(256):
        j = (j + table[i] + key[i % len(key)]) & 255
        table[i], table[j] = table[j], table[i]
    i = j = 0
    result = bytearray()
    for byte in data:
        i = (i + 1) & 255
        j = (j + table[i]) & 255
        table[i], table[j] = table[j], table[i]
        result.append(byte ^ table[(table[i] + table[j]) & 255])
    return bytes(result)


class MPPE:
    def __init__(self, key):
        self.key = key
        self.session_key = self.interim(key)
        self.count = -1

    def interim(self, key):
        return hashlib.sha1(self.key + bytes(40) + key + bytes([0xf2]) * 40).digest()[:16]

    def next_packet(self):
        key = self.interim(self.session_key)
        self.session_key = arc4(key, key)
        self.count = (self.count + 1) & 0xfff

    def decrypt(self, data):
        flags, = struct.unpack_from("!H", data)
        assert flags & 0x9000 == 0x9000
        for _ in range(((flags & 0xfff) - self.count) & 0xfff):
            self.next_packet()
        return arc4(self.session_key, data[2:])

    def encrypt(self, data):
        self.next_packet()
        return struct.pack("!H", 0x9000 | self.count) + arc4(self.session_key, data)


class Peer:
    def __init__(self, control, gre, local_id):
        self.control = control
        self.gre = gre
        self.local_id = local_id
        self.peer_id = 7001
        self.sent = 0
        self.received = None

    def control_message(self, kind, body):
        self.control.sendall(struct.pack("!HHIHH", 12 + len(body), 1, 0x1A2B3C4D, kind, 0) + body)

    def receive_control(self, expected):
        length, protocol, cookie, kind, reserved = struct.unpack("!HHIHH", read_exact(self.control, 12))
        assert (protocol, cookie, kind, reserved) == (1, 0x1A2B3C4D, expected, 0), kind
        return read_exact(self.control, length - 12)

    def send_ppp(self, protocol, body):
        payload = struct.pack("!H", protocol) + body
        flags = 0x3081 if self.received is not None else 0x3001
        packet = struct.pack("!HHHHI", flags, 0x880B, len(payload), self.local_id, self.sent)
        if self.received is not None:
            packet += struct.pack("!I", self.received)
        self.gre.sendall(packet + payload)
        self.sent += 1

    def receive_ppp(self, protocol, code=None):
        for _ in range(80):
            raw = self.gre.recv(8192)
            flags, ethertype, length, call_id = struct.unpack_from("!HHHH", raw)
            assert ethertype == 0x880B and call_id == self.peer_id
            if not flags & 0x1000:
                continue
            self.received, = struct.unpack_from("!I", raw, 8)
            data = raw[12 + (4 if flags & 0x80 else 0):]
            assert len(data) == length
            if data[:2] == struct.pack("!H", protocol) and (code is None or data[2] == code):
                return data[2:]
        raise AssertionError(f"Expected PPP protocol {protocol:#x}")

    def auth_mschap(self, secret, expected):
        chap = 0xC223
        challenge = bytes.fromhex("5B5D7C7D7B3F2F3E3C2C602132262628")
        self.send_ppp(chap, struct.pack("!BBHB", 1, 29, 27, 16) + challenge + b"server")
        login = self.receive_ppp(chap, 2)
        assert login[1] == 29 and login[4] == 49 and login[54:] == b"user"
        peer = login[5:21]
        sent_response = login[29:53]
        password_hash = md4(expected.decode().encode("utf-16le"))
        challenge_hash = hashlib.sha1(peer + challenge + b"user").digest()[:8]
        expanded = password_hash + bytes(5)
        response = b""
        for start in (0, 7, 14):
            key = des_key(expanded[start:start + 7])
            response += subprocess.check_output(
                ["/usr/bin/openssl", "enc", "-e", "-des-ecb", "-K", key.hex(), "-nopad"], input=challenge_hash)
        if secret != expected:
            assert sent_response != response
            detail = b"E=691 R=0 C=" + challenge.hex().encode() + b" V=3 M=Denied"
            self.send_ppp(chap, struct.pack("!BBH", 4, 29, 4 + len(detail)) + detail)
            terminate = self.receive_ppp(0xC021, 5)
            self.send_ppp(0xC021, b"\x06" + terminate[1:])
            return None
        assert response == sent_response
        double_hash = md4(password_hash)
        digest = hashlib.sha1(double_hash + response + b"Magic server to client signing constant").digest()
        answer = hashlib.sha1(digest + challenge_hash + b"Pad to make it do more than one iteration").hexdigest().upper()
        payload = b"S=" + answer.encode() + b" M=OK"
        self.send_ppp(chap, struct.pack("!BBH", 3, 29, 4 + len(payload)) + payload)
        master_key = hashlib.sha1(double_hash + response + b"This is the MPPE Master Key").digest()[:16]
        outbound = b"On the client side, this is the send key; on the server side, it is the receive key."
        inbound = b"On the client side, this is the receive key; on the server side, it is the send key."
        key = hashlib.sha1(master_key + bytes(40) + outbound + bytes([0xf2]) * 40).digest()[:16]
        reverse = hashlib.sha1(master_key + bytes(40) + inbound + bytes([0xf2]) * 40).digest()[:16]
        self.sender = MPPE(reverse)
        ccp = 0x80FD
        request = self.receive_ppp(ccp, 1)
        options = b"\x12\x06\x01\x00\x00\x40"
        assert request[4:] == options, request
        self.send_ppp(ccp, b"\x01\x16\0\x0a" + options)
        self.send_ppp(ccp, b"\x02" + request[1:])
        return MPPE(key)

    def setup(self, secret, encrypted=False, expected=None):
        assert self.receive_control(1)[:2] == b"\x01\0"
        self.control_message(2, b"\x01\0\x01\0" + bytes(140))
        call = self.receive_control(7)
        received_id, = struct.unpack_from("!H", call)
        assert len(call) == 156 and received_id != 0
        if self.local_id is None:
            self.local_id = received_id
        assert received_id == self.local_id
        if self.local_id == self.peer_id:
            self.peer_id += 1
        self.control_message(8, struct.pack("!HHBBHIHHI", self.peer_id, self.local_id, 1, 0, 0, 100000000, 16, 0, 0))
        assert self.receive_control(15)[:2] == struct.pack("!H", self.peer_id)
        local_lcp = self.receive_ppp(0xC021, 1)
        if encrypted:
            self.send_ppp(0xC021, b"\x01\x0d\0\x09\x03\x05\xc2\x23\x81")
        else:
            self.send_ppp(0xC021, b"\x01\x0d\0\x08\x03\x04\xc0\x23")
        self.send_ppp(0xC021, b"\x02" + local_lcp[1:])
        mppe = None
        if encrypted:
            mppe = self.auth_mschap(secret, expected)
            if mppe is None:
                return None
        else:
            login = self.receive_ppp(0xC023, 1)
            assert login[4:] == b"\x04user" + bytes([len(secret)]) + secret
            self.send_ppp(0xC023, bytes([2, login[1], 0, 5, 0]))
        local_ip = self.receive_ppp(0x8021, 1)
        self.send_ppp(0x8021, b"\x01\x0e\0\x0a\x03\x06\x0a\x53\0\x01")
        address = b"\x0a\x53\0\x02"
        dns = b"\x0a\x53\0\x01"
        self.send_ppp(0x8021, bytes([3, local_ip[1], 0, 22, 3, 6]) + address + b"\x81\x06" + dns + b"\x83\x06" + dns)
        assigned = self.receive_ppp(0x8021, 1)
        self.send_ppp(0x8021, b"\x02" + assigned[1:])
        return mppe


def status_line(pipe):
    assert select.select([pipe], [], [], 8)[0], "missing tunnel status"
    return json.loads(pipe.readline())


def test(binary, encrypted, wrong_password=False):
    with contextlib.ExitStack() as stack:
        def socket_pair(kind):
            pair = socket.socketpair(type=kind)
            for end in pair:
                stack.enter_context(end)
                end.settimeout(5)
            return pair

        server, tcp = socket_pair(socket.SOCK_STREAM)
        gre_peer, gre_client = socket_pair(socket.SOCK_DGRAM)
        listener = stack.enter_context(socket.socket(socket.AF_INET))
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        inp, config = os.pipe()
        output, stdout = os.pipe()
        read_end, life = os.pipe()
        # Move sources above their target numbers, with descriptors marked close-on-exec.
        import fcntl
        original = [inp, stdout, tcp.fileno(), gre_client.fileno(), listener.fileno(), read_end]
        moved = [fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 16) for fd in original]
        actions = [(os.POSIX_SPAWN_DUP2, fd, target) for fd, target in zip(moved, (0, 1, 3, 4, 5, 6))]
        pid = os.posix_spawn(binary, [binary, "--pptp"], os.environ, file_actions=actions)
        for fd in [inp, stdout, read_end, *moved]:
            os.close(fd)
        tcp.close()
        gre_client.close()
        stack.callback(os.close, life)
        report = stack.enter_context(os.fdopen(output, "rb", buffering=0))
        secret = "тест🔒".encode() if encrypted else b"lab-only"
        supplied = b"not-the-password" if wrong_password else secret
        os.write(config, json.dumps(dict(callID=4321, username="user", password=supplied.decode(), requireEncryption=encrypted,
                                         verifier=list(hashlib.sha256(b"lumen-socks-v1\x00relay\x00password").digest()))).encode())
        os.close(config)
        try:
            peer = Peer(server, gre_peer, 4321)
            mppe = peer.setup(supplied, encrypted, secret)
            event = status_line(report)
            if wrong_password:
                assert event == {"event": "error", "reason": "authentication"}, event
                _, code = os.waitpid(pid, 0)
                assert os.waitstatus_to_exitcode(code) == 1
                pid = None
                print("PPTP PASS wrong MS-CHAPv2 password refused")
                return
            assert event == {"event": "up"}, event
            # A client must authenticate before it can cause a DNS request.
            endpoint = listener.getsockname()
            with socket.create_connection(endpoint, timeout=5) as refused:
                refused.sendall(b"\x05\x01\x00")
                assert read_exact(refused, 2) == b"\x05\xff"
            with socket.create_connection(endpoint, timeout=5) as client:
                client.sendall(b"\x05\x01\x02")
                assert read_exact(client, 2) == b"\x05\x02"
                client.sendall(b"\x01\x05relay\x08password")
                assert read_exact(client, 2) == b"\x01\x00"
                host = b"private-vpn.test"
                client.sendall(b"\x05\x01\x00\x03" + bytes([len(host)]) + host + struct.pack("!H", 80))
                if encrypted:
                    data = mppe.decrypt(peer.receive_ppp(0xFD))
                    assert data.startswith(b"\x00\x21"), data[:2]
                    packet = data[2:]
                else:
                    packet = peer.receive_ppp(0x21)
                header = (packet[0] & 15) * 4
                assert packet[9] == 17
                assert socket.inet_ntoa(packet[12:16]) == "10.83.0.2"
                assert socket.inet_ntoa(packet[16:20]) == "10.83.0.1"
                assert struct.unpack_from("!H", packet, header + 2)[0] == 53
                assert b"\x0bprivate-vpn\x04test" in packet[header + 8:]
                server.shutdown(socket.SHUT_RDWR)
                assert status_line(report)["event"] == "down"
                try:
                    assert client.recv(32) == b""
                except ConnectionResetError:
                    pass
            _, code = os.waitpid(pid, 0)
            assert code == 0
            pid = None
        finally:
            if pid is not None:
                os.kill(pid, 15)
                os.waitpid(pid, 0)
    mode = "MS-CHAPv2/128-bit MPPE" if encrypted else "PAP without MPPE"
    print(f"PPTP PASS {mode}, authenticated SOCKS, tunneled DNS and closed on TCP loss")


def internet_checksum(packet):
    if len(packet) % 2:
        packet += b"\0"
    total = sum(struct.unpack(f"!{len(packet) // 2}H", packet))
    while total > 65535:
        total = (total & 65535) + (total >> 16)
    return total ^ 65535


def serve_private_page(peer, receiver):
    # A single DNS A answer and one HTTP response inside the encrypted link.
    server = socket.inet_aton("10.83.0.1")
    client = socket.inet_aton("10.83.0.2")

    def ip_in(protocol):
        while True:
            packet = receiver.decrypt(peer.receive_ppp(0xFD))
            assert packet[:2] == b"\x00\x21"
            packet = packet[2:]
            assert packet[12:20] == client + server
            if packet[9] == protocol:
                return packet[(packet[0] & 15) * 4:]

    def ip_out(protocol, body):
        header = bytearray(struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(body), 1, 0, 64, protocol, 0, server, client))
        struct.pack_into("!H", header, 10, internet_checksum(header))
        peer.send_ppp(0xFD, peer.sender.encrypt(b"\x00\x21" + header + body))

    udp = ip_in(17)
    source, dest, _, _ = struct.unpack_from("!4H", udp)
    assert dest == 53
    query = udp[8:]
    assert query[12:].startswith(b"\x0bprivate-vpn\x04test\0\0\x01")
    question = query[12:34]
    answer = query[:2] + struct.pack("!5H", 0x8180, 1, 1, 0, 0) + question
    answer += b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 10, 4) + server
    ip_out(17, struct.pack("!4H", 53, source, 8 + len(answer), 0) + answer)

    syn = ip_in(6)
    source, dest, start, _ = struct.unpack_from("!HHII", syn)
    assert dest == 80 and syn[13] & 2

    def tcp(seq, ack, flags, payload=b""):
        body = bytearray(struct.pack("!HHIIBBHHH", 80, source, seq, ack, 0x50, flags, 8192, 0, 0) + payload)
        pseudo = server + client + struct.pack("!BBH", 0, 6, len(body))
        struct.pack_into("!H", body, 16, internet_checksum(pseudo + body))
        ip_out(6, body)

    sequence = 12000
    tcp(sequence, start + 1, 0x12)
    for _ in range(6):
        packet = ip_in(6)
        request = packet[(packet[12] >> 4) * 4:]
        if request:
            assert request.startswith(b"GET / HTTP/1.")
            assert b"Host: private-vpn.test" in request
            tcp(sequence + 1, start + 1 + len(request), 0x18,
                b"HTTP/1.1 200 OK\r\nContent-Length: 7\r\nConnection: close\r\n\r\nPPTP OK")
            # Wait for the receiver's ACK before closing the control connection.
            confirmation = ip_in(6)
            assert struct.unpack_from("!I", confirmation, 8)[0] > sequence + 1
            return
    raise AssertionError("No HTTP request inside PPTP")


def run_live_peer():
    # Use only inside a disposable macOS guest. A test loopback alias
    # keeps the TCP and kernel GRE traffic local to the guest.
    with socket.socket(socket.AF_INET) as listener, socket.socket(socket.AF_INET, socket.SOCK_RAW, 47) as gre:
        gre.bind(("127.0.0.2", 0))
        gre.settimeout(12)
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind(("127.0.0.2", 41723))
        listener.settimeout(40)
        listener.listen(1)
        print("PPTP PEER READY", flush=True)

        class RawGRE:
            def recv(self, count):
                while True:
                    packet, address = gre.recvfrom(count)
                    payload = packet[(packet[0] & 15) * 4:]
                    if address[0] == "127.0.0.2" and len(payload) >= 8:
                        _, protocol, _, call_id = struct.unpack_from("!HHHH", payload)
                        if protocol == 0x880B and call_id == peer.peer_id:
                            return payload

            def sendall(self, packet):
                assert gre.sendto(packet, ("127.0.0.2", 0)) == len(packet)

        control, _ = listener.accept()
        with control:
            control.settimeout(12)
            peer = Peer(control, RawGRE(), None)
            secret = "тест🔒".encode()
            mppe = peer.setup(secret, encrypted=True, expected=secret)
            serve_private_page(peer, mppe)
            print("PPTP PEER PASS served private DNS and HTTP over encrypted kernel GRE", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tunnel", type=Path, nargs="?")
    parser.add_argument("--live-peer", action="store_true")
    args = parser.parse_args()
    if args.live_peer:
        run_live_peer()
        sys.exit(0)
    if args.tunnel is None:
        parser.error("pass the path to LumenTunnel")
    binary = str(args.tunnel.resolve())
    test(binary, encrypted=False)
    if sys.platform == "darwin":
        test(binary, encrypted=True)
        test(binary, encrypted=True, wrong_password=True)
