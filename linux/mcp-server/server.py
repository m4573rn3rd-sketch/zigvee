#!/usr/bin/env python3
"""Zigvee MCP server: this machine's Ollama models and the local music engine behind one address and one key.

  GET  /health                 no key needed
  GET  /v1/models              chat models installed in Ollama
  POST /v1/chat/completions    passed to Ollama (streaming works)
  POST /v1/audio/generations   makes a song, answers {"b64_audio", "format", "lyrics", "seconds"}
  POST /mcp                    MCP over streamable HTTP (stateless): list_models, ask_model, generate_music

Standard library only. The key is read from ZIGVEE_MCP_KEY.
"""
import base64, hmac, http.client, json, os, re, select, shutil, signal, socket, subprocess, sys, tempfile, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HOME = Path(__file__).resolve().parent
ENGINE, MODELS = HOME / "music-engine", HOME / "music-models"
KEY = os.environ.get("ZIGVEE_MCP_KEY", "")
PORT = int(os.environ.get("ZIGVEE_MCP_PORT", "8820"))
DEVICE = os.environ.get("ZIGVEE_MUSIC_DEVICE", "")
MAX_SECONDS = int(os.environ.get("ZIGVEE_MUSIC_MAX_SECONDS", "120"))
OLLAMA = ("127.0.0.1", 11434)
MAX_BODY = 32 * 1024 * 1024
song_lock = threading.Lock()


class Problem(Exception):
    def __init__(self, text, status=400):
        super().__init__(text)
        self.status = status


def ollama(method, path, body=None, timeout=600):
    connection = http.client.HTTPConnection(*OLLAMA, timeout=timeout)
    try:
        connection.request(method, path, json.dumps(body) if body is not None else None, {"Content-Type": "application/json"})
        reply = connection.getresponse()
        data = json.loads(reply.read() or b"{}")
    except (OSError, ValueError, http.client.HTTPException) as error:
        raise Problem(f"Ollama did not answer: {error}", 502)
    finally:
        connection.close()
    if reply.status != 200:
        raise Problem(f"Ollama: {data.get('error', reply.status)}", 502)
    return data


def chat_models():
    return [m["name"] for m in ollama("GET", "/api/tags", timeout=10).get("models", [])]


def ask_model(prompt, model):
    names = chat_models()
    if model not in names:
        raise Problem(f"Model '{model}' is not installed. Choose one of: {', '.join(names)}")
    reply = ollama("POST", "/api/chat", {"model": model, "stream": False, "messages": [{"role": "user", "content": prompt}]})
    return reply.get("message", {}).get("content", "").strip()


def free_graphics_memory(gone):
    """Ask Ollama to unload, and wait for a running answer to finish first: it is never interrupted."""
    for m in ollama("GET", "/api/ps", timeout=10).get("models", []):
        ollama("POST", "/api/generate", {"model": m["name"], "keep_alive": 0}, timeout=300)
    until = time.time() + 120
    while ollama("GET", "/api/ps", timeout=10).get("models"):
        if gone():
            raise Problem("Cancelled.")
        if time.time() > until:
            raise Problem("The chat models on this server are busy. Try the song again in a few minutes.", 503)
        time.sleep(2)


def text(body, name, limit=8000):
    value = body.get(name)
    return value.strip()[:limit] if isinstance(value, str) else ""


def number(body, name, default, low, high):
    try:
        return int(max(low, min(high, float(body.get(name) or default))))
    except (TypeError, ValueError):
        return default


def make_song(body, gone=lambda: False):
    prompt = text(body, "prompt")
    if not prompt:
        raise Problem("Describe the style of the song in 'prompt'.")
    seconds = number(body, "duration", 30, 10, 600)
    if seconds > MAX_SECONDS:
        raise Problem(f"This server makes songs up to {MAX_SECONDS} seconds long.")
    instrumental = body.get("instrumental") is True
    request = {
        "caption": prompt, "lyrics": "[Instrumental]" if instrumental else text(body, "lyrics"), "duration": seconds,
        "inference_steps": 8, "guidance_scale": 1.0, "shift": 3.0, "output_format": "wav16",
        "lm_model": "acestep-5Hz-lm-1.7B-Q8_0.gguf", "synth_model": "acestep-v15-turbo-Q8_0.gguf",
    }
    if bpm := number(body, "bpm", 0, 0, 240):
        request["bpm"] = bpm
    if key := re.fullmatch(r"([A-G][#b]?) (major|minor)", text(body, "key_scale"), re.I):
        request["keyscale"] = f"{key[1]} {key[2].lower()}"
    if signature := re.fullmatch(r"([2346])(/\d)?", text(body, "time_signature")):
        request["timesignature"] = signature[1]
    language = text(body, "vocal_language")
    if not instrumental and re.fullmatch(r"[a-z]{2}|unknown", language):
        request["vocal_language"] = language
    if not song_lock.acquire(blocking=False):
        raise Problem("Another song is being made on this server. Try again when it is done.", 503)
    work = Path(tempfile.mkdtemp(prefix="zigvee-song-"))
    try:
        (work / "request.json").write_text(json.dumps(request))
        free_graphics_memory(gone)
        started = time.time()
        run_engine("ace-lm", "request.json", work, gone)
        run_engine("ace-synth", "request0.json", work, gone)
        audio = (work / "request00.wav").read_bytes()
        planned = json.loads((work / "request0.json").read_text())
        print(f"song: {seconds}s in {time.time() - started:.0f}s", flush=True)
        return {"b64_audio": base64.b64encode(audio).decode(), "format": "wav",
                "lyrics": "" if instrumental else planned.get("lyrics", ""), "seconds": round(time.time() - started)}
    except OSError as error:
        raise Problem(f"The music engine did not produce a song: {error}", 500)
    finally:
        shutil.rmtree(work, ignore_errors=True)
        song_lock.release()


def run_engine(program, request, work, gone):
    command = [str(ENGINE / program), "--models", str(MODELS), "--request", request] + (["--device", DEVICE] if DEVICE else [])
    with open(work / "engine.log", "ab") as log:
        process = subprocess.Popen(command, cwd=work, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
    until = time.time() + 3000
    try:
        while process.poll() is None:
            if gone():
                raise Problem("Cancelled.")
            if time.time() > until:
                raise Problem("The song took too long and was stopped.", 504)
            time.sleep(0.5)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    if process.returncode:
        tail = (work / "engine.log").read_text(errors="replace")[-1500:]
        print(tail, file=sys.stderr, flush=True)
        raise Problem("The graphics card ran out of memory. Try a shorter song." if re.search("out of .*memory|failed to allocate|OutOfDevice", tail, re.I)
                      else f"{program} failed (exit {process.returncode}). See: journalctl -u zigvee-mcp", 500)


def tools():
    names = chat_models()
    return [
        {"name": "list_models", "description": "Lists the chat models installed on this server.", "inputSchema": {"type": "object", "properties": {}}},
        {"name": "ask_model", "description": "Asks one of this server's chat models. Choose it with 'model'.",
         "inputSchema": {"type": "object", "required": ["prompt", "model"], "properties": {"prompt": {"type": "string"}, "model": {"type": "string", "enum": names}}}},
        {"name": "generate_music", "description": f"Makes a song (10 to {MAX_SECONDS} seconds). Takes several minutes. Empty lyrics: the model writes them.",
         "inputSchema": {"type": "object", "required": ["prompt"], "properties": {
             "prompt": {"type": "string", "description": "Style, instruments and mood"}, "lyrics": {"type": "string"},
             "instrumental": {"type": "boolean"}, "duration": {"type": "integer", "minimum": 10, "maximum": MAX_SECONDS}, "bpm": {"type": "integer"}}}},
    ]


def call_tool(name, arguments, gone):
    if name == "list_models":
        return [{"type": "text", "text": "\n".join(chat_models())}]
    if name == "ask_model":
        return [{"type": "text", "text": ask_model(text(arguments, "prompt", 200_000), text(arguments, "model"))}]
    if name == "generate_music":
        song = make_song(arguments, gone)
        return [{"type": "text", "text": f"Made in {song['seconds']} seconds.\n\n{song['lyrics']}".strip()},
                {"type": "audio", "data": song["b64_audio"], "mimeType": "audio/wav"}]
    raise Problem(f"Unknown tool: {name}")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "ZigveeMCP"
    sys_version = ""
    timeout = 60

    def log_message(self, pattern, *values):
        print(self.address_string(), pattern % values, flush=True)

    def reply(self, status, value=None):
        data = b"" if value is None else json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        if status >= 400:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        given = self.headers.get("Authorization", "")
        if hmac.compare_digest(given.encode(), f"Bearer {KEY}".encode()):
            return True
        self.reply(401, {"error": {"message": "A valid key is needed: Authorization: Bearer <key>"}})
        return False

    def gone(self):
        """True once the caller has hung up, so its song is not finished for nobody."""
        try:
            readable, _, _ = select.select([self.connection], [], [], 0)
            return bool(readable) and self.connection.recv(1, socket.MSG_PEEK) == b""
        except OSError:
            return True

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/health":
            return self.reply(200, {"status": "ok"})
        if not self.allowed():
            return
        try:
            if path == "/v1/models":
                return self.reply(200, {"object": "list", "data": [{"id": n, "object": "model", "owned_by": "ollama"} for n in chat_models()]})
            self.reply(405 if path == "/mcp" else 404, {"error": {"message": "Not found"}})
        except Problem as error:
            self.reply(error.status, {"error": {"message": str(error)}})

    def do_POST(self):
        if not self.allowed():
            return
        try:
            size = int(self.headers.get("Content-Length") or 0)
            if not 0 < size <= MAX_BODY:
                raise Problem("The request is empty or too large.", 413)
            raw = self.rfile.read(size)
            try:
                body = json.loads(raw)
            except ValueError:
                raise Problem("The request is not JSON.")
            if not isinstance(body, dict):
                raise Problem("Expected one JSON object.")
            path = self.path.split("?")[0].rstrip("/")
            if path == "/mcp":
                self.rpc(body)
            elif path == "/v1/chat/completions":
                self.chat(raw)
            elif path == "/v1/audio/generations":
                self.reply(200, make_song(body, self.gone))
            else:
                raise Problem("Not found", 404)
        except Problem as error:
            self.reply(error.status, {"error": {"message": str(error)}})
        except (BrokenPipeError, ConnectionResetError):
            self.close_connection = True

    def chat(self, raw):
        upstream = http.client.HTTPConnection(*OLLAMA, timeout=600)
        try:
            try:
                upstream.request("POST", "/v1/chat/completions", raw, {"Content-Type": "application/json"})
                answer = upstream.getresponse()
            except (OSError, http.client.HTTPException) as error:
                raise Problem(f"Ollama did not answer: {error}", 502)
            self.close_connection = True
            self.send_response(answer.status)
            self.send_header("Content-Type", answer.getheader("Content-Type", "application/json"))
            self.send_header("Connection", "close")
            self.end_headers()
            while chunk := answer.read1(65536):
                self.wfile.write(chunk)
                self.wfile.flush()
        finally:
            upstream.close()

    def rpc(self, body):
        method, params = body.get("method"), body.get("params") or {}
        if "id" not in body:
            return self.reply(202)
        answer = {"jsonrpc": "2.0", "id": body["id"]}
        if method == "initialize":
            answer["result"] = {"protocolVersion": params.get("protocolVersion") or "2025-06-18", "capabilities": {"tools": {}},
                                "serverInfo": {"name": "zigvee-mcp", "version": "1.0.0"}}
        elif method == "ping":
            answer["result"] = {}
        elif method == "tools/list":
            answer["result"] = {"tools": tools()}
        elif method == "tools/call":
            try:
                answer["result"] = {"content": call_tool(params.get("name"), params.get("arguments") or {}, self.gone), "isError": False}
            except Problem as error:
                answer["result"] = {"content": [{"type": "text", "text": str(error)}], "isError": True}
        else:
            answer["error"] = {"code": -32601, "message": f"Unknown method: {method}"}
        self.reply(200, answer)


if __name__ == "__main__":
    if len(KEY) < 24:
        sys.exit("Set ZIGVEE_MCP_KEY to a key of at least 24 characters.")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    print(f"Zigvee MCP server on port {PORT}", flush=True)
    ThreadingHTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
