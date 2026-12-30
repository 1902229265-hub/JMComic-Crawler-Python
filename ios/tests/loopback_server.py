"""Deterministic, local-only simulator source. No access to external content."""
from collections import Counter
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from pathlib import Path
from struct import pack
from urllib.parse import urlsplit
from zlib import compress, crc32
import ssl, sys, time, threading, random

def chunk(name, data):
    return pack(">I", len(data))+name+data+pack(">I",crc32(name+data))

def page(index):
    # The dimensions encode the expected page number, including after restoration.
    w, h = 128+index, 128
    rng = random.Random(index)
    scan = b''.join(b'\x00'+rng.randbytes(3*w) for _ in range(h))
    return (b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',pack(">IIBBBBB",w,h,8,2,0,0,0))+
            chunk(b'IDAT',compress(scan,0))+chunk(b'IEND',b''))

log=Path(sys.argv[1])
if len(sys.argv)==2:
    pages = Counter(int(s) for s in log.read_text().splitlines())
    assert pages == Counter({i:7 if i<128 else 1 for i in range(384)}), pages
    print('HTTPS server counted exactly 6 x 128 + 384 image GETs with expected page distribution')
    sys.exit(0)
images = [page(i) for i in range(384)]
lock = threading.Lock()

class Source(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        name = urlsplit(self.path).path
        try:
            n = int(name.split('/')[-1].split('.')[0])
            assert name == f"/media/photos/1/{n:04d}.png" and 0<=n<len(images)
        except Exception:
            self.send_error(404)
            return
        with lock, log.open('a') as out:
            print(n,file=out)
        time.sleep(.075)
        self.send_response(200)
        self.send_header("Cache-Control","no-store")
        self.send_header("Content-Type","image/png")
        self.send_header("Content-Length",str(len(images[n])))
        self.end_headers()
        self.wfile.write(images[n])
    def log_message(self,*args): pass

class LocalServer(ThreadingHTTPServer):
    request_queue_size = 128
    def get_request(self):
        connection, address = super().get_request()
        return context.wrap_socket(connection,server_side=True,do_handshake_on_connect=False), address

context=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[2],sys.argv[3])
with LocalServer(("127.0.0.1",24853),Source) as server:
    log.write_text('')
    server.serve_forever()
