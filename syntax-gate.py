#!/usr/bin/env python3
"""推编译前语法门禁（DeepSeek 建议落地）：粘连+括号配平+顶格类型嵌套+print 残留，不过不推。

边界：本地无 Swift 工具链，这只是启发式扫描，不替代 CI 的 swiftc -frontend -parse 与 build/typecheck。
锚定脚本所在目录，任意 cwd 运行结果一致；扫不到文件直接 FAIL，禁止假绿。
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent
DIRS = ("Sources", "AetherKit", "FSKit", "Tests")
STICKY = re.compile(
    r"[A-Za-z0-9_\)\]]==|==[A-Za-z0-9_\(\[]"
    r"|[A-Za-z0-9_\)\]]!=|!=[A-Za-z0-9_\(\[]"
    r"|\b(guard|if|while|for|switch|return|throw|case|where|else|do|catch)[!?]"
)


def check_strings(name, s):
    """字符串词法扫描（run337 教训）：插值 \\(...) 内回到代码上下文，
    嵌套字符串须写裸引号 "--:--"，写 \\"--:--\\" 是 Unterminated string literal；
    旧扫描把整串跳过、把 \\" 当转义，假绿放行。另查单行串跨行/未终止。
    支持原始串 #"..."#、多行串、嵌套插值与块注释。返回 fail 数。"""
    fail = 0
    i, ln, n = 0, 1, len(s)
    # 帧: ("code",) / ("interp", 括号深度) / ("str", 井号数, 多行, 起始行)
    stack = [("code",)]
    while i < n:
        frame = stack[-1]
        c = s[i]
        if frame[0] == "str":
            _, hashes, multiline, start_ln = frame
            if c == "\n" and not multiline:
                print(f"{name}:{start_ln} 单行字符串未终止（跨行）")
                fail += 1
                stack.pop()
                ln += 1
                i += 1
                continue
            if c == "\\":
                j = i + 1
                while j < n and s[j] == "#":
                    j += 1
                if j - i - 1 == hashes and j < n:
                    if s[j] == "(":
                        stack.append(("interp", 1))
                        i = j + 1
                        continue
                    if s[j] == "\n":  # 多行串续行转义
                        ln += 1
                    i = j + 1  # 跳过转义字符（含 \\" \" \\( 以外形态）
                    continue
                i += 1  # 原始串内井号数不符的反斜杠是字面量
                continue
            if multiline:
                if s.startswith('"""' + "#" * hashes, i):
                    i += 3 + hashes
                    stack.pop()
                    continue
            elif c == '"' and s.startswith("#" * hashes, i + 1):
                i += 1 + hashes
                stack.pop()
                continue
            if c == "\n":
                ln += 1
            i += 1
            continue
        # code / interp 上下文
        if c == "\n":
            ln += 1
            i += 1
            continue
        if s.startswith("//", i):
            j = s.find("\n", i)
            i = n if j < 0 else j
            continue
        if s.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if s.startswith("/*", j):
                    depth += 1
                    j += 2
                elif s.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            ln += s[i:j].count("\n")
            i = j
            continue
        if c == "\\" and i + 1 < n and s[i + 1] == '"':
            print(f"{name}:{ln} 插值/代码内转义引号 \\\"（run337 同类，嵌套串须裸引号）")
            fail += 1
            i += 2
            continue
        m = re.match(r'(#*)("""|")', s[i:])
        if m:
            stack.append(("str", len(m.group(1)), m.group(2) == '"""', ln))
            i += len(m.group(0))
            continue
        if frame[0] == "interp":
            if c == "(":
                stack[-1] = ("interp", frame[1] + 1)
            elif c == ")":
                if frame[1] == 1:
                    stack.pop()
                else:
                    stack[-1] = ("interp", frame[1] - 1)
        i += 1
    for frame in stack[1:]:
        if frame[0] == "str":
            print(f"{name}:{frame[3]} 字符串未终止（EOF）")
            fail += 1
    return fail


def check_text(name, s):
    """返回 (fail 数, warning 数)，并打印命中行。"""
    fail = check_strings(name, s)
    warn = 0
    for n, line in enumerate(s.splitlines(), 1):
        code = line.split("//")[0]
        if STICKY.search(code) and '"' not in code and "function(" not in code:
            print(f"{name}:{n} 粘连 {line.strip()[:80]}")
            fail += 1
        if re.search(r"\bprint\s*\(", code):
            print(f"{name}:{n} print残留")
            fail += 1
    i, stack, ln = 0, [], 1
    top_decl = re.compile(
        r"(?:@\w+\s+)*(?:public\s+|private\s+|fileprivate\s+|internal\s+|open\s+|final\s+)*"
        r"(?:struct|enum|class|extension|actor|protocol)\b")
    while i < len(s):
        c = s[i]
        if (i == 0 or s[i - 1] == "\n") and top_decl.match(s, i):
            depth = sum(1 for ch, _ in stack if ch == "{")
            if depth > 0:
                print(f"{name}:{ln} 顶格类型声明嵌套 depth={depth} {s[i:s.find(chr(10), i)][:80]}")
                fail += 1
        if c == "\n":
            ln += 1
            i += 1
            continue
        if s.startswith("//", i):
            j = s.find("\n", i)
            i = len(s) if j < 0 else j
            continue
        if s.startswith("/*", i):  # Swift 块注释可嵌套
            depth, j = 1, i + 2
            while j < len(s) and depth:
                if s.startswith("/*", j):
                    depth += 1
                    j += 2
                elif s.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            ln += s[i:j].count("\n")
            i = j
            continue
        if s.startswith('"""', i):
            j = s.find('"""', i + 3)
            j = len(s) if j < 0 else j + 3
            ln += s[i:j].count("\n")
            i = j
            continue
        m = re.match(r'(#+)"', s[i:])
        if m:  # 原始字符串 #"..."# / ##"..."##
            end = '"' + m.group(1)
            j = s.find(end, i + len(m.group(0)))
            j = len(s) if j < 0 else j + len(end)
            ln += s[i:j].count("\n")
            i = j
            continue
        if c == '"':
            i += 1
            while i < len(s) and s[i] != '"':
                if s[i] == "\\":
                    i += 2
                    continue
                if s[i] == "\n":
                    ln += 1
                i += 1
            i += 1
            continue
        if c in "({[":
            stack.append((c, ln))
        elif c in ")}]":
            if stack and "({[".index(stack[-1][0]) == ")}]".index(c):
                stack.pop()
            else:
                print(f"{name}:{ln} 括号错配 {c}")
                fail += 1
                break
        i += 1
    if stack:
        print(f"{name} 未闭合{stack[-2:]}")
        fail += 1
    return fail, warn


# run340/run341 教训：三内核控制层同构复制（RexOverlay=Native/重封装 UI、
# AetherTrialView、FSPlayerTrialView，宿主 MerlinPlayerView），一家漏定义
# （setSpeed）本地 grep 只查一家就放行，CI 才报 cannot find in scope。
# 闭包门禁：同构函数名（≥2 家定义，或下列必查名）被某家调用却未在该家
# 定义 -> FAIL。注意门禁只验本地仓；远端选择性上传漂移（只传一家、
# 另两家定义未同步，run341 九处调用全缺定义）须发布用
# release-manifest.py remote 对账，三家文件同批传并核哈希。
PLAYER_UI = (
    ("RexOverlay", "Sources/RexOverlay.swift"),
    ("AetherTrialView", "AetherKit/AetherKit.swift"),
    ("FSPlayerTrialView", "FSKit/FSKit.swift"),
    ("MerlinPlayerView", "Sources/Views2.swift"),
)
CLOSURE_WATCH = {
    "setSpeed", "openPanel", "closePanel", "scheduleHide", "pokeControls",
    "togglePlay", "switchKernel", "glassButton", "textButton",
    "skipCapsule", "validNeedles", "fmt", "infoRow", "panelTitle",
    "panelView", "panelRow", "pollLoop",
}


def mask_code(s):
    """只留代码/插值内代码，注释与字符串字面量抹成空格（保行号）。"""
    out = list(s)
    i, n = 0, len(s)
    stack = [("code",)]
    while i < n:
        frame = stack[-1]
        c = s[i]
        if frame[0] == "str":
            _, hashes, multiline = frame
            if c != "\n":
                out[i] = " "
            if c == "\\":
                j = i + 1
                while j < n and s[j] == "#":
                    j += 1
                if j - i - 1 == hashes and j < n and s[j] == "(":
                    for k in range(i, j + 1):
                        out[k] = " "
                    stack.append(("interp", 1))
                    i = j + 1
                    continue
                if j < n and s[j] != "\n":
                    out[j] = " "
                i = j + 1 if j - i - 1 == hashes else i + 1
                continue
            if multiline:
                if s.startswith('"""' + "#" * hashes, i):
                    for k in range(i, i + 3 + hashes):
                        out[k] = " "
                    i += 3 + hashes
                    stack.pop()
                    continue
            elif c == '"' and s.startswith("#" * hashes, i + 1):
                for k in range(i, i + 1 + hashes):
                    out[k] = " "
                i += 1 + hashes
                stack.pop()
                continue
            if c == "\n" and not multiline:
                stack.pop()
            i += 1
            continue
        if s.startswith("//", i):
            j = s.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
            continue
        if s.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if s.startswith("/*", j):
                    depth += 1
                    j += 2
                elif s.startswith("*/", j):
                    depth -= 1
                    j += 2
                else:
                    j += 1
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
            continue
        m = re.match(r'(#*)("""|")', s[i:])
        if m:
            for k in range(i, i + len(m.group(0))):
                out[k] = " "
            stack.append(("str", len(m.group(1)), m.group(2) == '"""'))
            i += len(m.group(0))
            continue
        if frame[0] == "interp":
            if c == "(":
                stack[-1] = ("interp", frame[1] + 1)
            elif c == ")":
                if frame[1] == 1:
                    out[i] = " "
                    stack.pop()
                else:
                    stack[-1] = ("interp", frame[1] - 1)
        i += 1
    return "".join(out)


def type_body(masked, type_name):
    """返回 (body 文本, 起始行)；找不到返回 (None, 0)。"""
    m = re.search(r"\b(?:struct|class)\s+" + type_name + r"\b[^{]*\{", masked)
    if not m:
        return None, 0
    i, depth = m.end() - 1, 0
    for j in range(i, len(masked)):
        if masked[j] == "{":
            depth += 1
        elif masked[j] == "}":
            depth -= 1
            if depth == 0:
                return masked[i:j + 1], masked[:i].count("\n") + 1
    return None, 0


def check_closure(bodies):
    """bodies: {类型名: (文件, body, 起始行)}。返回 fail 数并打印缺口。"""
    defs, calls = {}, {}
    for type_name, (fname, body, start) in bodies.items():
        defs[type_name] = set(re.findall(r"\bfunc\s+([A-Za-z_]\w*)\s*\(", body))
        found = {}
        for m in re.finditer(r"(?<![\w.])([a-z][A-Za-z0-9_]*)\s*\(", body):
            if re.search(r"\bfunc\s+$", body[:m.start()]):
                continue
            found.setdefault(m.group(1), []).append(
                start + body[:m.start()].count("\n"))
        calls[type_name] = found
    isomorphic = set(CLOSURE_WATCH)
    for name in set().union(*defs.values()) if defs else set():
        if sum(name in d for d in defs.values()) >= 2:
            isomorphic.add(name)
    fail = 0
    for type_name, (fname, _body, _start) in bodies.items():
        for name in sorted(isomorphic & set(calls[type_name])):
            if name not in defs[type_name]:
                lines = ",".join(str(x) for x in calls[type_name][name])
                print(f"{fname} {type_name} 调用同构函数 {name} 未在本家定义"
                      f"（调用行 {lines}，run340/341 同类）")
                fail += 1
    return fail


def check_player_closure():
    bodies = {}
    for type_name, rel in PLAYER_UI:
        p = ROOT / rel
        if not p.exists():
            print(f"CLOSURE FAIL 缺文件 {rel}")
            return 1
        body, start = type_body(mask_code(p.read_text()), type_name)
        if body is None:
            print(f"CLOSURE FAIL {rel} 找不到类型 {type_name}")
            return 1
        bodies[type_name] = (rel, body, start)
    return check_closure(bodies)


def self_test():
    cases = [
        ("ok", 'let x = f(a: "\\(b) (") // ))) \n/* /* ) */ */\n', 0),
        ("missing-paren", "let x = f(a: 1\n", 1),
        ("mismatch", "let x = f(a: 1]\n", 1),
        ("sticky", "if a==b { }\n", 1),
        ("keyword-sticky", "guard!x else { return }\n", 1),
        ("nested-top", "struct A {\nstruct B { }\n}\n", 1),
        ("top-ok", "struct A { }\nstruct B { }\n", 0),
        ("print", 'print("x")\n', 1),
        # run337: 插值内嵌套串写转义引号 = Unterminated string literal，须 FAIL
        ("interp-escaped-quote", 'let x = "\\(a ? b : \\"--:--\\")"\n', 1),
        ("interp-nested-quote-ok", 'let x = "\\(a ? b : "--:--")"\n', 0),
        ("plain-escaped-quote-ok", 'let x = "{\\"k\\":1}"\n', 0),
        ("raw-string-ok", 'let x = #"a "b" \\d"#\n', 0),
        ("multiline-ok", 'let x = """\na "b" \\(c)\n"""\n', 0),
        ("unterminated", 'let x = "abc\n', 1),
        ("nested-interp-ok", 'let x = "\\(f("\\(g)"))"\n', 0),
    ]
    bad = 0
    for name, src, want_fail in cases:
        got, _ = check_text(f"selftest:{name}", src)
        ok = (got > 0) == (want_fail > 0)
        print(f"selftest {name}: {'OK' if ok else 'WRONG'} fail={got}")
        bad += 0 if ok else 1
    # run340/341: 同构函数一家调用未定义须 FAIL，三家齐定义须 PASS
    closure_cases = [
        ("closure-missing-setSpeed", {
            "RexOverlay": ("Rex.swift", "{ func f() { setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-ok", {
            "RexOverlay": ("Rex.swift",
                           "{ func setSpeed(_ o: Bool) { }"
                           " func f() { setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
        ("closure-string-not-call", {
            "RexOverlay": ("Rex.swift",
                           mask_code('{ let s = "setSpeed(false)" }'), 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
    ]
    for name, bodies, want_fail in closure_cases:
        got = check_closure(bodies)
        ok = (got > 0) == (want_fail > 0)
        print(f"selftest {name}: {'OK' if ok else 'WRONG'} fail={got}")
        bad += 0 if ok else 1
    print("SELFTEST", "FAIL" if bad else "PASS")
    return 1 if bad else 0


def main():
    if "--self-test" in sys.argv:
        return self_test()
    files = sorted(p for d in DIRS for p in (ROOT / d).rglob("*.swift"))
    if not files:
        print(f"GATE FAIL 0 files under {ROOT}（扫不到文件不算过）")
        return 2
    fail = warn = 0
    for p in files:
        f, w = check_text(str(p.relative_to(ROOT)), p.read_text())
        fail += f
        warn += w
    closure_fail = check_player_closure()
    print(f"CLOSURE {'FAIL' if closure_fail else 'PASS'} "
          f"types={len(PLAYER_UI)} fail={closure_fail}")
    fail += closure_fail
    print(f"GATE {'FAIL' if fail else 'PASS'} files={len(files)} fail={fail} warning={warn}")
    return 1 if fail else 0


if __name__ == "__main__":
    sys.exit(main())
