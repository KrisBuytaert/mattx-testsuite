#!/usr/bin/env python3
# colibri-client.py ROUNDS [SOAK_MINUTES] -- fixed prompts against colibri's OpenAI-compatible endpoint (temperature 0),
# one line per answer: "R<round> P<i> tokens=N secs=S tps=T sha=H". With SOAK_MINUTES > 0 the three prompts are repeated
# until that time has passed ("SOAK" lines). Used by scripts/test-colibri.sh; runs on the node that hosts the gateway.
import json, time, hashlib, urllib.request, sys
URL = "http://127.0.0.1:8000/v1/chat/completions"
PROMPTS = ["Write a C function that reverses a singly linked list. Only code.",
           "Explain in three sentences what a page fault is.",
           "List the first 12 prime numbers separated by commas."]

MODEL = None
def model():
    global MODEL
    if MODEL is None:
        try:
            MODEL = json.load(urllib.request.urlopen("http://127.0.0.1:8000/v1/models", timeout=10))["data"][0]["id"]
        except Exception:
            MODEL = "colibri"
    return MODEL

def ask(p):
    body = json.dumps({"model": model(), "messages": [{"role": "user", "content": p}], "temperature": 0,
                       "max_tokens": 96}).encode()
    t = time.time()
    r = json.load(urllib.request.urlopen(urllib.request.Request(URL, body, {"Content-Type": "application/json"}), timeout=float(__import__("os").environ.get("COLI_TIMEOUT", "2400"))))
    dt = time.time() - t
    txt = r["choices"][0]["message"]["content"]
    n = r.get("usage", {}).get("completion_tokens", 0)
    return n, dt, hashlib.sha256(txt.encode()).hexdigest()[:12]

rounds = int(sys.argv[1]) if len(sys.argv) > 1 else 2
soak = float(sys.argv[2]) if len(sys.argv) > 2 else 0
for rnd in range(1, rounds + 1):
    for i, p in enumerate(PROMPTS):
        n, dt, h = ask(p)
        print("R%d P%d tokens=%d secs=%.1f tps=%.2f sha=%s" % (rnd, i, n, dt, n / dt if dt else 0, h), flush=True)
end = time.time() + soak * 60
k = 0
while time.time() < end:
    k += 1
    for i, p in enumerate(PROMPTS):
        n, dt, h = ask(p)
        print("SOAK%d P%d tokens=%d secs=%.1f tps=%.2f sha=%s" % (k, i, n, dt, n / dt if dt else 0, h), flush=True)
