"""用本地服务与临时 Python 桥接验证共享命令，不连接实际翻译服务。"""
import http.server
import json
import subprocess
import sys
import tempfile
import threading
from pathlib import Path


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path.endswith("/chat/completions"):
            assert self.headers["Authorization"] == "Bearer local-test"
            response = {"choices": [{"message": {"content": "你好"}}]}
        elif ":generateContent" in self.path:
            assert self.headers["x-goog-api-key"] == "local-test"
            response = {"candidates": [{"content": {"parts": [{"text": "你好"}]}}]}
        elif self.path.endswith("/v1/messages"):
            assert self.headers["x-api-key"] == "local-test"
            response = {"content": [{"type": "text", "text": "你好"}]}
        elif self.path.endswith("/v2/translate"):
            assert self.headers["Authorization"] == "DeepL-Auth-Key local-test"
            response = {"translations": [{"text": "你好"}]}
        else:
            self.send_error(404)
            return
        payload = json.dumps(response, ensure_ascii=False).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *args):
        pass


def run_command(binary, request):
    result = subprocess.run([binary], input=json.dumps(request), capture_output=True,
                            text=True, encoding="utf-8", timeout=20, check=True)
    return json.loads(result.stdout)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("用法：python provider_integration.py <ChatLingoSharedCommand 路径>")
    binary = str(Path(sys.argv[1]).resolve())
    server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        base = f"http://127.0.0.1:{server.server_port}"
        request = {"model": "test-model", "apiKey": "local-test", "text": "hello",
                   "sourceLanguage": "en", "targetLanguage": "zh-CN"}
        for provider, suffix in [("openai", "/v1"), ("gemini", "/v1beta"), ("claude", ""), ("deepl", "")]:
            result = run_command(binary, {**request, "provider": provider, "baseURL": base + suffix})
            assert result["text"] == "你好", (provider, result)
            assert result["provider"] == provider, (provider, result)
            assert result["latencyMs"] >= 0, (provider, result)
        with tempfile.TemporaryDirectory(prefix="chatlingo-argos-test-") as directory:
            bridge = Path(directory) / "bridge.py"
            bridge.write_text(
                "import json,sys\n"
                "assert sys.argv[1:] == ['translate','en','zh']\n"
                "assert sys.stdin.read() == 'hello'\n"
                "print(json.dumps({'ok':True,'translated_text':'你好','sentence_count':1,"
                "'translated_sentence_count':1,'all_segments_succeeded':True},ensure_ascii=False))\n",
                encoding="utf-8")
            result = run_command(binary, {**request, "provider": "argos", "baseURL": "",
                                          "pythonPath": sys.executable, "bridgePath": str(bridge)})
            assert result["text"] == "你好", result
            assert result["provider"] == "argos", result
            assert result["latencyMs"] >= 0, result
            result = run_command(binary, {**request, "provider": "argos", "baseURL": "",
                                          "pythonPath": sys.executable, "bridgePath": str(bridge) + ".missing"})
            assert "error" in result, result
        print("Shared command online and offline checks passed")
    finally:
        server.shutdown()
        server.server_close()


if __name__ == "__main__":
    main()
