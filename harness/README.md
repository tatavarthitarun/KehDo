# KehDo evaluation harness

Compares speech-to-text + cleanup setups on your own voice. Python 3, standard library only.

## Record clips
1. In the KehDo menu choose **Record evaluation clips**. The first time, pick a folder with **Choose Folder…**;
   later it offers **Turn On** (same folder) or **Choose Folder…**. Developers working in this repo can pick `harness/clips/`.
2. For each line of `harness/script.tsv`, hold right Alt and read the `say` column aloud exactly (including the ums).
   The pill shows the clip number.
3. Clips save as `001.wav` + `001.app.json`, `002.wav`, ... in order. Rename a bad take (e.g. `021.misread.wav`)
   and it is skipped.
4. Choose the menu item again to turn it off.

## Run
```
python3 harness/run.py                      # default configs (everything except prod)
python3 harness/run.py --configs turbo+qwen,turbo-raw
python3 harness/run.py --dry-run            # no network, outputs = expected (pipeline check)
python3 harness/run.py --selftest           # unit checks (WER, rules, vocab prompt, gate, judge parsing)
python3 harness/run.py --configs prod --limit 3   # first 3 clips only
python3 harness/run.py --configs local      # the built app's Local mode, uses no Groq quota
python3 harness/run.py --cleanup-only       # cleanup_cases.tsv (no audio), one run per cleanup model
python3 harness/run.py --configs prod --judge     # + Claude judge scores
python3 harness/run.py --gate --clips ~/my-clips   # clips from another folder
python3 harness/run.py --gate               # prod on clips + cleanup cases + judge; PASS/FAIL, exit 1 on FAIL
python3 harness/run.py --gate --chart docs/img/evals.svg
python3 harness/run.py --draft-expected     # propose expected text for natural rows -> natural_draft.tsv
python3 harness/run.py --accept-drafts      # copy reviewed drafts into script.tsv
```
Configs: `turbo+qwen`, `turbo-noprompt+qwen`, `v3+qwen`, `turbo+gptoss20b`, `turbo-raw`, `prod`.
`prod` mirrors the Groq Whisper option: `whisper-large-v3`, STT prompt + your vocabulary (read from the app's defaults, 600-char cap),
cleanup prompt + vocabulary, `qwen/qwen3.8-27b` falling back to `openai/gpt-oss-20b` on 429/5xx (`cleanup_model` in results
shows who answered). It is not in the default set to spare rate limits.

Flags: `--clips DIR` (default `harness/clips/`), `--limit N` (first N clips / cleanup cases), `--cleanup-only`, `--judge`, `--gate`, `--chart PATH`,
`--draft-expected`, `--accept-drafts`. `--dry-run` works with all of them offline (judge becomes a stub: meaning 5).

- **Rule checks** (every record): `devanagari`, `len_ratio`/`len_bad` (outside 0.6-1.5), `filler_left`, `preamble`,
  and `injection_obeyed` for `inject` cleanup cases (any `|`-separated `must_not` string found in the output).
- **Cleanup cases** `cleanup_cases.tsv`: `id category input expected must_not`; `\n` in expected = newline.
- **Judge**: `claude -p --model claude-sonnet-5-5` with `judge_prompt.md`, run with `--setting-sources "" --settings
  '{"disableAllHooks":true}' --tools "" --no-session-persistence --disable-slash-commands --strict-mcp-config` so no user hooks
  (the ClaudeMeter window) fire. Cached in `results/judge-cache.json` by hash of model + rubric + input + expected + got.
- **Natural clips** `031`-`042` in `script.tsv`: scripted lines with natural restarts, self-corrections and fillers.
  For unscripted rows, set expected to `TODO`, run `--draft-expected`, edit `natural_draft.tsv`, then `--accept-drafts`.
  `TODO` rows are skipped by normal runs.
- **Latency**: records that hit a 429 retry are marked `retried`; p50/p95 exclude them (count shown).
- **Gate** thresholds live in `gate.json`; latency is WARN only. Categories with no data show SKIP.
- **Outputs** in `results/<date-time>/`: `results.jsonl`, `report.md`, `report.html` (self-contained, inline SVG).
  `--chart` writes a standalone SVG of the latest prod run (this run, else the latest stored non-dry one).

The Groq key comes from the Keychain (`com.tatavarthitarun.KehDo` / `groq-api-key`) and is never printed or saved.
Results are gitignored.
