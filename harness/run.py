#!/usr/bin/env python3
"""KehDo evaluation harness: STT + cleanup configs over recorded clips. Standard library only.

Usage: python3 harness/run.py [--configs a,b] [--dry-run] [--selftest]
The Groq key is read from the macOS Keychain and is never printed or written.
"""
import argparse
import json
import re
import statistics
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.request
import uuid
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
GROQ_SWIFT = ROOT / "Sources" / "Groq.swift"
BASE = "https://api.groq.com/openai/v1/"

# Pure romanization spelling variants only (same word, different spelling). Applied to BOTH
# expected and got after normalization, so spelling noise is not counted as an error.
# Never map words of different meaning (e.g. hain/hai stay distinct).
VARIANTS = {
    "thik": "theek", "tik": "theek",
    "nai": "nahi", "nahin": "nahi",
    "mai": "main",
    "hun": "hoon", "hu": "hoon",
    "kya": "kya",
    "jaaunga": "jaunga",
    "bhai": "bhai",
}

STT_FALLBACK_PROMPT = "Okay so kal ki meeting 5 baje hai, theek hai? Let's ship the Android build."

# name -> (stt_model, use_prompt, cleanup_model or None, reasoning_effort)
CONFIGS = {
    "turbo+qwen": ("whisper-large-v3-turbo", True, "qwen/qwen3.8-27b", "none"),
    "turbo-noprompt+qwen": ("whisper-large-v3-turbo", False, "qwen/qwen3.8-27b", "none"),
    "v3+qwen": ("whisper-large-v3", True, "qwen/qwen3.8-27b", "none"),
    "turbo+gptoss20b": ("whisper-large-v3-turbo", True, "openai/gpt-oss-20b", "low"),
    "turbo-raw": ("whisper-large-v3-turbo", True, None, None),
}


# ---------- text metrics ----------
def normalize(s):
    s = unicodedata.normalize("NFKC", s).lower()
    s = "".join(c if (c.isalnum() or c.isspace()) else " " for c in s)
    words = [VARIANTS.get(w, w) for w in s.split()]
    return words


def levenshtein(a, b):
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]


def wer(expected, got):
    e, g = normalize(expected), normalize(got)
    if not e:
        return 0.0 if not g else 1.0
    return levenshtein(e, g) / len(e)


def has_devanagari(s):
    return any("ऀ" <= c <= "ॿ" for c in s)


# ---------- prompt / key ----------
def load_cleanup_prompt():
    src = GROQ_SWIFT.read_text(encoding="utf-8")
    m = re.search(r'static let cleanup = """\n(.*?)\n\s*"""', src, re.S)
    if not m:
        raise SystemExit("could not parse Prompts.cleanup from Groq.swift")
    out = []
    join_next = False
    for line in m.group(1).split("\n"):
        line = line[4:] if line.startswith("    ") else line.lstrip()
        if join_next and out:
            out[-1] += line
        else:
            out.append(line)
        if out[-1].endswith("\\"):
            out[-1] = out[-1][:-1]
            join_next = True
        else:
            join_next = False
    return "\n".join(out)


def load_stt_prompt():
    m = re.search(r'var sttPrompt = "(.*?)"\n', GROQ_SWIFT.read_text(encoding="utf-8"))
    return m.group(1) if m else STT_FALLBACK_PROMPT


def get_key():
    r = subprocess.run(["security", "find-generic-password", "-s", "com.tatavarthitarun.KehDo",
                        "-a", "groq-api-key", "-w"], capture_output=True, text=True)
    if r.returncode != 0 or not r.stdout.strip():
        raise SystemExit("could not read Groq key from Keychain")
    return r.stdout.strip()


# ---------- HTTP ----------
def post(url, data, headers, key, tries=6):
    h = {"Authorization": "Bearer " + key, "User-Agent": "kehdo-harness/1.0", **headers}
    for attempt in range(tries):
        req = urllib.request.Request(url, data=data, headers=h, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                return json.loads(resp.read())
        except urllib.error.HTTPError as e:
            body = e.read().decode("utf-8", "replace")
            if e.code == 429 and attempt < tries - 1:
                ra = e.headers.get("retry-after")
                try:
                    wait = float(ra)
                except (TypeError, ValueError):
                    wait = min(2 ** attempt * 2, 60)
                print(f"  429, sleeping {wait:.0f}s", file=sys.stderr)
                time.sleep(wait + 0.5)
                continue
            raise RuntimeError(f"HTTP {e.code}: {body[:200]}")
        except (urllib.error.URLError, TimeoutError) as e:
            if attempt < tries - 1:
                time.sleep(2 ** attempt)
                continue
            raise RuntimeError(f"network: {e}")


def stt(wav_path, model, prompt, key):
    boundary = "kehdo-" + uuid.uuid4().hex
    body = bytearray()

    def field(n, v):
        body.extend(f'--{boundary}\r\nContent-Disposition: form-data; name="{n}"\r\n\r\n{v}\r\n'.encode())
    field("model", model)
    field("response_format", "json")
    field("temperature", "0")
    if prompt:
        field("prompt", prompt)
    body.extend(f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="clip.wav"\r\n'
                f'Content-Type: audio/wav\r\n\r\n'.encode())
    body.extend(wav_path.read_bytes())
    body.extend(f"\r\n--{boundary}--\r\n".encode())
    j = post(BASE + "audio/transcriptions", bytes(body),
             {"Content-Type": f"multipart/form-data; boundary={boundary}"}, key)
    return j["text"].strip()


def cleanup(transcript, model, effort, system, key):
    payload = {"model": model, "temperature": 0, "reasoning_effort": effort,
               "messages": [{"role": "system", "content": system},
                            {"role": "user", "content": f"<transcript>\n{transcript}\n</transcript>"}]}
    j = post(BASE + "chat/completions", json.dumps(payload).encode(),
             {"Content-Type": "application/json"}, key)
    return j["choices"][0]["message"]["content"].strip()


# ---------- run ----------
def load_script():
    rows = []
    for i, line in enumerate((HERE / "script.tsv").read_text(encoding="utf-8").splitlines()):
        if i == 0 or not line.strip():
            continue
        p = line.split("\t")
        if len(p) < 4:
            continue
        rows.append({"id": p[0].strip(), "category": p[1].strip(), "say": p[2],
                     "expected": p[3].replace("\\n", "\n")})
    return rows


def pct(vals, q):
    if not vals:
        return 0
    v = sorted(vals)
    return v[min(len(v) - 1, int(round(q * (len(v) - 1))))]


def summarize(results, names):
    lines = ["| config | n | mean WER | WER english | WER hinglish | % devanagari | p50 ms | p95 ms |",
             "|---|---|---|---|---|---|---|---|"]
    for n in names:
        rs = [r for r in results if r["config"] == n]
        if not rs:
            continue
        mean = lambda xs: statistics.mean(xs) if xs else float("nan")
        en = [r["wer"] for r in rs if r["category"] == "english"]
        hi = [r["wer"] for r in rs if r["category"] != "english"]
        tot = [r["total_ms"] for r in rs]
        lines.append(f"| {n} | {len(rs)} | {mean([r['wer'] for r in rs]):.3f} | {mean(en):.3f} | {mean(hi):.3f} | "
                     f"{100 * sum(r['devanagari'] for r in rs) / len(rs):.1f}% | {pct(tot, .5):.0f} | {pct(tot, .95):.0f} |")
    return "\n".join(lines)


def esc(s):
    return s.replace("\\", "\\\\").replace("\n", "\\n").replace("|", "\\|")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--configs", default=",".join(CONFIGS))
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    names = [c.strip() for c in args.configs.split(",") if c.strip()]
    for n in names:
        if n not in CONFIGS:
            raise SystemExit(f"unknown config {n}; choose from {', '.join(CONFIGS)}")

    rows = load_script()
    clips = HERE / "clips"
    present = [r for r in rows if (clips / f"{r['id']}.wav").exists()]
    if args.dry_run:
        present = rows
    print(f"clips: {len(present)} present, {len(rows) - len(present)} missing (skipped)")
    if not present:
        raise SystemExit("no clips found in harness/clips")

    key = system = None
    stt_prompt = load_stt_prompt()
    if not args.dry_run:
        key = get_key()
        system = load_cleanup_prompt()

    cache = {}
    results = []
    for n in names:
        stt_model, use_prompt, c_model, effort = CONFIGS[n]
        for r in present:
            rec = {"config": n, "id": r["id"], "category": r["category"], "expected": r["expected"]}
            try:
                if args.dry_run:
                    stt_ms, text, c_ms = 100.0, r["expected"], (0.0 if c_model is None else 50.0)
                else:
                    ck = (stt_model, use_prompt, r["id"])
                    if ck not in cache:
                        t = time.perf_counter()
                        raw = stt(clips / f"{r['id']}.wav", stt_model, stt_prompt if use_prompt else "", key)
                        cache[ck] = (raw, (time.perf_counter() - t) * 1000)
                    raw, stt_ms = cache[ck]
                    text, c_ms = raw, 0.0
                    if c_model and raw:
                        t = time.perf_counter()
                        text = cleanup(raw, c_model, effort, system, key)
                        c_ms = (time.perf_counter() - t) * 1000
                rec.update(stt_text=r["expected"] if args.dry_run else raw, got=text,
                           wer=wer(r["expected"], text), devanagari=has_devanagari(text),
                           stt_ms=round(stt_ms), cleanup_ms=round(c_ms), total_ms=round(stt_ms + c_ms))
            except Exception as e:  # keep going; count as full error
                print(f"  {n} {r['id']} failed: {e}", file=sys.stderr)
                rec.update(stt_text="", got="", wer=1.0, devanagari=False, stt_ms=0, cleanup_ms=0,
                           total_ms=0, error=str(e)[:200])
            results.append(rec)
        print(f"done {n}", file=sys.stderr)

    out = HERE / "results" / datetime.now().strftime("%Y-%m-%d-%H%M")
    out.mkdir(parents=True, exist_ok=True)
    with open(out / "results.jsonl", "w", encoding="utf-8") as f:
        for rec in results:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    table = summarize(results, names)
    worst = sorted(results, key=lambda r: -r["wer"])[:10]
    md = [f"# KehDo harness report{' (dry run)' if args.dry_run else ''}", "",
          f"Clips: {len(present)} present, {len(rows) - len(present)} missing.", "", table, "",
          "## Worst 10", "", "| config | id | expected | got | WER |", "|---|---|---|---|---|"]
    md += [f"| {w['config']} | {w['id']} | {esc(w['expected'])} | {esc(w['got'])} | {w['wer']:.3f} |" for w in worst]
    (out / "report.md").write_text("\n".join(md) + "\n", encoding="utf-8")
    print(table)
    print(f"\nresults: {out}")


def selftest():
    assert abs(wer("a b c", "a x c") - 1 / 3) < 1e-9
    assert wer("Theek hai!", "thik hai") == 0
    assert wer("Hello, world.", "hello world") == 0
    assert wer("line one\nline two", "line one line two") == 0
    assert wer("a b", "") == 1.0
    assert wer("a b c d", "a b") == 0.5
    assert wer("mai hun", "main hoon") == 0
    assert wer("hain", "hai") == 1.0
    assert has_devanagari("मैं ok") and not has_devanagari("main ok")
    p = load_cleanup_prompt()
    assert p.startswith("You clean up dictated text.") and "\\" not in p and "Output only the cleaned text" in p
    assert "from someone in India speaking English" in p
    print("selftest ok")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    else:
        main()
