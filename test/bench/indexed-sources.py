#!/usr/bin/env python3
"""Opt-in live comparison of pmai source recall on synthetic code and HTML.

Run after make repl-build. Uses the selected agent's provider, model and effort,
with a fresh working directory, read-only tools and bounded turns per trial.
"""
import argparse
from collections import Counter
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import subprocess
import tempfile
import threading


def fixtures(directory):
    for name, definitions in {
        "Routes": {83: "// Archived Cinder export: stale99, region Oldport",
                   881: 'let cinderExport = Route(policy: "elm742", region: "Dovetail")'},
        "Policies": {1127: 'let elm742 = RetryRule(attempts: 7, delayMs: 813, exception: "mist318")'},
        "Regions": {703: 'let mist318 = Override(region: "Dovetail", delayMs: 2091) // delay only'},
    }.items():
        lines = [f'let {name.lower()}Entry{i} = Rule(zone: "sector{i}", key: "orbit{i}", delay: {i % 111})'
                 for i in range(1250)]
        for index, value in definitions.items():
            lines[index] = value
        (directory / (name + ".swift")).write_text("\n".join(lines) + "\n", encoding="utf-8")
    lines = [f"Section {i}. Harbor bulletin for berth {i}: cargo inspection takes {i % 150} minutes under schedule Coral."
             for i in range(1460)]
    lines[42] = "Archived Marigold ferry bicycle rule. Old option Rind77 reserved 42 spaces. Superseded."
    lines[709] = "Current Marigold ferry bicycle rule. Apply schedule Quill803 to tandems. See addendum Hazel115 for holidays."
    lines[1204] = "Quill803: A tandem consumes 3 slots. Standard departure capacity is 29 slots, including 5 staff slots."
    lines[1411] = "Hazel115: During holidays reduce the standard capacity by 6 slots. Staff allocation is unchanged."
    return ("<html><body>" + "".join(f"<p>{line}</p>" for line in lines) + "</body></html>").encode()


class Guide(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.end_headers()
        self.wfile.write(self.server.guide)


def trial(binary, workspace, config, prompt):
    with tempfile.TemporaryDirectory() as run:
        root = Path(run)
        state = root / "state"
        path = root / "config.json"
        path.write_text(json.dumps(config), encoding="utf-8")
        outcome = root / "outcome.json"
        result = subprocess.run(
            [binary, "--home", root, "--state", state, "--config", path,
             "--outcome-json", outcome, "--max-turns", "9",
             "--max-tool-calls", "12", "-q", prompt],
            cwd=workspace, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=180)
        if result.returncode:
            raise RuntimeError(result.stderr[-500:])
        chat, = state.glob("*.json")
        events = json.loads(chat.read_text(encoding="utf-8"))["diagnostics"]
        turns = [e["value"]["usage"] for e in events if e["kind"] == "model.response"]
        status = json.loads(outcome.read_text(encoding="utf-8"))
        return dict(turns=len(turns), calls=status["tool_calls"], stop=status["client_stop"],
                    tools=Counter(t["name"] for t in status["tool_results"]),
                    rolling=sum(e["kind"] == "context.rolling" for e in events),
                    input=sum(t["inputTokens"] for t in turns),
                    cached=sum(t.get("cachedTokens", 0) for t in turns),
                    peak=max(t["inputTokens"] for t in turns),
                    output=sum(t["outputTokens"] for t in turns), answer=result.stdout.strip())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--live", action="store_true", required=True, help="Allow real provider calls")
    parser.add_argument("--binary", type=Path, default=Path("MaiCore/.build/debug/pmai"))
    home = Path(os.environ.get("PMAI_HOME", Path.home() / ".pmai"))
    parser.add_argument("--config", type=Path, default=os.environ.get("PMAI_CONFIG", home / "config/config.json"))
    parser.add_argument("--proxy", action="store_true", help="Use the pmai tool proxy")
    parser.add_argument("--mode", choices=["off", "indexed", "both"], default="both")
    args = parser.parse_args()
    saved = json.loads(args.config.read_text(encoding="utf-8"))
    selected = next(a for a in saved["agents"] if a["id"] == saved["defaultAgent"])
    provider = next(p for p in saved["providers"] if p["id"] == selected["provider"])
    agent = dict(id="main", provider=provider["id"], model=selected["model"], context="rolling",
                 instructions="Use the supplied tools to verify answers. Be concise.",
                 subagentNames=[], toolGroupNames=[], toolPolicy=dict(automatic=False), useToolProxy=args.proxy,
                 autocompact=dict(tokens=0))
    config = dict(agents=[agent], defaultAgent="main", providers=[provider], toolsEnabled=True,
                  approvals=dict(mode="yolo"))
    with tempfile.TemporaryDirectory() as directory, HTTPServer(("127.0.0.1", 0), Guide) as server:
        server.guide = fixtures(Path(directory))
        threading.Thread(target=server.serve_forever, daemon=True).start()
        cases = {
            "files": (["files_read", "files_grep", "files_read_range"],
                      "Start by reading Routes.swift, Policies.swift and Regions.swift. Trace the active Cinder export. "
                      "Report policy, region, attempts, base delay, override key and effective delay in ms. Cite exact file and line numbers."),
            "web": (["web_fetch"], f"Use web_fetch on http://127.0.0.1:{server.server_port}/guide. "
                    "How many public tandem bicycles fit on a holiday Marigold ferry? Give the current schedule and "
                    "addendum IDs, all numbers used, and the calculation. Ignore archived rules."),
        }
        for window in (16384, 32768):
            for case, (tools, prompt) in cases.items():
                agent["toolNames"] = tools + ["context_recall"]
                for mode in ("off", "indexed"):
                    if args.mode not in ("both", mode):
                        continue
                    agent["options"] = dict(selected.get("options", {}), contextWindowTokens=window,
                                            indexedSources=mode == "indexed")
                    metrics = trial(args.binary.resolve(), directory, config, prompt)
                    print(json.dumps(dict(model=agent["model"], proxy=args.proxy, window=window, case=case, mode=mode,
                                          **metrics)), flush=True)
        server.shutdown()


if __name__ == "__main__":
    main()
