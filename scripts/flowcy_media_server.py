"""Local Flowcy media fixture. Drops the first accepted clip response at the socket."""
import base64
import json
import re
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Thread


class MediaServer(ThreadingHTTPServer):
    def __init__(self, folder):
        super().__init__(("127.0.0.1", 0), Handler)
        self.folder = folder
        self.posts = []
        self.failed_clips = {}
        self.polls = 0
        self.sheets = []
        self.stills = {0: [], 1: [], 2: []}
        self.uploads = []
        self.downloads = 0
        self.thread = Thread(target=self.serve_forever, daemon=True)
        self.thread.start()

    def stop(self):
        self.shutdown()
        self.server_close()
        self.thread.join()


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, value, status=200):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        assert self.headers["Authorization"] == "Bearer fixture-user"
        body = self.rfile.read(int(self.headers["Content-Length"]))
        options = json.loads(body)
        server = self.server
        if self.path == "/api/v1/uploads":
            assert options["content_type"] == "image/jpeg" and 0 < options["size_bytes"] < 6_000_000
            object_key = "ai-media/video-inputs/fixture-user/frame" + (str(len(server.uploads)) if server.uploads else "")
            self.reply(dict(upload_url="https://storage.example/first-frame", object_key=object_key,
                            headers={"content-type": "image/jpeg"}, expires_at="2099-01-01T00:00:00Z"))
            return
        key = self.headers["Idempotency-Key"]
        assert key
        if self.path == "/api/v1/ai/images":
            prompt = options["prompt"]
            assert "Japanese anime" in prompt and "Use pale blue rim lighting." in prompt
            ids = [int(id_) for id_ in re.findall(r"\[fixture-(\d+)\]", prompt)]
            assert options["model"] == "board-art" and options["n"] == 1
            if "Top left cell:" in prompt:
                assert ids == [0, 2]
                server.sheets.append(key)
                image = "sheet.png"
            else:
                assert len(ids) == 1
                shot = ids[0]
                if shot == 1:
                    assert "Rei: Black bob and two silver hairpins" in prompt
                server.stills[shot].append((key, body))
                if shot == 2 and len(server.stills[shot]) == 1:
                    self.reply({"error": "temporarily unavailable"}, 503)
                    return
                image = f"shot-{shot}.png"
            self.reply({"images": [{"b64_json": base64.b64encode((server.folder / image).read_bytes()).decode()}]})
        elif self.path == "/api/v1/ai/videos":
            prompt = options.pop("prompt")
            if "[retry-" in prompt:
                previous = server.failed_clips.setdefault(prompt, (key, options))
                if key == previous[0]:
                    assert options == previous[1]
                    self.reply({"error": "Submission failed"}, 502)
                else:
                    assert options["first_frame"] != previous[1]["first_frame"]
                    expected = "bytedance/seedance-2.5-flash" if "[retry-switch]" in prompt else "veo-3.1"
                    assert options["model"] == expected
                    self.reply(dict(job_id=key, poll_url=f"/api/v1/jobs/{key}"), 202)
                return
            for instruction in ("Japanese anime", "J-pop", "Use pale blue rim lighting.", "Rei: Black bob and two silver hairpins",
                                "The singer walks into the spotlight.", "Begin exactly with the provided image."):
                assert instruction in prompt
            assert options == dict(model="veo-3.1", aspect_ratio="16:9", resolution="720p", duration_seconds=4,
                                   person_generation="allow_adult", number_of_videos=1,
                                   first_frame=dict(mime_type="image/jpeg", object_key="ai-media/video-inputs/fixture-user/frame"))
            # The clip is only requested once its picture has been drawn and uploaded.
            assert len(server.stills[1]) == 1 and len(server.uploads) == 1
            server.posts.append((key, body))
            if len(server.posts) == 1:
                self.close_connection = True  # accepted by the provider, reply lost in transit
                return
            assert server.posts == [server.posts[0], server.posts[0]]
            self.reply(dict(job_id="fixture-one", poll_url="/api/v1/jobs/fixture-one", status="running"), 202)
        else:
            self.reply({}, 501)

    def do_PUT(self):
        assert self.path == "/first-frame" and "Authorization" not in self.headers
        self.server.uploads.append(self.rfile.read(int(self.headers["Content-Length"])))
        self.reply({})

    def do_GET(self):
        server = self.server
        if self.path == "/api/v1/jobs/fixture-one":
            assert self.headers["Authorization"] == "Bearer fixture-user"
            server.polls += 1
            if server.polls == 1:
                self.reply(dict(id="fixture-one", status="running", progress_percent=35))
            elif server.polls == 2:
                self.reply(dict(id="fixture-one", status="running", progress_percent=90))
            elif server.polls == 3:
                self.reply(dict(id="fixture-one", status="succeeded", result_url="https://storage.example/clip.mp4"))
            else:
                self.reply(dict(error="The clip expired. Generate the scene again."), 410)
        elif self.path.startswith("/api/v1/jobs/"):
            self.reply(dict(id=self.path.rsplit("/", 1)[1], status="succeeded", result_url="https://storage.example/clip.mp4"))
        elif self.path == "/clip.mp4":
            assert "Authorization" not in self.headers
            server.downloads += 1
            data = (server.folder / "clip.mp4").read_bytes()
            self.send_response(200)
            self.send_header("Content-Type", "video/mp4")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        else:
            self.reply({}, 501)
