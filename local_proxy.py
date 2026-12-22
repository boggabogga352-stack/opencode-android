#!/usr/bin/env python3
"""Local no-auth proxy forwarding to the egress proxy (which Java can't reach)."""
import os, urllib.parse, socket, base64, threading, select, sys

u = urllib.parse.urlparse(os.environ['https_proxy'])
AUTH = base64.b64encode(
    f"{urllib.parse.unquote(u.username)}:{urllib.parse.unquote(u.password)}".encode()
).decode()
UPSTREAM = socket.getaddrinfo(u.hostname, u.port, 0, socket.SOCK_STREAM)[0]

def upstream_conn():
    fam, typ, proto, canon, addr = UPSTREAM
    s = socket.socket(fam, typ, proto)
    s.settimeout(30)
    s.connect(addr)
    s.settimeout(None)
    return s

def relay(a, b):
    try:
        while True:
            r, _, _ = select.select([a, b], [], [], 120)
            if not r:
                break
            for s in r:
                data = s.recv(65536)
                if not data:
                    return
                (b if s is a else a).sendall(data)
    except Exception:
        pass
    finally:
        for s in (a, b):
            try: s.shutdown(socket.SHUT_RDWR)
            except Exception: pass
            try: s.close()
            except Exception: pass

def handle(client):
    try:
        buf = b''
        while b'\r\n\r\n' not in buf and len(buf) < 65536:
            chunk = client.recv(65536)
            if not chunk:
                client.close(); return
            buf += chunk
        head, _, rest = buf.partition(b'\r\n\r\n')
        lines = head.decode('iso-8859-1').split('\r\n')
        method, target, version = lines[0].split(' ', 2)
        print(method, target, flush=True)
        up = upstream_conn()
        if method.upper() == 'CONNECT':
            up.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n"
                       f"Proxy-Authorization: Basic {AUTH}\r\nProxy-Connection: Keep-Alive\r\n\r\n".encode())
            resp = b''
            while b'\r\n\r\n' not in resp:
                chunk = up.recv(4096)
                if not chunk:
                    break
                resp += chunk
            if b' 200' not in resp.split(b'\r\n')[0]:
                client.sendall(resp or b'HTTP/1.1 502 Bad Gateway\r\n\r\n')
                client.close(); up.close(); return
            client.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
            if rest:
                up.sendall(rest)
        else:
            # Plain HTTP: forward absolute-URI request with auth injected.
            out = [lines[0]]
            for ln in lines[1:]:
                if ln.lower().startswith(('proxy-authorization:', 'proxy-connection:')):
                    continue
                out.append(ln)
            out.append(f'Proxy-Authorization: Basic {AUTH}')
            up.sendall(('\r\n'.join(out) + '\r\n\r\n').encode('iso-8859-1') + rest)
        relay(client, up)
    except Exception as e:
        print('proxy error:', e, file=sys.stderr, flush=True)
        try: client.close()
        except Exception: pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(('127.0.0.1', 18080))
srv.listen(128)
print('local proxy on 127.0.0.1:18080', flush=True)
while True:
    c, addr = srv.accept()
    print('accept', addr, flush=True)
    threading.Thread(target=handle, args=(c,), daemon=True).start()
