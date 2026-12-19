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


def check_text(name, s):
    """返回 (fail 数, warning 数)，并打印命中行。"""
    fail = warn = 0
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
    ]
    bad = 0
    for name, src, want_fail in cases:
        got, _ = check_text(f"selftest:{name}", src)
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
    print(f"GATE {'FAIL' if fail else 'PASS'} files={len(files)} fail={fail} warning={warn}")
    return 1 if fail else 0


if __name__ == "__main__":
    sys.exit(main())
