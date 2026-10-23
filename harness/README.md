# KehDo evaluation harness

Compares speech-to-text + cleanup setups on your own voice. Python 3, standard library only.

## Record clips
1. In the KehDo menu turn on **Record evaluation clips**.
2. For each line of `harness/script.tsv`, hold right Alt and read the `say` column aloud (including the ums).
3. Clips save to `harness/clips/` as `001.wav`, `002.wav`, ... in order. Missing ids are skipped.
4. Turn the menu option off when done.

## Run
```
python3 harness/run.py                      # all configs
python3 harness/run.py --configs turbo+qwen,turbo-raw
python3 harness/run.py --dry-run            # no network, outputs = expected (pipeline check)
python3 harness/run.py --selftest           # WER unit checks
```
Configs: `turbo+qwen`, `turbo-noprompt+qwen`, `v3+qwen`, `turbo+gptoss20b`, `turbo-raw`.
The Groq key comes from the Keychain (`com.tatavarthitarun.KehDo` / `groq-api-key`) and is never printed or saved.
Results land in `harness/results/<date-time>/` (`results.jsonl`, `report.md`), which is gitignored.
