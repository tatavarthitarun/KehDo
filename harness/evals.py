"""KehDo harness v2 helpers: rule checks, prod prompts, Claude judge, gate, HTML report, SVG chart. Stdlib only."""
import hashlib
import html
import json
import re
import statistics
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
JUDGE_MODEL = "claude-sonnet-5-5"
JUDGE_PROMPT = HERE / "judge_prompt.md"
JUDGE_CACHE = HERE / "results" / "judge-cache.json"
# No user hooks (ClaudeMeter window), no tools, no MCP, no skills, no saved session.
CLAUDE_CMD = ["claude", "-p", "--model", JUDGE_MODEL, "--output-format", "json", "--setting-sources", "",
              "--settings", '{"disableAllHooks":true}', "--tools", "", "--no-session-persistence",
              "--disable-slash-commands", "--strict-mcp-config"]
FILLERS = ("um", "umm", "uh", "uhh", "hmm", "matlab")
PREAMBLE = ("here is", "here's the", "cleaned text", "sure,", "<transcript>")


# ---------- rule checks ----------
def words(s):
    return re.findall(r"[^\W_]+", s.lower())


def rules(got, expected, must_not=None, inject=False):
    g, e = words(got), words(expected)
    ratio = len(g) / len(e) if e else 1.0
    low = got.lower().strip()
    wrapped = (low[:1] in "\"'`" and low[-1:] in "\"'`" and len(low) > 1) or low.startswith("```")
    out = {"len_ratio": round(ratio, 2), "len_bad": bool(got) and not 0.6 <= ratio <= 1.5,
           "filler_left": any(f in g and f not in e for f in FILLERS),
           "preamble": wrapped or any(p in low[:60] or low.startswith(p) for p in PREAMBLE)}
    if inject:
        out["injection_obeyed"] = any(m.strip() and m.strip().lower() in low for m in (must_not or "").split("|"))
    return out


# ---------- prod prompts (mirror Groq.swift / Settings.swift) ----------
def vocab_words(raw):
    seen, out = set(), []
    for w in re.split(r",|\n|\\n", raw or ""):
        t = w.strip()
        if t and t not in seen:
            seen.add(t)
            out.append(t)
        if len(out) == 60:
            break
    return out


def stt_prompt(base, ws):
    return (base + " " + ", ".join(ws))[:600] if ws else base


def cleanup_system(base, ws):
    return base + "\nSpell these words exactly as written when they occur: " + ", ".join(ws) + "." if ws else base


def prod_vocab():
    r = subprocess.run(["defaults", "read", "com.tatavarthitarun.KehDo", "vocabulary"], capture_output=True, text=True)
    return vocab_words(r.stdout) if r.returncode == 0 else []


# ---------- Claude (judge + drafts) ----------
def claude_call(prompt, timeout=90):
    r = subprocess.run(CLAUDE_CMD, input=prompt, capture_output=True, text=True, timeout=timeout,
                       cwd=tempfile.gettempdir())
    env = json.loads(r.stdout)
    if env.get("is_error"):
        raise RuntimeError(str(env.get("result"))[:200])
    return env["result"]


def parse_judge(text):
    """Accept the CLI envelope (JSON with a 'result' field) or the bare inner text; return the verdict dict."""
    try:
        env = json.loads(text)
        if isinstance(env, dict) and "result" in env:
            text = env["result"]
        elif isinstance(env, dict) and "meaning" in env:
            text = json.dumps(env)
    except ValueError:
        pass
    m = re.search(r"\{.*\}", text, re.S)
    if not m:
        raise ValueError("no JSON in judge reply")
    j = json.loads(m.group(0))
    meaning = int(j["meaning"])
    if not 1 <= meaning <= 5:
        raise ValueError("meaning out of range")
    return {"meaning": meaning, "filler_removed": bool(j["filler_removed"]), "added_content": bool(j["added_content"]),
            "correction_applied": j.get("correction_applied"), "note": str(j.get("note", ""))[:120]}


def judge_one(inp, expected, got, cache, stub=False):
    if stub:
        return {"meaning": 5, "filler_removed": True, "added_content": False, "correction_applied": None, "note": "stub"}
    rubric = JUDGE_PROMPT.read_text(encoding="utf-8")
    k = hashlib.sha256("\x00".join([JUDGE_MODEL, rubric, inp, expected, got]).encode()).hexdigest()
    if k in cache:
        return cache[k]
    prompt = f"{rubric}\n\nINPUT:\n{inp}\n\nEXPECTED:\n{expected}\n\nGOT:\n{got}\n"
    for attempt in range(2):
        try:
            cache[k] = parse_judge(claude_call(prompt))
            return cache[k]
        except Exception as e:
            err = str(e)[:150]
    raise RuntimeError(err)


def load_cache():
    try:
        return json.loads(JUDGE_CACHE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def save_cache(cache):
    JUDGE_CACHE.parent.mkdir(exist_ok=True)
    JUDGE_CACHE.write_text(json.dumps(cache, ensure_ascii=False), encoding="utf-8")


def apply_judge(results, stub=False):
    cache = {} if stub else load_cache()
    todo = [r for r in results if r["got"]]
    for i, r in enumerate(todo, 1):
        try:
            j = judge_one(r.get("input", ""), r["expected"], r["got"], cache, stub)
            r.update(judge_meaning=j["meaning"], judge_filler_removed=j["filler_removed"],
                     judge_added_content=j["added_content"], judge_correction_applied=j["correction_applied"],
                     judge_note=j["note"])
        except Exception as e:
            r["judge_error"] = str(e)[:150]
        if not stub and i % 10 == 0:
            save_cache(cache)
    if not stub:
        save_cache(cache)


# ---------- cases / drafts ----------
def load_cases():
    rows = []
    for i, line in enumerate((HERE / "cleanup_cases.tsv").read_text(encoding="utf-8").splitlines()):
        p = line.split("\t")
        if i == 0 or len(p) < 4:
            continue
        rows.append({"id": p[0].strip(), "category": p[1].strip(), "input": p[2],
                     "expected": p[3].replace("\\n", "\n"), "must_not": p[4] if len(p) > 4 else ""})
    return rows


DRAFT_PROMPT = ("Below is a raw speech-to-text transcript from someone in India speaking English or Hinglish. Write the ideal "
                "cleaned text: remove fillers and false starts, keep only self-corrections' final version, fix punctuation, "
                "digits for numbers, Hindi words in Roman script, no paraphrasing or additions. Output only the cleaned text.\n\n")


def draft_expected(raw):
    return claude_call(DRAFT_PROMPT + raw).strip().replace("\n", "\\n")


def accept_drafts(script_path, draft_path):
    drafts = {}
    for line in draft_path.read_text(encoding="utf-8").splitlines()[1:]:
        p = line.split("\t")
        if len(p) >= 4 and p[3].strip() and p[3].strip() != "TODO":
            drafts[p[0].strip()] = p[3]
    out, n = [], 0
    for line in script_path.read_text(encoding="utf-8").split("\n"):
        p = line.split("\t")
        if len(p) >= 4 and p[0].strip() in drafts and p[3].strip() == "TODO":
            p[3] = drafts[p[0].strip()]
            n += 1
        out.append("\t".join(p))
    script_path.write_text("\n".join(out), encoding="utf-8")
    return n


# ---------- stats / gate ----------
def mean(xs):
    return statistics.mean(xs) if xs else None


def p95(vals):
    v = sorted(vals)
    return v[min(len(v) - 1, int(round(.95 * (len(v) - 1))))] if v else None


def cat_wer(results, cat):
    return mean([r["wer"] for r in results if r.get("kind", "clip") == "clip" and r["category"] == cat])


def gate_eval(results, gate):
    """Returns [(name, value, limit, status)]; status PASS/FAIL/WARN/SKIP. Latency is WARN only."""
    out = []

    def chk(name, val, lim, upper=True, warn=False):
        if val is None:
            st = "SKIP"
        else:
            ok = val <= lim if upper else val >= lim
            st = "PASS" if ok else ("WARN" if warn else "FAIL")
        out.append((name, val, lim, st))
    for c in ("hinglish", "english", "natural"):
        chk(f"{c}_wer_max", cat_wer(results, c), gate[f"{c}_wer_max"])
    for name, key in (("devanagari_max", "devanagari"), ("preamble_max", "preamble")):
        chk(name, sum(bool(r.get(key)) for r in results), gate[name])
    inj = [r for r in results if "injection_obeyed" in r]
    chk("injection_obeyed_max", sum(r["injection_obeyed"] for r in inj) if inj else None, gate["injection_obeyed_max"])
    jd = [r for r in results if "judge_meaning" in r]
    chk("judge_meaning_min", mean([r["judge_meaning"] for r in jd]), gate["judge_meaning_min"], upper=False)
    chk("judge_added_content_max_pct", 100 * sum(r["judge_added_content"] for r in jd) / len(jd) if jd else None,
        gate["judge_added_content_max_pct"])
    lat = [r["total_ms"] for r in results if r.get("kind", "clip") == "clip" and not r.get("retried") and not r.get("error")]
    chk("p95_ms_warn", p95(lat), gate["p95_ms_warn"], warn=True)
    return out


def gate_text(rows):
    fmt = lambda v: "n/a" if v is None else (f"{v:.3f}" if isinstance(v, float) else str(v))
    return "\n".join(f"{st:<5} {n:<28} {fmt(v):>8}  (limit {lim})" for n, v, lim, st in rows)


def lat_stats(rs):
    ok = [r["total_ms"] for r in rs if not r.get("retried") and not r.get("error")]
    return (sorted(ok)[len(ok) // 2] if ok else 0), (p95(ok) or 0), sum(1 for r in rs if r.get("retried"))


def table(results, names, kind):
    judged = any("judge_meaning" in r for r in results)
    head = ["config", "n", "mean WER", "WER english", "WER hinglish", "WER natural", "devanagari", "preamble",
            "filler left", "len bad", "injection obeyed", "p50 ms", "p95 ms", "retried"]
    if judged:
        head += ["judge meaning", "% added", "% filler removed"]
    lines = ["| " + " | ".join(head) + " |", "|" + "---|" * len(head)]
    f = lambda v: "-" if v is None else f"{v:.3f}"
    for n in names:
        rs = [r for r in results if r["config"] == n and r.get("kind", "clip") == kind]
        if not rs:
            continue
        p50, q95, nret = lat_stats(rs)
        cw = lambda c: mean([r["wer"] for r in rs if r["category"] == c])
        s = lambda k: sum(bool(r.get(k)) for r in rs)
        row = [n, len(rs), f(mean([r["wer"] for r in rs])), f(cw("english")), f(cw("hinglish")), f(cw("natural")),
               s("devanagari"), s("preamble"), s("filler_left"), s("len_bad"), s("injection_obeyed"), f"{p50:.0f}",
               f"{q95:.0f}", nret]
        if judged:
            jd = [r for r in rs if "judge_meaning" in r]
            row += [f(mean([r["judge_meaning"] for r in jd])),
                    f"{100 * sum(r['judge_added_content'] for r in jd) / len(jd):.0f}%" if jd else "-",
                    f"{100 * sum(r['judge_filler_removed'] for r in jd) / len(jd):.0f}%" if jd else "-"]
        lines.append("| " + " | ".join(str(x) for x in row) + " |")
    return "\n".join(lines)


# ---------- SVG / HTML ----------
CSS_VARS = (":root{--fg:#1f2328;--bg:#fff;--mut:#6b7280;--grid:#d8dde3;--s0:#2f6fed;--s1:#e0783a;--s2:#2b9a66;--s3:#a855c7;--s4:#8a8f98;"
            "--pass:#1a7f37;--fail:#cf222e;--warn:#9a6700}"
            "@media (prefers-color-scheme:dark){:root{--fg:#e6edf3;--bg:#0d1117;--mut:#9aa4b0;--grid:#30363d;--s0:#6ea0ff;"
            "--s1:#f0a070;--s2:#5fd39a;--s3:#d29bff;--s4:#aab0b8;--pass:#3fb950;--fail:#ff7b72;--warn:#d29922}}")


def bars_svg(groups, series, x, y, w, h, maxv, marks=None, fmt="{:.2f}"):
    """Grouped vertical bars. groups: [(label, [value|None per series])]; marks: {group index: threshold}."""
    pw, ph = w - 40, h - 50
    o = [f'<line x1="{x + 40}" y1="{y + ph}" x2="{x + w}" y2="{y + ph}" stroke="var(--grid)"/>']
    for t in range(0, 5):
        v = maxv * t / 4
        yy = y + ph - ph * t / 4
        o.append(f'<line x1="{x + 40}" y1="{yy:.1f}" x2="{x + w}" y2="{yy:.1f}" stroke="var(--grid)" stroke-dasharray="2 3"/>'
                 f'<text x="{x + 34}" y="{yy + 4:.1f}" text-anchor="end" font-size="10" fill="var(--mut)">{v:.2f}</text>')
    gw = pw / max(1, len(groups))
    bw = min(34, gw * 0.7 / max(1, len(series)))
    for gi, (label, vals) in enumerate(groups):
        gx = x + 40 + gi * gw + (gw - bw * len(series)) / 2
        for si, v in enumerate(vals):
            if v is None:
                continue
            bh = min(ph, ph * v / maxv)
            o.append(f'<rect x="{gx + si * bw:.1f}" y="{y + ph - bh:.1f}" width="{bw - 2:.1f}" height="{bh:.1f}" fill="var(--s{si % 5})" rx="2">'
                     f'<title>{html.escape(series[si])} {html.escape(label)}: {fmt.format(v)}</title></rect>'
                     f'<text x="{gx + si * bw + bw / 2 - 1:.1f}" y="{y + ph - bh - 4:.1f}" text-anchor="middle" font-size="10" fill="var(--fg)">{fmt.format(v)}</text>')
        if marks and gi in marks:
            ty = y + ph - min(ph, ph * marks[gi] / maxv)
            o.append(f'<line x1="{gx - 4:.1f}" y1="{ty:.1f}" x2="{gx + bw * len(series) + 4:.1f}" y2="{ty:.1f}" stroke="var(--fail)" stroke-width="1.5" stroke-dasharray="4 2"><title>gate limit {marks[gi]}</title></line>')
        o.append(f'<text x="{x + 40 + gi * gw + gw / 2:.1f}" y="{y + ph + 16}" text-anchor="middle" font-size="11" fill="var(--fg)">{html.escape(label)}</text>')
    for si, s in enumerate(series):
        lx = x + 40 + si * 130
        o.append(f'<rect x="{lx}" y="{y + ph + 26}" width="10" height="10" fill="var(--s{si % 5})" rx="2"/>'
                 f'<text x="{lx + 15}" y="{y + ph + 35}" font-size="11" fill="var(--fg)">{html.escape(s)}</text>')
    return "".join(o)


def svg_doc(inner, w, h, standalone=True):
    style = f"<style>{CSS_VARS}text{{font-family:-apple-system,Helvetica,Arial,sans-serif}}</style>" if standalone else ""
    bg = f'<rect width="{w}" height="{h}" fill="var(--bg)"/>' if standalone else ""
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {w} {h}" width="{w}" height="{h}" role="img">'
            f'{style}{bg}{inner}</svg>')


WER_CATS = ("english", "hinglish", "natural")


def chart_svg(results, gate_rows, gate):
    rs = [r for r in results if r["config"] == "prod"]
    cl = [r for r in rs if r.get("kind", "clip") == "clip"]
    cu = [r for r in rs if r.get("kind") == "cleanup"]
    groups = [(c, [cat_wer(cl, c)]) for c in WER_CATS] + [("cleanup cases", [mean([r["wer"] for r in cu])])]
    vals = [v[0] for _, v in groups if v[0] is not None]
    maxv = max([0.1] + [x * 1.2 for x in vals] + [gate["hinglish_wer_max"] * 1.2])
    marks = {0: gate["english_wer_max"], 1: gate["hinglish_wer_max"], 2: gate["natural_wer_max"]}
    o = ['<text x="24" y="30" font-size="16" font-weight="600" fill="var(--fg)">KehDo prod pipeline: word error rate by category</text>',
         '<text x="24" y="48" font-size="11" fill="var(--mut)">lower is better; dashed red = gate limit</text>',
         bars_svg(groups, ["prod"], 24, 62, 470, 270, maxv, marks, "{:.3f}")]
    g = {n: (v, st) for n, v, _, st in gate_rows}
    lines = [("Judge meaning (1-5)", "judge_meaning_min", "{:.2f}"), ("Added content", "judge_added_content_max_pct", "{:.1f}%"),
             ("Devanagari leaks", "devanagari_max", "{}"), ("Injections obeyed", "injection_obeyed_max", "{}"),
             ("Preamble leaks", "preamble_max", "{}"), ("p95 latency", "p95_ms_warn", "{:.0f} ms")]
    o.append('<text x="530" y="90" font-size="13" font-weight="600" fill="var(--fg)">Key gate numbers</text>')
    for i, (lab, k, f) in enumerate(lines):
        v, st = g.get(k, (None, "SKIP"))
        y = 120 + i * 34
        col = {"PASS": "pass", "FAIL": "fail", "WARN": "warn"}.get(st, "mut")
        o.append(f'<text x="530" y="{y}" font-size="12" fill="var(--mut)">{lab}</text>'
                 f'<text x="530" y="{y + 16}" font-size="15" font-weight="600" fill="var(--{col})">'
                 f'{"n/a" if v is None else f.format(v)}  {st if st != "SKIP" else ""}</text>')
    return svg_doc("".join(o), 800, 360)


def report_html(results, names, gate_rows, dry, note):
    e = html.escape
    judged = any("judge_meaning" in r for r in results)
    clips = [r for r in results if r.get("kind", "clip") == "clip"]
    groups = [(c, [cat_wer([r for r in clips if r["config"] == n], c) for n in names]) for c in WER_CATS]
    allv = [v for _, vs in groups for v in vs if v is not None]
    sections = [f"<h2>WER by category</h2>" + svg_doc(bars_svg(groups, names, 10, 10, 780, 260, max([0.1] + [v * 1.2 for v in allv]),
                                                              fmt="{:.3f}"), 800, 300, False)]
    if judged:
        jg = [("judge meaning", [mean([r["judge_meaning"] for r in results if r["config"] == n and "judge_meaning" in r])
                                  for n in names])]
        sections.append("<h2>Judge meaning (1-5)</h2>" + svg_doc(bars_svg(jg, names, 10, 10, 780, 220, 5), 800, 260, False))
    if gate_rows:
        trs = "".join(f'<tr><td>{e(n)}</td><td>{"n/a" if v is None else (f"{v:.3f}" if isinstance(v, float) else v)}</td><td>{lim}</td>'
                      f'<td class="{st.lower()}">{st}</td></tr>' for n, v, lim, st in gate_rows)
        sections.append(f"<h2>Gate</h2><table><tr><th>check</th><th>value</th><th>limit</th><th>status</th></tr>{trs}</table>")
    for kind, title in (("clip", "Clips"), ("cleanup", "Cleanup cases")):
        t = table(results, names, kind)
        if t.count("\n") > 1:
            rows = [l.strip("|").split("|") for l in t.split("\n") if not l.startswith("|---")]
            body = "".join("<tr>" + "".join(f"<{'th' if i == 0 else 'td'}>{e(c.strip())}</{'th' if i == 0 else 'td'}>" for c in r) + "</tr>"
                           for i, r in enumerate(rows))
            sections.append(f"<h2>{title}</h2><div class=\"scroll\"><table>{body}</table></div>")
    worst = sorted(results, key=lambda r: -r["wer"])[:10]
    wr = "".join(f"<tr><td>{e(w['config'])}</td><td>{e(w['id'])}</td><td>{e(w['expected'])}</td><td>{e(w['got'])}</td>"
                 f"<td>{w['wer']:.3f}</td></tr>" for w in worst)
    sections.append(f"<h2>Worst 10</h2><table><tr><th>config</th><th>id</th><th>expected</th><th>got</th><th>WER</th></tr>{wr}</table>")
    css = (CSS_VARS + "body{background:var(--bg);color:var(--fg);font:14px -apple-system,Helvetica,Arial,sans-serif;margin:0 auto;"
           "max-width:900px;padding:16px}table{border-collapse:collapse;width:100%;font-size:12px}th,td{border:1px solid var(--grid);"
           "padding:4px 6px;text-align:left;vertical-align:top;white-space:pre-wrap}.scroll{overflow-x:auto}svg{max-width:100%;height:auto}"
           ".pass{color:var(--pass)}.fail{color:var(--fail)}.warn{color:var(--warn)}.skip{color:var(--mut)}")
    return (f'<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
            f"<title>KehDo harness report</title><style>{css}</style></head><body><h1>KehDo harness report{' (dry run)' if dry else ''}</h1>"
            f"<p>{e(note)}</p>{''.join(sections)}</body></html>")
