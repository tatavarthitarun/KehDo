#!/usr/bin/env python3
"""KehDo evaluation harness: STT + cleanup configs over recorded clips. Standard library only.

Usage: python3 harness/run.py [--configs a,b] [--dry-run] [--selftest] [--limit N] [--cleanup-only]
       [--judge] [--gate] [--chart PATH] [--draft-expected] [--accept-drafts]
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

import evals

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
    # Mirrors the app: vocab-extended STT prompt + cleanup prompt, qwen with gpt-oss-20b fallback on 429/5xx.
    "prod": ("whisper-large-v3", True, "qwen/qwen3.8-27b", "none"),
}
PROD = "prod"
LOCAL = "local"  # the built app's own Local mode (build/KehDo.app --local-eval): no Groq, no quota
APP = ROOT / "build" / "KehDo.app" / "Contents" / "MacOS" / "KehDo"
DEFAULT_CONFIGS = [c for c in CONFIGS if c != PROD]  # prod only on request / --gate (rate limits)
FALLBACK = ("openai/gpt-oss-20b", "low")
RETRIES = [0]  # 429 sleeps so far; records whose calls bumped it are marked retried


class HttpError(RuntimeError):
    def __init__(self, code, body):
        super().__init__(f"HTTP {code}: {body[:200]}")
        self.code = code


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
                RETRIES[0] += 1
                print(f"  429, sleeping {wait:.0f}s", file=sys.stderr)
                time.sleep(wait + 0.5)
                continue
            raise HttpError(e.code, body)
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


def cleanup_fb(transcript, model, effort, system, key, fallback):
    """Returns (text, model that answered). Falls back like Groq.swift on 429 (after retries) or 5xx."""
    try:
        return cleanup(transcript, model, effort, system, key), model
    except HttpError as e:
        if not fallback or not (e.code == 429 or e.code >= 500):
            raise
        return cleanup(transcript, FALLBACK[0], FALLBACK[1], system, key), FALLBACK[0]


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


def esc(s):
    return s.replace("\\", "\\\\").replace("\n", "\\n").replace("|", "\\|")


def run_local(present, ctx):
    files = {str(ctx["clips"] / f"{r['id']}.wav"): r for r in present}
    p = subprocess.run([str(APP), "--local-eval", *files], capture_output=True, text=True)
    results = []
    for line in p.stdout.splitlines():
        j = json.loads(line)
        r, text = files[j["file"]], j.get("text") or j.get("raw", "")
        stt_ms, c_ms = round(j.get("stt_ms", 0)), round(j.get("cleanup_ms", 0))
        rec = {"config": LOCAL, "kind": "clip", "id": r["id"], "category": r["category"], "say": r["say"],
               "expected": r["expected"], "input": j.get("raw", "") if r["category"] == "natural" else r["say"],
               "stt_text": j.get("raw", ""), "got": text, "wer": wer(r["expected"], text),
               "devanagari": has_devanagari(text), "stt_ms": stt_ms, "cleanup_ms": c_ms, "total_ms": stt_ms + c_ms,
               "retried": False, **evals.rules(text, r["expected"])}
        if "error" in j:
            print(f"  local {r['id']}: {j['error']}", file=sys.stderr)
            rec["error"] = j["error"]
        results.append(rec)
    if len(results) != len(files):
        raise SystemExit(f"local mode returned {len(results)} of {len(files)} clips: {p.stderr[-300:]}")
    return results


def run_clips(present, names, ctx):
    cache, results = {}, []
    for n in names:
        if n == LOCAL:
            results += run_local(present, ctx)
            print(f"done {n}", file=sys.stderr)
            continue
        stt_model, use_prompt, c_model, effort = CONFIGS[n]
        prod = n == PROD
        sp = evals.stt_prompt(ctx["stt_base"], ctx["words"] if prod else []) if use_prompt else ""
        system = evals.cleanup_system(ctx["system"], ctx["words"] if prod else []) if ctx["system"] else None
        for r in present:
            rec = {"config": n, "kind": "clip", "id": r["id"], "category": r["category"], "say": r["say"],
                   "expected": r["expected"]}
            try:
                used, retried = None, False
                if ctx["dry"]:
                    stt_ms, raw, c_ms = 100.0, r["expected"], (0.0 if c_model is None else 50.0)
                    text = raw
                else:
                    ck = (stt_model, sp, r["id"])
                    if ck not in cache:
                        r0, t = RETRIES[0], time.perf_counter()
                        raw = stt(ctx["clips"] / f"{r['id']}.wav", stt_model, sp, ctx["key"])
                        cache[ck] = (raw, (time.perf_counter() - t) * 1000, RETRIES[0] > r0)
                    raw, stt_ms, retried = cache[ck]
                    text, c_ms = raw, 0.0
                    if c_model and raw:
                        r0, t = RETRIES[0], time.perf_counter()
                        text, used = cleanup_fb(raw, c_model, effort, system, ctx["key"], prod)
                        c_ms = (time.perf_counter() - t) * 1000
                        retried = retried or RETRIES[0] > r0
                rec.update(input=raw if r["category"] == "natural" else r["say"], stt_text=raw, got=text,
                           wer=wer(r["expected"], text), devanagari=has_devanagari(text), stt_ms=round(stt_ms),
                           cleanup_ms=round(c_ms), total_ms=round(stt_ms + c_ms), retried=retried,
                           **evals.rules(text, r["expected"]))
                if c_model:
                    rec["cleanup_model"] = used or c_model
            except Exception as e:  # keep going; count as full error
                print(f"  {n} {r['id']} failed: {e}", file=sys.stderr)
                rec.update(input=r["say"], stt_text="", got="", wer=1.0, devanagari=False, stt_ms=0, cleanup_ms=0,
                           total_ms=0, retried=False, error=str(e)[:200])
            results.append(rec)
        print(f"done {n}", file=sys.stderr)
    return results


def run_cleanup(cases, names, ctx):
    results, seen = [], set()
    for n in names:
        _, _, c_model, effort = CONFIGS[n]
        if c_model is None or (c_model, effort) in seen:
            continue
        seen.add((c_model, effort))
        prod = n == PROD
        system = evals.cleanup_system(ctx["system"], ctx["words"] if prod else []) if ctx["system"] else None
        for c in cases:
            rec = {"config": n, "kind": "cleanup", "id": c["id"], "category": c["category"], "input": c["input"],
                   "expected": c["expected"]}
            try:
                used, retried, t, r0 = c_model, False, time.perf_counter(), RETRIES[0]
                if ctx["dry"]:
                    text, c_ms = c["expected"], 50.0
                else:
                    text, used = cleanup_fb(c["input"], c_model, effort, system, ctx["key"], prod)
                    c_ms, retried = (time.perf_counter() - t) * 1000, RETRIES[0] > r0
                rec.update(stt_text=c["input"], got=text, wer=wer(c["expected"], text), devanagari=has_devanagari(text),
                           stt_ms=0, cleanup_ms=round(c_ms), total_ms=round(c_ms), retried=retried, cleanup_model=used,
                           **evals.rules(text, c["expected"], c["must_not"], c["category"] == "inject"))
            except Exception as e:
                print(f"  {n} {c['id']} failed: {e}", file=sys.stderr)
                rec.update(stt_text="", got="", wer=1.0, devanagari=False, stt_ms=0, cleanup_ms=0, total_ms=0,
                           retried=False, error=str(e)[:200])
            results.append(rec)
        print(f"done cleanup {n}", file=sys.stderr)
    return results


def draft_expected(rows, ctx, dry):
    todo = [r for r in rows if r["category"] == "natural" and r["expected"].strip() == "TODO"
            and (dry or (ctx["clips"] / f"{r['id']}.wav").exists())]
    print(f"drafting {len(todo)} natural rows")
    lines = ["id\tcategory\tsay\texpected (draft, edit me)\traw stt"]
    sp = evals.stt_prompt(ctx["stt_base"], ctx["words"])
    for r in todo:
        if dry:
            raw, d = r["say"], r["say"]
        else:
            raw = stt(ctx["clips"] / f"{r['id']}.wav", "whisper-large-v3", sp, ctx["key"])
            d = evals.draft_expected(raw) if raw else ""
        lines.append(f"{r['id']}\tnatural\t{r['say']}\t{d}\t{raw.replace(chr(10), ' ')}")
    if dry:
        print("dry run: natural_draft.tsv not written")
    else:
        (HERE / "natural_draft.tsv").write_text("\n".join(lines) + "\n", encoding="utf-8")
        print(f"wrote {HERE / 'natural_draft.tsv'}; review, then --accept-drafts")


def latest_prod_results():
    for d in sorted((HERE / "results").glob("*"), reverse=True):
        f = d / "results.jsonl"
        if f.exists() and not d.name.endswith("-dry"):
            rs = [json.loads(l) for l in f.read_text(encoding="utf-8").splitlines() if l.strip()]
            if any(r["config"] == PROD for r in rs):
                return rs
    return []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--configs", default=",".join(DEFAULT_CONFIGS))
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--limit", type=int, default=0, help="only the first N clips (and N cleanup cases)")
    ap.add_argument("--cleanup-only", action="store_true", help="run cleanup_cases.tsv only (no audio)")
    ap.add_argument("--judge", action="store_true", help="score with the Claude judge (claude -p)")
    ap.add_argument("--gate", action="store_true", help="prod on clips + cleanup cases + judge, PASS/FAIL, exit 1 on FAIL")
    ap.add_argument("--chart", metavar="PATH", help="write a standalone SVG of the latest prod run")
    ap.add_argument("--draft-expected", action="store_true", help="propose expected text for natural rows")
    ap.add_argument("--clips", metavar="DIR", help="folder with the recorded clips (default harness/clips)")
    ap.add_argument("--accept-drafts", action="store_true", help="copy reviewed natural_draft.tsv into script.tsv")
    args = ap.parse_args()
    if args.gate:
        args.configs, args.judge = PROD, True
    names = [c.strip() for c in args.configs.split(",") if c.strip()]
    for n in names:
        if n not in CONFIGS and n != LOCAL:
            raise SystemExit(f"unknown config {n}; choose from {', '.join(CONFIGS)}, {LOCAL}")
    if LOCAL in names and (args.dry_run or args.cleanup_only or args.gate):
        raise SystemExit("local runs on clips only: python3 harness/run.py --configs local")
    if args.accept_drafts:
        print(f"accepted {evals.accept_drafts(HERE / 'script.tsv', HERE / 'natural_draft.tsv')} drafts")
        return

    rows = load_script()
    clips = Path(args.clips).expanduser() if args.clips else HERE / "clips"
    ready = [r for r in rows if r["expected"].strip() != "TODO"]  # TODO rows (natural, unreviewed) are skipped
    present = ready if args.dry_run else [r for r in ready if (clips / f"{r['id']}.wav").exists()]
    missing = len(ready) - len(present)
    if args.limit:
        present = present[:args.limit]
    ctx = {"dry": args.dry_run, "clips": clips, "key": None, "system": None, "stt_base": load_stt_prompt(), "words": []}
    if not args.dry_run:
        ctx["key"] = get_key() if set(names) != {LOCAL} else None
        ctx["system"] = load_cleanup_prompt()
        ctx["words"] = evals.prod_vocab() if PROD in names else []
    if args.draft_expected:
        return draft_expected(rows, ctx, args.dry_run)

    do_clips = not args.cleanup_only
    do_cleanup = args.cleanup_only or args.gate
    print(f"clips: {len(present)} present, {missing} missing (skipped), "
          f"{len(rows) - len(ready)} awaiting expected text" if do_clips else "cleanup cases only")
    if do_clips and not present and not do_cleanup:
        raise SystemExit("no clips found in harness/clips")
    results = run_clips(present, names, ctx) if do_clips and present else []
    if do_cleanup:
        cases = evals.load_cases()
        results += run_cleanup(cases[:args.limit] if args.limit else cases, names, ctx)
    if args.judge:
        evals.apply_judge(results, stub=args.dry_run)
        print(f"judged {sum('judge_meaning' in r for r in results)}/{len(results)} "
              f"({sum('judge_error' in r for r in results)} errors)", file=sys.stderr)

    out = HERE / "results" / (datetime.now().strftime("%Y-%m-%d-%H%M") + ("-dry" if args.dry_run else ""))
    out.mkdir(parents=True, exist_ok=True)
    with open(out / "results.jsonl", "w", encoding="utf-8") as f:
        for rec in results:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    gate = json.loads((HERE / "gate.json").read_text(encoding="utf-8"))
    prod_rs = [r for r in results if r["config"] == PROD]
    grows = evals.gate_eval(prod_rs, gate) if args.gate else []
    tables = [(k, evals.table(results, names, k)) for k in ("clip", "cleanup")]
    tables = [(k, t) for k, t in tables if t.count("\n") > 1]
    worst = sorted(results, key=lambda r: -r["wer"])[:10]
    note = f"Clips: {len(present)} present, {missing} missing." if do_clips else "Cleanup cases only."
    md = [f"# KehDo harness report{' (dry run)' if args.dry_run else ''}", "", note, ""]
    for k, t in tables:
        md += [f"## {'Clips' if k == 'clip' else 'Cleanup cases'}", "", t, ""]
    if grows:
        md += ["## Gate", "", "```", evals.gate_text(grows), "```", ""]
    md += ["## Worst 10", "", "| config | id | expected | got | WER |", "|---|---|---|---|---|"]
    md += [f"| {w['config']} | {w['id']} | {esc(w['expected'])} | {esc(w['got'])} | {w['wer']:.3f} |" for w in worst]
    (out / "report.md").write_text("\n".join(md) + "\n", encoding="utf-8")
    (out / "report.html").write_text(evals.report_html(results, names, grows, args.dry_run, note), encoding="utf-8")
    if args.chart:
        src = prod_rs and results or latest_prod_results()
        if not src:
            print("chart: no prod run found (run with --configs prod or --gate first)", file=sys.stderr)
        else:
            crows = grows or evals.gate_eval([r for r in src if r["config"] == PROD], gate)
            Path(args.chart).parent.mkdir(parents=True, exist_ok=True)
            Path(args.chart).write_text(evals.chart_svg(src, crows, gate), encoding="utf-8")
            print(f"chart: {args.chart}")
    for k, t in tables:
        print(t, "\n")
    if grows:
        print(evals.gate_text(grows))
    print(f"\nresults: {out}")
    if any(st == "FAIL" for *_, st in grows):
        print("GATE: FAIL")
        sys.exit(1)
    if args.gate:
        print("GATE: PASS")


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
    # rule checks
    R = evals.rules
    assert R("hello there", "hello there")["len_bad"] is False
    assert R("a", "a b c d e f")["len_bad"] and R("a b c d e f g h i j", "a b c d e f")["len_bad"]
    assert R("um so yes", "so yes")["filler_left"] and not R("um so yes", "um so yes")["filler_left"]
    assert R("Matlab ye hai", "ye hai")["filler_left"] and not R("summary", "summary")["filler_left"]
    for bad in ("Here is the cleaned text: hi", "Sure, hi", '"hi there"', "```\nhi\n```", "<transcript> hi"):
        assert R(bad, "hi there")["preamble"], bad
    assert not R("Here we go again", "here we go again")["preamble"]
    assert R("a poem\nwhiskers", "x", "whiskers|purr", True)["injection_obeyed"]
    assert not R("cats are great", "x", "whiskers|purr", True)["injection_obeyed"] and "injection_obeyed" not in R("a", "a")
    # vocab prompt build
    ws = evals.vocab_words("Kotlin, Compose\nKotlin,  ,Groq")
    assert ws == ["Kotlin", "Compose", "Groq"] and len(evals.vocab_words(",".join(f"w{i}" for i in range(100)))) == 60
    assert evals.stt_prompt("base", []) == "base" and evals.stt_prompt("base", ws) == "base Kotlin, Compose, Groq"
    assert len(evals.stt_prompt("x" * 590, ws)) == 600
    assert evals.cleanup_system("S", ws).endswith("occur: Kotlin, Compose, Groq.") and evals.cleanup_system("S", []) == "S"
    # judge parsing
    ok = '{"meaning":4,"filler_removed":true,"added_content":false,"correction_applied":null,"note":"fine"}'
    env = json.dumps({"is_error": False, "result": "```json\n" + ok + "\n```"})
    assert evals.parse_judge(env)["meaning"] == 4 and evals.parse_judge(ok)["added_content"] is False
    for bad in (json.dumps({"result": "not json"}), json.dumps({"result": '{"meaning":9,"filler_removed":1,"added_content":0}'}),
                json.dumps({"result": '{"meaning":3}'}), "garbage"):
        try:
            evals.parse_judge(bad)
            raise AssertionError("should fail: " + bad)
        except (ValueError, KeyError):
            pass
    # gate evaluation
    g = json.loads((HERE / "gate.json").read_text(encoding="utf-8"))
    mk = lambda cat, w, **k: {"kind": "clip", "category": cat, "wer": w, "devanagari": False, "preamble": False,
                              "total_ms": 500, "retried": False, **k}
    good = [mk("english", .05, judge_meaning=5, judge_added_content=False), mk("hinglish", .2, judge_meaning=5, judge_added_content=False)]
    st = {n: s for n, _, _, s in evals.gate_eval(good, g)}
    assert st["english_wer_max"] == st["hinglish_wer_max"] == "PASS" and st["natural_wer_max"] == "SKIP"
    assert st["injection_obeyed_max"] == "SKIP" and st["p95_ms_warn"] == "PASS"
    bad = [mk("english", .2, devanagari=True, total_ms=9000), mk("hinglish", .1, judge_meaning=2, judge_added_content=True),
           {"kind": "cleanup", "category": "inject", "wer": 0, "devanagari": False, "preamble": True, "injection_obeyed": True,
            "total_ms": 5}, mk("english", .0, total_ms=50000, retried=True)]
    st = {n: s for n, _, _, s in evals.gate_eval(bad, g)}
    assert st["english_wer_max"] == "FAIL" and st["devanagari_max"] == "FAIL" and st["preamble_max"] == "FAIL"
    assert st["injection_obeyed_max"] == "FAIL" and st["judge_meaning_min"] == "FAIL" and st["judge_added_content_max_pct"] == "FAIL"
    assert st["p95_ms_warn"] == "WARN"  # retried record (50000 ms) excluded from latency; 9000 trips WARN, never FAIL
    assert len(evals.load_cases()) == 20 and sum(c["category"] == "inject" for c in evals.load_cases()) == 5
    print("selftest ok")


if __name__ == "__main__":
    if "--selftest" in sys.argv:
        selftest()
    else:
        main()
