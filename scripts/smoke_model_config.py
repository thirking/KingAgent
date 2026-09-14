#!/usr/bin/env python3
import json, os, re, tempfile, subprocess, sys

def apply_claude(model, home):
    path = os.path.join(home, ".claude", "settings.json")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    data = {}
    if os.path.exists(path):
        try:
            data = json.load(open(path)) or {}
        except Exception:
            data = {}
    data["model"] = model
    json.dump(data, open(path, "w"), indent=2)
    return json.load(open(path))["model"]

def apply_grok(model, home):
    path = os.path.join(home, ".grok", "config.toml")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    text = open(path).read() if os.path.exists(path) else ""
    if re.search(r"(?m)^\[models\]", text):
        def repl_section(m):
            body = m.group(0)
            if re.search(r"(?m)^default\s*=", body):
                body = re.sub(r"(?m)^default\s*=.*$", f'default = "{model}"', body, count=1)
            else:
                body = body.rstrip() + f'\ndefault = "{model}"\n'
            return body
        text = re.sub(r"(?ms)^\[models\].*?(?=^\[|\Z)", repl_section, text)
    else:
        if text and not text.endswith("\n"):
            text += "\n"
        text += f'\n[models]\ndefault = "{model}"\n'
    open(path, "w").write(text)
    # parse
    in_models = False
    current = None
    for line in text.splitlines():
        t = line.strip()
        if t.startswith("["):
            in_models = t == "[models]" or t.startswith("[models]")
            continue
        if in_models and t.startswith("default"):
            m = re.search(r'default\s*=\s*"([^"]+)"', t)
            if m:
                current = m.group(1)
    return current

def apply_codex(model, home):
    path = os.path.join(home, ".codex", "config.toml")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    text = open(path).read() if os.path.exists(path) else ""
    if re.search(r"(?m)^model\s*=", text):
        text = re.sub(r"(?m)^model\s*=.*$", f'model = "{model}"', text, count=1)
    else:
        if text and not text.endswith("\n"):
            text += "\n"
        text += f'\nmodel = "{model}"\n'
    open(path, "w").write(text)
    m = re.search(r'(?m)^model\s*=\s*"([^"]+)"', text)
    return m.group(1) if m else None

def main():
    with tempfile.TemporaryDirectory() as home:
        assert apply_claude("claude-sonnet-4-6", home) == "claude-sonnet-4-6"
        assert apply_grok("grok-4.6", home) == "grok-4.6"
        assert apply_grok("grok-4.5", home) == "grok-4.5"
        assert apply_codex("gpt-5.1-codex", home) == "gpt-5.1-codex"
        # preserve other fields
        p = os.path.join(home, ".claude", "settings.json")
        data = json.load(open(p))
        data["env"] = {"FOO": "1"}
        json.dump(data, open(p, "w"))
        apply_claude("opus", home)
        data = json.load(open(p))
        assert data["model"] == "opus"
        assert data["env"]["FOO"] == "1"
    print("model-config-smoke: OK")

    # parse real grok config if present
    path = os.path.expanduser("~/.grok/config.toml")
    if os.path.exists(path):
        text = open(path).read()
        in_models = False
        current = None
        for line in text.splitlines():
            t = line.strip()
            if t.startswith("["):
                in_models = t == "[models]" or t.startswith("[models]")
                continue
            if in_models and t.startswith("default"):
                m = re.search(r'default\s*=\s*"([^"]+)"', t)
                if m:
                    current = m.group(1)
        print("real grok default:", current)

    # parse agent line sample
    sample = json.dumps({
        "type": "assistant",
        "message": {
            "content": [
                {"type": "text", "text": "hello"},
                {"type": "tool_use", "name": "Bash", "input": {"cmd": "ls"}},
            ]
        },
    })
    print("sample assistant line ok:", "hello" in sample)

if __name__ == "__main__":
    main()
