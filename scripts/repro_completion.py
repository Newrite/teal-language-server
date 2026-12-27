#!/usr/bin/env python3
"""Exercise Teal completion and signature edits over ordinary LSP.

Run with a server command on a Lua environment that can load its dependencies:
    python scripts/repro_completion.py teal-language-server
    python scripts/repro_completion.py lua bin/teal-language-server
"""
import json
import queue
import subprocess
import sys
import tempfile
import threading
from pathlib import Path


class Client:
    def __init__(self, command, root, snippets):
        self.process = subprocess.Popen(command, cwd=root, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.message = queue.Queue()
        self.id = 0
        threading.Thread(target=self.read, daemon=True).start()
        capabilities = {}
        if snippets:
            capabilities["textDocument"] = {
                "completion": {"completionItem": {"snippetSupport": True}},
                "signatureHelp": {"signatureInformation": {
                    "activeParameterSupport": True,
                    "parameterInformation": {"labelOffsetSupport": True},
                }},
            }
        result = self.request("initialize", {"rootUri": root.as_uri(), "capabilities": capabilities})
        self.capabilities = result["capabilities"]
        self.send("initialized", {})

    def send(self, method, params, id_=None):
        message = {"jsonrpc": "2.0", "method": method, "params": params}
        if id_ is not None:
            message["id"] = id_
        body = json.dumps(message, ensure_ascii=False).encode("utf-8")
        self.process.stdin.write(f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body)
        self.process.stdin.flush()

    def read(self):
        stream = self.process.stdout
        while line := stream.readline():
            headers = {}
            while line not in (b"\r\n", b"\n", b""):
                key, value = line.split(b":", 1)
                headers[key.lower()] = value.strip()
                line = stream.readline()
            if b"content-length" in headers:
                self.message.put(json.loads(stream.read(int(headers[b"content-length"]))))
        self.message.put(None)

    def request(self, method, params):
        self.id += 1
        self.send(method, params, self.id)
        while True:
            result = self.message.get(timeout=15)
            assert result is not None, f"server exited during {method}"
            if result.get("id") == self.id:
                assert "error" not in result, result
                return result.get("result")

    def close(self):
        self.request("shutdown", None)
        self.send("exit", None)
        self.process.wait(timeout=5)


def unit_count(text):
    return len(text.encode("utf-16-le")) // 2


def offset(text, position):
    lines = text.splitlines(keepends=True)
    prefix = "".join(lines[:position["line"]])
    line = lines[position["line"]] if position["line"] < len(lines) else ""
    return len(prefix) + len(line.encode("utf-16-le")[:position["character"] * 2].decode("utf-16-le"))


def apply(source, edits):
    ranges = [(offset(source, e["range"]["start"]), offset(source, e["range"]["end"]), e["newText"])
              for e in edits]
    for begin, end, text in sorted(ranges, reverse=True):
        source = source[:begin] + text + source[end:]
    return source


def selected(result, name):
    return next(item for item in result["items"] if item["label"] == name)


def test(command, root, snippets):
    main = root / "main.tl"
    main.write_text("", encoding="utf-8")
    (root / "tlconfig.lua").write_text('return { include_dir = { "types", "features" } }\n', encoding="utf-8")
    for directory in ("types", "features", "features/ui/button", "features/ui/panel"):
        (root / directory).mkdir(exist_ok=True, parents=True)
    (root / "types/painter.d.tl").write_text(
        "local record Painter\n"
        "   --- Mixes a color.\n"
        "   mix: function(integer): integer\n"
        "   stamp: function(self, shape: string): integer\n"
        "end\n"
        "return Painter\n", encoding="utf-8")
    (root / "features/painter.tl").write_text("return { other = 1 }\n", encoding="utf-8")
    (root / "features/ui/button.d.tl").write_text("return { value = 2 }\n", encoding="utf-8")
    (root / "features/ui/button/init.tl").write_text("return { old = 1 }\n", encoding="utf-8")
    (root / "features/ui/panel/init.d.tl").write_text("return { value = 3 }\n", encoding="utf-8")
    (root / "types/math.d.tl").write_text("return { competing = 1 }\n", encoding="utf-8")
    (root / "types/other.tl").write_text("return { value = 1 }\n", encoding="utf-8")

    client = Client(command, root, snippets)
    uri = main.as_uri()
    document = {"uri": uri}
    version = 0

    def request(source, feature="completion"):
        nonlocal version
        before, after = source.split("|", 1)
        source = before + after
        pos = {"line": before.count("\n"), "character": unit_count(before.rsplit("\n", 1)[-1])}
        version += 1
        revision = dict(document, version=version)
        if version == 1:
            client.send("textDocument/didOpen", {"textDocument": dict(revision, languageId="teal", text=source)})
        else:
            client.send("textDocument/didChange", {"textDocument": revision, "contentChanges": [{"text": source}]})
        return source, client.request("textDocument/" + feature, {"textDocument": document, "position": pos})

    try:
        cap = client.capabilities
        assert cap["textDocumentSync"]["change"] == 1
        assert cap.get("positionEncoding", "utf-16") == "utf-16"
        for quote in ("'", '"'):
            source, result = request(f'local text = "😀é"\r\nlocal m = require({quote}pa|inter{quote})')
            item = selected(result, "painter")
            assert apply(source, [item["textEdit"]]) == source, item
            assert Path(item["data"]["modulePath"]) == root / "types/painter.d.tl", item
            assert not any(i["label"] == "math" for i in result["items"]), result
        source, result = request('local text = "😀é"; local m = require("p|ainter")')
        assert apply(source, [selected(result, "painter")["textEdit"]]) == source
        _, result = request('local m = require("ui/b|utton")')
        item = selected(result, "ui.button")
        assert Path(item["data"]["modulePath"]) == root / "features/ui/button.d.tl", item
        source, result = request("local m = require('ui/pa|nel')")
        item = selected(result, "ui.panel")
        assert Path(item["data"]["modulePath"]) == root / "features/ui/panel/init.d.tl", item
        assert apply(source, [item["textEdit"]]) == "local m = require('ui.panel')", item
        _, result = request('-- require("pa|inter")')
        assert result is None, result
        for unfinished in ("--[[\nmath.sq|", "--[=[\nmath.sq|",
                           "local s = [==[\nmath.sq|", 'local s = "math.sq|'):
            _, result = request(unfinished)
            assert result is None or not result["items"], unfinished
        for expression in ("--[=[\nmath.sq\n]=]\nlocal x = math.sq|",
                           'local s = [==[\nmath.sq\n]==]\nlocal x = 1 - math.sq|',
                           'local x = 1 - math.sq|'):
            _, result = request(expression)
            assert selected(result, "sqrt"), expression
        _, result = request('local x = obj.require("pa|inter")')
        assert result is None or not result["items"], result
        _, result = request("local m = |")
        assert result["isIncomplete"], result
        source, result = request('local o = require("other")\r\nlocal x = pa|inter')
        item = selected(result, "painter")
        assert Path(item["data"]["modulePath"]) == root / "types/painter.d.tl", item
        assert apply(source, [item["textEdit"], *item["additionalTextEdits"]]) == (
            'local o = require("other")\r\nlocal painter = require("painter")\r\nlocal x = painter'
        )
        _, result = request('local painter = 1\nlocal x = pa|')
        assert "additionalTextEdits" not in selected(result, "painter")
        _, result = request("if flag then print(painter) end\nlocal x = pa|")
        assert not any(i["label"] == "painter" and "additionalTextEdits" in i for i in result["items"])
        source, result = request(
            "local record Point\n   depth: integer\nend\n"
            'local text = "😀é"; local p: Point = { de| }'
        )
        item = selected(result, "depth")
        assert item["insertText"] == "depth = ", item
        assert apply(source, [item["textEdit"]]).endswith("{ depth =  }")
        source, result = request(
            "local record Point\n   depth: integer\nend\n"
            'local text = "😀é"; local p: Point = { de|p = 5 }'
        )
        item = selected(result, "depth")
        assert apply(source, [item["textEdit"]]).endswith("{ depth = 5 }")
        source, result = request('local enum Color\n "red"\n "blue"\nend\n'
                                 'local s = "😀é"; local c: Color = "re|ddish"')
        item = selected(result, "red")
        assert apply(source, [item["textEdit"]]).endswith('local c: Color = "red"')
        source, result = request('local m = require("painter"); local x = m.mi|x(1)')
        item = selected(result, "mix")
        assert item["textEdit"]["newText"] == "mix", item
        assert apply(source, [item["textEdit"]]) == source
        unresolved = item
        item = client.request("completionItem/resolve", item)
        assert "Mixes a color." in item["documentation"]["value"], item
        client.send("textDocument/didSave", {"textDocument": document, "text": "return 1"})
        result = client.request("textDocument/completion", {
            "textDocument": document, "position": {"line": 0, "character": 44},
        })
        assert selected(result, "mix"), result
        _, result = request('local m = require("painter"); local x = m.mi|')
        item = selected(result, "mix")
        assert client.request("completionItem/resolve", unresolved) == unresolved
        assert item["textEdit"]["newText"] == ("mix(${1:arg1})" if snippets else "mix"), item
        _, result = request('local m = require("painter"); local x = m:st|')
        item = selected(result, "stamp")
        assert item["textEdit"]["newText"] == ("stamp(${1:shape})" if snippets else "stamp"), item

        declarations = (
            "--- Combines two values.\n"
            "local function mix(left: {string:integer}, right: integer): integer return right end\n"
            "local function zero(): integer return 0 end\n"
            "local function variadic(head: integer, ...: integer): integer return head end\n"
            "local function identity<T>(value: T): T return value end\n"
        )
        for expr, name, snippet in (("ze|", "zero", "zero()"),
                                    ("va|", "variadic", "variadic(${1:head}, ${2:values})"),
                                    ("iden|", "identity", "identity(${1:value})")):
            _, result = request(declarations + "local x = " + expr)
            item = selected(result, name)
            assert item["textEdit"]["newText"] == (snippet if snippets else name), item
        _, result = request(declarations + "local x = mix({}, (zero() + |1))", "signatureHelp")
        signature = result["signatures"][0]
        assert result["activeParameter"] == 1, result
        assert signature["documentation"]["value"] == "Combines two values.", signature
        label = signature["parameters"][0]["label"]
        if snippets:
            assert signature["activeParameter"] == 1 and signature["label"][label[0]:label[1]] == "left: {string : integer}", signature
        else:
            assert "activeParameter" not in signature and label == "left: {string : integer}", signature
        _, result = request(declarations + "local x = mix({}, (zero(|) + 1))", "signatureHelp")
        assert result["signatures"][0]["label"] == "zero(): integer", result
        _, result = request('local m = require("painter"); local x = m:stamp(|"face")', "signatureHelp")
        signature = result["signatures"][0]
        assert result["activeParameter"] == 0 and signature["label"] == "m:stamp(shape: string): integer", result
        _, result = request(declarations + "local x = mix({}, (zero() + |1))", "signatureHelp")
        client.send("textDocument/didClose", {"textDocument": document})
        version = 0
        _, reopened = request(declarations + "local x = mix({}, (zero() + |1))", "signatureHelp")
        assert reopened == result, (reopened, result)
    finally:
        try:
            client.close()
        finally:
            if client.process.poll() is None:
                client.process.kill()
                client.process.wait(timeout=5)


if __name__ == "__main__":
    command = [str(Path(part).resolve()) if Path(part).exists() else part for part in sys.argv[1:]]
    if not command:
        raise SystemExit(__doc__)
    for snippets in (False, True):
        with tempfile.TemporaryDirectory(prefix="teal-completion-") as directory:
            test(command, Path(directory).resolve(), snippets)
            print(f"PASS UTF-16 full sync and completion (snippets={snippets})")
