"""Local HTTP only. Compares chapter latency, not origin or device bandwidth."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.request import build_opener, ProxyHandler
from statistics import median
from threading import Thread
from time import sleep, perf_counter
from test_background import BackgroundPlanTests

class Endpoint(BaseHTTPRequestHandler):
    def do_GET(self):
        sleep(0.04)
        data = self.path.encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass

class Client:
    def __init__(self, port):
        self.port = port

    def check_photo(self, photo):
        endpoint = f"http://127.0.0.1:{self.port}/{photo}"
        with build_opener(ProxyHandler({})).open(endpoint, timeout=4) as response:
            if response.read() != f"/{photo}".encode():
                raise ValueError("mismatched chapter")

if __name__ == "__main__":
    case = BackgroundPlanTests()
    case.setUp()
    try:
        with ThreadingHTTPServer(("127.0.0.1", 0), Endpoint) as server:
            thread = Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                client = Client(server.server_port)
                chapters = list(range(20))
                timings = {1: [], 3: []}
                for width in (1, 3, 3, 1, 1, 3):
                    start = perf_counter()
                    result = list(case.pocket._ordered_chapters(client, chapters, [], width))
                    timings[width].append(perf_counter()-start)
                    if result != chapters:
                        raise ValueError("lost or reordered chapter")
                for width, results in timings.items():
                    print(f"loopback 20 chapters width={width}, median={median(results):.3f}s")
            finally:
                server.shutdown()
                thread.join()
    finally:
        case.doCleanups()
