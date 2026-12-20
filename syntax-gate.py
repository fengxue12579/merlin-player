#!/usr/bin/env python3
"""推编译前语法门禁（DeepSeek 建议落地）：粘连+括号配平+顶格类型嵌套+print 残留，不过不推。

边界：本地无 Swift 工具链，这只是启发式扫描，不替代 CI 的 swiftc -frontend -parse 与 build/typecheck。
锚定脚本所在目录，任意 cwd 运行结果一致；扫不到文件直接 FAIL，禁止假绿。
"""
import bisect
import functools
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent
DIRS = ("Sources", "AetherKit", "FSKit", "WidgetKit", "Tests")
# 性能（2026-12-20）：逐字扫描禁用 re.match(pat, s[i:])——切片复制余串
# 使每文件 O(n^2)（Views2 单次 mask_code 约 5s、全门禁 >4 分钟退化）。
# 预编译 + match(s, i) 零拷贝，匹配语义不变。
_STR_OPEN = re.compile(r'(#*)("""|")')
_RAW_OPEN = re.compile(r'(#+)"')


def _line_starts(s):
    """行首偏移表，配合 bisect 把 masked[:pos].count 的 O(n) 降为 O(log n)。"""
    return [0] + [m.end() for m in re.finditer("\n", s)]


def _line_at(starts, pos):
    return bisect.bisect_right(starts, pos)


# 粘连（2026-12-20 13:19 补强同类等价写法）：==/!= 右侧贴
# .member/$0/-1/!y、中文标识符两侧（\w 含汉字）、&&/||、
# 复合赋值与普通赋值贴边——全仓 masked 实测存量 0，不误报。
# 字符串/注释已抹除：串旁粘连（"x"==.a 抹除后 ==.a）仍命中，
# 串内/注释内粘连不报。?. 与 .../..< / -> 是惯用写法不查。
STICKY = re.compile(
    r"[\w\)\]]==|==[\w\(\[.$!-]"
    r"|[\w\)\]]!=|!=[\w\(\[.$!-]"
    r"|[\w\)\]]&&|&&[\w\(\[!]"
    r"|[\w\)\]]\|\||\|\|[\w\(\[!]"
    r"|[\w\)\]](?:\+=|-=|\*=|/=|%=)"
    r"|(?:\+=|-=|\*=|/=|%=)[\w\(\[.$!-]"
    r"|[\w\)\]]=(?![=>])"
    r"|(?<![=!<>+\-*/%&|^])=[\w\(\[.$!-]"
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
        if c == "/" and s.startswith("//", i):
            j = s.find("\n", i)
            i = n if j < 0 else j
            continue
        if c == "/" and s.startswith("/*", i):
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
            if depth:
                print(f"{name}:{ln} 块注释未终止（EOF，嵌套深度 {depth}）")
                fail += 1
            ln += s[i:j].count("\n")
            i = j
            continue
        if c == "\\" and i + 1 < n and s[i + 1] == '"':
            print(f"{name}:{ln} 插值/代码内转义引号 \\\"（run337 同类，嵌套串须裸引号）")
            fail += 1
            i += 2
            continue
        m = _STR_OPEN.match(s, i) if c in '"#' else None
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


def check_extension_stored(name, s):
    """run347 停线实锤：extension 不许存属性，static let 亦然
    （App.swift extension Theme { static let surfaceMuted } 本地真错，
    旧门禁全漏）。计算属性（var x: T { ... }）合法不报。
    2026-12-20 补强：public extension、@属性修饰、无初值声明、
    = 在行尾、元组解构；13:19 同类残留：extension 同行存属性
    （旧版按行深度判，同行 { var x = 1 } 全漏）、unowned/
    nonisolated/package 修饰、只有 willSet/didSet 的观察器存属性
    （无 get/set 不是计算属性）、属性参数嵌套括号。
    改按 { } ; 分段扫 extension 体，段深度=1 才判声明。"""
    masked = mask_code(s)
    starts = _line_starts(masked)
    fail = 0
    decl_head = (
        r"\s*(?:@\w+(?:\((?:[^()]|\([^()]*\))*\))?\s+)*"
        r"(?:public\s+|private(?:\(set\))?\s+|fileprivate\s+|"
        r"internal\s+|package\s+|final\s+|static\s+|class\s+|"
        r"weak\s+|unowned\s+|nonisolated\s+|lazy\s+|override\s+)*"
        r"(?:let|var)\s+(?:[A-Za-z_]\w*|\([^)]*\))\s*")
    for m in re.finditer(
            r"(?m)^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
            r"(?:public\s+|private\s+|fileprivate\s+|internal\s+|"
            r"package\s+|open\s+|final\s+)*extension\s+"
            r"([A-Za-z_][\w.]*)[^{]*\{",
            masked):
        i = j = m.end() - 1
        depth = 0
        while j < len(masked):
            if masked[j] == "{":
                depth += 1
            elif masked[j] == "}":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        # 分段：(段文本, 段首深度, 结束定界符, 段首行)
        segs, depth, seg_start = [], 0, i
        line = _line_at(starts, i)
        seg_line = line
        for k in range(i, min(j + 1, len(masked))):
            ch = masked[k]
            if ch == "\n":
                line += 1
            elif ch in "{};":
                segs.append((masked[seg_start:k], depth, ch, seg_line))
                depth += (ch == "{") - (ch == "}")
                seg_start, seg_line = k + 1, line
        for idx, (text, d, delim, seg_ln) in enumerate(segs):
            if d != 1:
                continue
            dm = re.match(decl_head, text)
            if not dm:
                continue
            rest = text[dm.end():]
            stored = False
            if re.search(r"(?<![=!<>+\-*/%&|^])=(?![=>])", rest):
                stored = True  # 有初值（含 = 行尾/跨行、观察器带初值）
            elif delim == "{":
                # 无初值带体：get/set 或隐式 getter 为计算属性；
                # 只有 willSet/didSet 是观察器存属性，extension 不许
                heads = []
                for text2, d2, _delim2, _ln2 in segs[idx + 1:]:
                    if d2 < 2:
                        break
                    if d2 == 2 and text2.strip():
                        heads.append(text2.strip().split()[0])
                stored = any(h in ("willSet", "didSet") for h in heads) \
                    and not any(h in ("get", "set") for h in heads)
            elif delim in ";}":
                stored = True  # 无初值无体声明
            if stored:
                print(f"{name}:{seg_ln + text[:dm.end()].count(chr(10))} "
                      f"extension {m.group(1)} 存属性"
                      f"（extension 不许存属性，改计算属性）"
                      f"{text.strip()[:80]}")
                fail += 1
    return fail


def check_body_span(name, s):
    """run340/run347 教训：View body 整链过长 type-check 超时。
    >260 行 FAIL 须拆 @ViewBuilder 分支，>170 行 WARN。返回 (fail, warn)。"""
    masked = mask_code(s)
    starts = _line_starts(masked)
    fail = warn = 0
    for m in re.finditer(r"\bvar\s+body\s*:\s*some\s+View\s*\{", masked):
        i, depth, j = m.end() - 1, 0, m.end() - 1
        while j < len(masked):
            if masked[j] == "{":
                depth += 1
            elif masked[j] == "}":
                depth -= 1
                if depth == 0:
                    break
            j += 1
        span = masked[i:j].count("\n")
        ln = _line_at(starts, m.start())
        if span > 260:
            print(f"{name}:{ln} body 跨度 {span} 行 >260（type-check 超时风险，拆分支）")
            fail += 1
        elif span > 170:
            print(f"{name}:{ln} body 跨度 {span} 行 >170（WARN，type-check 风险）")
            warn += 1
    return fail, warn


def check_run347(name, s):
    """run347 annotation 五类本地真错（旧门禁全漏，CI exit65 才报）：
    ①重复赋值 `= nil = nil`（Views2:3410，Swift 赋值非表达式、字面量不可变）
    ②同作用域重复声明 `var text` 后再 `var text = text`（RemuxRoute:189）
    ③let 赋值：`if let loadError` 影子绑定内 `loadError = nil`（Person:90，
      绑定的 let 盖住 @State，赋值打在常量上）
    ④多传参：`.frame(width:maxHeight:)` 混两种重载标签（LibraryGrid:1271）
    ⑤未声明变量：`$qualityTab` 本类型无声明（Cat:1400，复制 QualityTabBar
      接线漏带 @State）
    启发式边界：作用域按花括号帧近似（switch case 重置帧、条件 let 绑定
    挂分支帧、guard let 挂当前帧、无初值 let 允分支定值不报）；
    $绑定按顶层类型段（extension 同名合并）查声明。"""
    masked = mask_code(s)
    starts = _line_starts(masked)
    fail = 0
    # ① 链式/重复赋值扫描（Swift 赋值非表达式，一条语句两个
    # 赋值必错）。2026-12-20 补强后旧正则只认简单后缀形态，
    # 13:19 同类残留全漏：x = (y = 1)、x = a + b = 1、
    # x = f(g()) = 1、x = a[b[0]] = 1、三元分支赋值、复合赋值
    # 链 x = y += 1 / x += y = 1、跨行 x =\n y = 1 与 x = y\n = 1。
    # 改语句级扫描：花括号压栈隔离闭包/分支体，逗号只清同层及
    # 更深括号层的赋值（多绑定/默认参数/捕获列表合法），
    # 分号与非续行换行清当前语句；==/!=/>=/<= 是比较不计。
    # contexts: 每层花括号 [进入时括号深度, 已见赋值括号深度表]；
    # 括号深度须相对本层计——闭包写在调用括号内时语句换行仍是
    # 语句边界（旧版全局深度>0 不重置，闭包内连续赋值全误报）。
    contexts = [[0, []]]
    raw_lines = s.split("\n")
    bracket = 0
    line_no = 1
    prev_nonspace = ""
    i = 0
    while i < len(masked):
        ch = masked[i]
        if ch == "\n":
            j = i + 1
            while j < len(masked) and masked[j] in " \t":
                j += 1
            nxt = masked[j] if j < len(masked) else ""
            # 字符串/注释抹成空格：var k = "s" 抹除后行尾只剩 =，
            # 与真续行 var k =\n 区分靠原始行尾字符（引号/注释
            # 文本结尾不是运算符即语句已完）
            raw_tail = raw_lines[line_no - 1].rstrip()
            raw_prev = raw_tail[-1] if raw_tail else ""
            if bracket == contexts[-1][0] \
                    and not (prev_nonspace in "=+-*/%&|^<>?:,."
                             and raw_prev in "=+-*/%&|^<>?:,./") \
                    and nxt not in "=.)]}?:+-*/%&|^<>":
                contexts[-1][1] = []
            line_no += 1
            i += 1
            continue
        if ch in "([": bracket += 1
        elif ch in ")]":
            bracket = max(bracket - 1, 0)
            if ch == "]" and re.match(r"\s+in\b", masked[i + 1:]):
                # 闭包捕获列表 [x = y] in：捕获赋值不是语句赋值，
                # 清掉括号层内赋值，体内赋值另计
                contexts[-1][1] = [d for d in contexts[-1][1]
                                   if d <= bracket]
        elif ch == "{": contexts.append([bracket, []])
        elif ch == "}":
            if len(contexts) > 1:
                contexts.pop()
        elif ch == ";":
            contexts[-1][1] = []
        elif ch == ",":
            contexts[-1][1] = [d for d in contexts[-1][1] if d < bracket]
        elif ch == "e" and prev_nonspace == "}" \
                and masked.startswith("else", i) \
                and not (i + 4 < len(masked)
                         and (masked[i + 4].isalnum()
                              or masked[i + 4] == "_")):
            # } else if let y = ...：上一条件赋值不带进 else 条件
            contexts[-1][1] = []
        elif ch == "=":
            prev = masked[i - 1] if i else ""
            nxt = masked[i + 1] if i + 1 < len(masked) else ""
            if nxt == "=":  # == / === 比较
                i += 3 if masked[i:i + 3] == "===" else 2
                prev_nonspace = "="
                continue
            if prev not in "!<>":  # !=/>=/<= 比较；其余赋值/复合赋值
                if contexts[-1][1]:
                    print(f"{name}:{line_no} 链式/重复赋值"
                          f"（run347 同类，删多余 = …）")
                    fail += 1
                    contexts[-1][1] = []
                else:
                    contexts[-1][1].append(bracket)
        if not ch.isspace():
            prev_nonspace = ch
        i += 1
    # ②③ 作用域帧：重复声明 + let 赋值。13:19 同类残留：旧版
    # 按行判帧，同行嵌套（if a { var x; var x }、enum A { static
    # let m; static let m }、开行声明 func f() { var x）全漏，
    # for/闭包参数/catch 绑定赋值、元组赋值打 let、$0 赋值亦漏。
    # 改按 { } ; 分段逐段进出帧，条件绑定挂分支帧、guard 绑定
    # else 块内影子为 var（指外层）、出 else 块才在当前帧生效。
    decl_re = re.compile(
        r"(?:^|;)\s*(?:@\w+(?:\([^)]*\))?\s+)*"
        r"(?:public\s+|private(?:\(set\))?\s+|fileprivate\s+|"
        r"internal\s+|package\s+|open\s+|final\s+|static\s+|"
        r"class\s+|weak\s+|unowned\s+|nonisolated\s+|lazy\s+|"
        r"override\s+|mutating\s+)*(let|var)\s+"
        r"(\([^)]*\)|[A-Za-z_]\w*)")

    def binding_names(text):
        """条件绑定名：let x / let (a, b) / case let x? /
        .some(let x) / let .some(x)。"""
        names = re.findall(r"\blet\s+([A-Za-z_]\w*)", text)
        for tm in re.finditer(r"\blet\s+\(([^)]*)\)", text):
            names += [x.strip() for x in tm.group(1).split(",")
                      if re.fullmatch(r"[A-Za-z_]\w*", x.strip())]
        for tm in re.finditer(
                r"\blet\s+\.[A-Za-z_]\w*\(([^)]*)\)", text):
            names += [x.strip() for x in tm.group(1).split(",")
                      if re.fullmatch(r"[A-Za-z_]\w*", x.strip())]
        return names

    def pattern_binding_names(text):
        """switch/for case 模式绑定：let x、.a(let x)、let .a(x, y)。"""
        names = binding_names(text)
        return names

    def decl_bindings(seg):
        """一段内声明绑定 [(名, 有效kind, 名位置)]：段首与 ; 后声明、
        多绑定 let a = 1, b = 2、元组 let (a, b) = ...。
        无初值 let（let x: T）允分支定值，eff 记 var 不报赋值。"""
        out = []
        for dm in decl_re.finditer(seg):
            kind, name_part = dm.groups()
            depth, seg_end = 0, len(seg)
            for k in range(dm.end(), len(seg)):
                depth += seg[k] in "([{"
                depth -= seg[k] in ")]}"
                if seg[k] == ";" and depth <= 0:
                    seg_end = k
                    break
            rest = seg[dm.end():seg_end]
            parts, depth, angle, last = [], 0, 0, 0
            for k, ch in enumerate(rest):
                depth += ch in "([{"
                depth -= ch in ")]}"
                # 泛型实参逗号不分段（Task<Void, Never> 旧版误登记
                # Never 为绑定）；< 贴标识符才算泛型，a < b 比较不算
                if ch == "<" and k > 0 and (rest[k - 1].isalnum()
                        or rest[k - 1] in "_]>"):
                    angle += 1
                elif ch == ">" and angle > 0:
                    angle -= 1
                if ch == "," and depth == 0 and angle == 0:
                    parts.append((last, rest[last:k]))
                    last = k + 1
            parts.append((last, rest[last:]))
            has_init = [bool(re.search(
                r"(?<![=!<>+\-*/%&|^])=(?![=>])", part))
                for _off, part in parts]
            if name_part.startswith("("):
                for tm in re.finditer(r"[A-Za-z_]\w*", name_part):
                    eff = "let" if kind == "let" and any(has_init) else "var"
                    out.append((tm.group(0), eff,
                                dm.start(2) + tm.start()))
                continue
            eff = "let" if kind == "let" and has_init[0] else "var"
            out.append((name_part, eff, dm.start(2)))
            for (off, part), init in zip(parts[1:], has_init[1:]):
                nm = re.match(r"\s*([A-Za-z_]\w*)", part)
                if nm:
                    eff = "let" if kind == "let" and init else "var"
                    out.append((nm.group(1), eff,
                                dm.end() + off + nm.start(1)))
        return out

    def tuple_assign_names(seg):
        """元组赋值左侧裸名：(x, (y, z)) = ...；调用结果赋值、
        let/var 元组声明不算。"""
        out = []
        for k, ch in enumerate(seg):
            if ch != "(":
                continue
            depth, j = 0, k
            while j < len(seg):
                depth += seg[j] == "("
                depth -= seg[j] == ")"
                if depth == 0:
                    break
                j += 1
            if j >= len(seg) or not re.match(
                    r"\s*(?:\+=|-=|\*=|/=|=(?![=>]))", seg[j + 1:]):
                continue
            before = seg[:k].rstrip()
            if before and (before[-1].isalnum() or before[-1] in "._)]"):
                continue
            if re.search(r"\b(?:let|var)\s*$", before):
                continue
            inner = seg[k + 1:j]
            for nm in re.finditer(r"[A-Za-z_]\w*", inner):
                after = inner[nm.end():].lstrip()
                if after.startswith(":"):
                    continue  # 标签名
                if nm.start() and inner[nm.start() - 1] == ".":
                    continue  # 成员名
                out.append(nm.group(0))
            break
        return out

    assign_re = re.compile(
        r"(?<![\w.])([A-Za-z_]\w*)\s*(?:\+=|-=|\*=|/=|=(?![=>]))")
    frames = [{}]       # name -> (let|var, 声明行)
    activate = [None]   # 与 frames 对齐：guard else 帧弹出后生效绑定
    pending = []        # 条件/for/catch 绑定，挂下一个 { 帧
    pending_kind = None
    cond_open = False   # if/while/guard/catch/for 头未遇 {
    just_opened = False  # 下一非空段可能是闭包参数表
    for n, line in enumerate(masked.split("\n"), 1):
        pos, segments = 0, []
        for dm in re.finditer(r"[{};]", line):
            segments.append((line[pos:dm.start()], dm.group(0)))
            pos = dm.end()
        segments.append((line[pos:], ""))
        for seg, delim in segments:
            stripped = seg.strip()
            if stripped and not cond_open:
                case_m = re.match(r"\s*(case\b[^:]*|default)\s*:(.*)$",
                                  seg, re.S)
                if case_m:
                    frames[-1] = {}  # switch 每 case 独立作用域
                    for bn in pattern_binding_names(case_m.group(1)):
                        if bn != "_" and bn in frames[-1]:
                            print(f"{name}:{n} 同作用域重复声明 {bn}"
                                  f"（run347 同类）")
                            fail += 1
                        frames[-1][bn] = ("param", n)
                    seg, stripped = case_m.group(2), case_m.group(2).strip()
            cond_m = re.match(r"\s*(?:else\s+)?(if|while|guard|catch)\b",
                              seg)
            for_m = re.match(r"\s*for\s+(?:await\s+)?(.+?)\s+in\b",
                             seg, re.S)
            if cond_m and not cond_open:
                cond_open, pending_kind, pending = True, cond_m.group(1), []
            elif for_m and not cond_open:
                cond_open, pending_kind = True, "for"
                head = for_m.group(1).strip()
                if head.startswith("case"):
                    pending = pattern_binding_names(head)
                elif head.startswith("("):
                    pending = [x.strip() for x in head[1:-1].split(",")
                               if re.fullmatch(r"[A-Za-z_]\w*",
                                               x.strip())]
                elif re.fullmatch(r"[A-Za-z_]\w*", head):
                    pending = [head]
                else:
                    pending = []
            if cond_open:
                if pending_kind != "for":
                    pending += binding_names(seg)
                    if pending_kind == "catch" and not pending:
                        pending = ["error"]  # catch 隐式 error 是 let
            elif stripped:
                # 闭包参数表（紧跟 { 的首段）：{ e in ... }、
                # { (e: Int, f) in ... }、{ [x = y] in ... }
                if just_opened:
                    cap_m = re.match(
                        r"\s*\[([^\]]*)\]\s*"
                        r"(?:(\([^)]*\)|[A-Za-z_][\w\s,]*)\s+)?"
                        r"in\b(.*)$", seg, re.S)
                    par_m = None if cap_m else re.match(
                        r"\s*(\([^)]*\)|[A-Za-z_][\w\s,]*?)"
                        r"\s+in\b(.*)$", seg, re.S)
                    names, rest_seg = [], None
                    if cap_m:
                        for part in cap_m.group(1).split(","):
                            part = re.sub(r"^\s*(?:weak|unowned)\s+",
                                          "", part)
                            nm = re.match(r"\s*([A-Za-z_]\w*)", part)
                            if nm and nm.group(1) != "self":
                                names.append(nm.group(1))
                        rest_seg = cap_m.group(3)
                        if cap_m.group(2):
                            par_m = re.match(
                                r"\s*(\([^)]*\)|[A-Za-z_][\w\s,]*)$",
                                cap_m.group(2))
                    if par_m:
                        head = par_m.group(1).strip()
                        if head.startswith("("):
                            head = head[1:-1]
                        for part in head.split(","):
                            nm = re.match(
                                r"\s*([A-Za-z_]\w*)\s*(?::|$)", part)
                            if nm:
                                names.append(nm.group(1))
                        if rest_seg is None:
                            rest_seg = par_m.group(2)
                    if names and names[0] not in (
                            "return", "if", "while", "for", "switch",
                            "case", "let", "var", "guard", "else",
                            "do", "catch", "throw"):
                        for bn in names:
                            if bn != "_" and bn in frames[-1]:
                                print(f"{name}:{n} 同作用域重复声明 {bn}"
                                      f"（run347 同类）")
                                fail += 1
                            frames[-1][bn] = ("param", n)
                        seg, stripped = rest_seg, rest_seg.strip()
                just_opened = False
                if stripped:
                    bindings = decl_bindings(seg)
                    for dname, eff, _pos in bindings:
                        if dname == "_":
                            continue  # let _ / 元组 _ 可重复
                        if dname in frames[-1] \
                                and frames[-1][dname][0] == "param":
                            # var s = s 影子闭包/for/条件绑定参数合法
                            frames[-1][dname] = (eff, n)
                        elif dname in frames[-1]:
                            print(f"{name}:{n} 同作用域重复声明 {dname}"
                                  f"（首见 :{frames[-1][dname][1]}，"
                                  f"run347 同类）")
                            fail += 1
                        else:
                            frames[-1][dname] = (eff, n)
                    if not re.search(
                            r"\b(?:func\s+[A-Za-z_]\w*|init|subscript)"
                            r"\s*(?:<[^>]*>)?\s*\(", seg):
                        bind_pos = {pos for _dn, _eff, pos in bindings}

                        def check_assign(aname):
                            nonlocal fail
                            for fr in reversed(frames):
                                if aname in fr:
                                    if fr[aname][0] in ("let", "param"):
                                        print(
                                            f"{name}:{n} let 常量赋值 "
                                            f"{aname}（声明 "
                                            f":{fr[aname][1]}，run347 "
                                            f"同类，影子绑定改名或改 var）")
                                        fail += 1
                                    break
                        for am in assign_re.finditer(seg):
                            if am.start() in bind_pos:
                                continue
                            if re.search(r"\b(?:let|var)\s+$",
                                         seg[:am.start()]):
                                continue
                            check_assign(am.group(1))
                        for aname in tuple_assign_names(seg):
                            check_assign(aname)
                        for am in re.finditer(
                                r"\$\d+\s*(?:\+=|-=|\*=|/=|"
                                r"=(?![=>]))", seg):
                            print(f"{name}:{n} let 常量赋值 "
                                  f"{am.group(0).split()[0]}"
                                  f"（闭包参数是 let，run347 同类）")
                            fail += 1
            if delim == "{":
                seen = set()
                for bn in pending:
                    if bn != "_" and bn in seen:
                        print(f"{name}:{n} 同作用域重复声明 {bn}"
                              f"（run347 同类）")
                        fail += 1
                    seen.add(bn)
                if cond_open and pending_kind == "guard":
                    # else 块内绑定未生效，赋值指外层同名（影子 var）
                    frames.append({bn: ("var", n) for bn in pending})
                    activate.append(list(pending))
                elif cond_open:
                    frames.append({bn: ("param", n) for bn in pending})
                    activate.append(None)
                else:
                    frames.append({})
                    activate.append(None)
                pending, pending_kind, cond_open = [], None, False
                just_opened = True
            elif delim == "}":
                if len(frames) > 1:
                    frames.pop()
                    act = activate.pop()
                    if act:  # guard 绑定出 else 块在当前帧生效
                        for bn in act:
                            frames[-1][bn] = ("param", n)
                just_opened = False
    # ④ frame 混标签：width/height 与 min/ideal/max 同调用无此重载
    for m in re.finditer(r"\.frame\s*\(", masked):
        i, depth, j = m.end(), 1, m.end()
        while j < len(masked) and depth:
            depth += (masked[j] == "(") - (masked[j] == ")")
            j += 1
        args, labels, d = masked[i:j - 1], set(), 0
        for lm in re.finditer(r"([A-Za-z]\w*)\s*:|([()\[\]{}])", args):
            if lm.group(2):
                d += lm.group(2) in "([{" 
                d -= lm.group(2) in ")]}"
            elif d == 0:
                labels.add(lm.group(1))
        if labels & {"width", "height"} and labels & {
                "minWidth", "idealWidth", "maxWidth",
                "minHeight", "idealHeight", "maxHeight"}:
            ln = _line_at(starts, m.start())
            print(f"{name}:{ln} .frame 混标签 {sorted(labels)}"
                  f"（无此重载，拆两次 .frame，run347 同类）")
            fail += 1
    # ⑤ $绑定未声明：按顶层类型段查（extension 同名段合并）
    segs, depth, cur = [], 0, None
    type_re = re.compile(
        r"\s*(?:@\w+\s+)*(?:public\s+|private\s+|fileprivate\s+|internal\s+|"
        r"open\s+|final\s+)*(?:struct|class|enum|actor|extension)\s+"
        r"([A-Za-z_][\w.]*)")
    for n, line in enumerate(masked.split("\n"), 1):
        if depth == 0:
            tm = type_re.match(line)
            if tm:
                cur = (tm.group(1), [])
                segs.append(cur)
        if cur:
            cur[1].append((n, line))
        depth += line.count("{") - line.count("}")
    by_type = {}
    for tname, lines in segs:
        by_type.setdefault(tname, []).extend(lines)
    for tname, lines in by_type.items():
        declared = set()
        for _n, line in lines:
            declared |= set(re.findall(r"\b(?:let|var)\s+([A-Za-z_]\w*)", line))
        for n, line in lines:
            for m in re.finditer(r"\$([A-Za-z_]\w*)", line):
                if m.group(1) not in declared:
                    print(f"{name}:{n} ${m.group(1)} 在 {tname} 内未声明"
                          f"（漏带 @State/@Binding，run347 同类）")
                    fail += 1
    return fail



def check_param_assign(name, s):
    """run351: func 参数是 let 常量，body 内赋值必编译失败
    （Views2 resolveErrorOverlay(_ resolveError:) 影子盖 @State，
    兜底钮 resolveError = nil 打在参数上）。var 同名影子声明后
    赋值合法不报；inout 参数合法不报。字符串/注释已抹除。
    2026-12-20 补强漏检样本：多行签名、泛型 func、init 参数、
    元组赋值 (e, x) = ...、let 影子内赋值（旧版 let/var 一并
    当影子放行）、内层块 var 影子出块后赋值（旧版影子永久有效）、
    赋值在 var 影子声明之前。协议要求无 body 不扫（防扫进下一
    函数体误报）。
    13:19 同类残留：元组赋值参数不在首位 (x, e) = / 嵌套元组、
    subscript 参数、set/willSet/didSet 参数（含隐式
    newValue/oldValue）、签名超 20 行、where 子句超 4 行、
    body 超 600 行（旧上限后全漏，现按花括号深度扫到函数尾）。"""
    masked = mask_code(s)
    lines = masked.split("\n")
    fail = 0
    reported = set()
    sig_re = re.compile(
        r"\b(?:func\s+(\w+)|init[?!]?|subscript)\s*(?:<[^>]*>)?\s*\("
        r"|(?<![\w.])(set|willSet|didSet)[ \t]*"
        r"(?:\([ \t]*([A-Za-z_]\w*)[ \t]*\))?[ \t]*(?=\{)")
    # 观察器 { 在下一行（willSet(e)\n{）：行尾形态单独认，
    # body 在下一非空行行首 { 后；同行形态 sig_re 已覆盖不重复。
    observer_eol_re = re.compile(
        r"(?<![\w.])(set|willSet|didSet)[ \t]*"
        r"(?:\([ \t]*([A-Za-z_]\w*)[ \t]*\))?[ \t]*$")
    for i, line in enumerate(lines):
        sig_matches = [(m, None) for m in sig_re.finditer(line)]
        eol_m = observer_eol_re.search(line)
        if eol_m and not any(m.group(2) for m, _ in sig_matches):
            for j in range(i + 1, len(lines)):
                if not lines[j].strip():
                    continue
                brace = re.match(r"\s*\{", lines[j])
                if brace:
                    sig_matches.append(
                        (eol_m, (j, brace.end())))
                break
        for m, body_override in sig_matches:
            obs_kind = m.group(2) if body_override is None else m.group(1)
            obs_param = m.group(3) if body_override is None else m.group(2)
            if obs_kind == "set" and line[:m.start()].strip() \
                    and not re.search(r"\bvar\b", line[:m.start()]):
                continue  # 同行无 var 声明的 set { } 疑同名函数调用
            if obs_kind:  # set/willSet/didSet 观察器参数
                params = [obs_param or ("newValue" if obs_kind == "set"
                                         else "oldValue")]
                # m.end() 停在 { 前；换行 { 时 body_override 指下一行
                body_at = body_override or (i, m.end() + 1)
                label = obs_kind
            else:
                params = None
                label = m.group(1) or ("subscript" if "subscript"
                                       in m.group(0) else "init")
            if params is None:
                # 平衡括号取签名（多行签名旧版单行正则全漏）
                depth, sig_end = 0, None
                # 监工 14:53 FAIL：去 80 行上限，括号平衡扫到签名尾
                for j in range(i, len(lines)):
                    seg = lines[j][m.end() - 1:] if j == i else lines[j]
                    base = m.end() - 1 if j == i else 0
                    for k, ch in enumerate(seg):
                        depth += ch == "("
                        depth -= ch == ")"
                        if depth == 0:
                            sig_end = (j, base + k + 1)
                            break
                    if sig_end:
                        break
                if not sig_end:
                    continue
                if sig_end[0] == i:
                    params_text = line[m.end():sig_end[1] - 1]
                else:
                    params_text = "\n".join(
                        [line[m.end():]] + lines[i + 1:sig_end[0]]
                        + [lines[sig_end[0]][:sig_end[1] - 1]])
                # 顶层逗号分参（闭包/泛型实参内逗号不分）
                parts, depth, angle, last = [], 0, 0, 0
                for k, ch in enumerate(params_text):
                    depth += ch in "([{"
                    depth -= ch in ")]}"
                    if ch == "<" and k > 0 and (params_text[k - 1].isalnum()
                            or params_text[k - 1] in "_]>"):
                        angle += 1
                    elif ch == ">" and angle > 0:
                        angle -= 1
                    if ch == "," and depth == 0 and angle == 0:
                        parts.append(params_text[last:k])
                        last = k + 1
                parts.append(params_text[last:])
                params = []
                for part in parts:
                    # 参数冒号须在顶层（属性 @Foo(bar: 1) 内冒号不算）
                    depth, colon = 0, -1
                    for k, ch in enumerate(part):
                        depth += ch in "([{"
                        depth -= ch in ")]}"
                        if ch == ":" and depth == 0:
                            colon = k
                            break
                    if colon < 0:
                        continue
                    toks = re.findall(r"[A-Za-z_]\w*", part[:colon])
                    # inout 只认冒号后首位：闭包类型 (inout Int)->Void
                    # 内的 inout 不豁免参数本身（参数仍是 let）
                    if not toks or re.match(
                            r":\s*(?:@\w+\s+)*inout\b", part[colon:]):
                        continue
                    params.append(toks[-1])
                if not params:
                    continue
                # 签名后找 body {（throws/where 可跨行）；
                # 监工 14:53 FAIL：去 20 行上限，靠停止条件收口——
                # 先遇 ; 或下一声明即协议要求/无体，放弃防扫进别家 body
                body_at = None
                for j in range(sig_end[0], len(lines)):
                    seg = lines[j][sig_end[1]:] if j == sig_end[0] else lines[j]
                    base = sig_end[1] if j == sig_end[0] else 0
                    bm = re.search(
                        r"\{|;|}|\b(?:func|init|deinit|subscript|struct|"
                        r"class|enum|extension|protocol|typealias|var|"
                        r"let|case)\b", seg)
                    if bm:
                        if bm.group(0) == "{":
                            body_at = (j, base + bm.start() + 1)
                        break

            if not body_at:
                continue
            param_res = {pn: re.compile(
                rf"(?<![\w.]){pn}\b\s*(?:\+=|-=|\*=|/=|=(?![=>]))")
                for pn in params}

            def tuple_assigns(text):
                """元组赋值 [(左括号位置, 裸名集)]，参数可在任意位/
                嵌套元组内；调用结果赋值与 let/var 声明不算。"""
                out = []
                for k, ch in enumerate(text):
                    if ch != "(":
                        continue
                    depth, j = 0, k
                    while j < len(text):
                        depth += text[j] == "("
                        depth -= text[j] == ")"
                        if depth == 0:
                            break
                        j += 1
                    if j >= len(text) or not re.match(
                            r"\s*(?:\+=|-=|\*=|/=|=(?![=>]))",
                            text[j + 1:]):
                        continue
                    before = text[:k].rstrip()
                    if before and (before[-1].isalnum()
                                   or before[-1] in "._)]"):
                        continue
                    if re.search(r"\b(?:let|var)\s*$", before):
                        continue
                    inner = text[k + 1:j]
                    names = set()
                    for nm in re.finditer(r"[A-Za-z_]\w*", inner):
                        if inner[nm.end():].lstrip().startswith(":"):
                            continue
                        if nm.start() and inner[nm.start() - 1] == ".":
                            continue
                        names.add(nm.group(0))
                    out.append((k, names))
                    break
                return out
            shadowed = {}  # 名 -> var 影子声明所在深度，出块即失效
            depth = 1
            for j in range(body_at[0], len(lines)):
                text = lines[j][body_at[1]:] if j == body_at[0] else lines[j]
                depth_before = depth
                shadowed = {pn: d for pn, d in shadowed.items()
                            if d <= depth_before}
                # 本行 var 影子（let 影子赋值仍非法，不放行）
                line_shadows = []
                for vm in re.finditer(
                        r"\bvar\s+(\([^)]*\)|[A-Za-z_]\w*)", text):
                    vnames = re.findall(r"[A-Za-z_]\w*", vm.group(1))
                    d_at = depth_before + text[:vm.start()].count("{") \
                        - text[:vm.start()].count("}")
                    line_shadows += [(vn, vm.start(), d_at)
                                     for vn in vnames]
                tuples = tuple_assigns(text)
                for pname in params:
                    if pname not in text:
                        continue
                    match_pos = [am.start() for am in
                                 param_res[pname].finditer(text)]
                    match_pos += [pos for pos, names in tuples
                                  if pname in names]
                    for mpos in match_pos:
                        if re.search(r"\b(?:let|var)\s+$",
                                     text[:mpos]):
                            continue  # let/var 影子声明初值，不是赋值
                        d_at = depth_before + text[:mpos].count("{") \
                            - text[:mpos].count("}")
                        if shadowed.get(pname, 99) <= d_at:
                            continue
                        if any(vn == pname and pos < mpos
                               and d <= d_at
                               for vn, pos, d in line_shadows):
                            continue
                        if (j, pname) in reported:
                            continue
                        reported.add((j, pname))
                        print(f"{name}:{j + 1} 参数常量赋值 {pname}"
                              f"（{label} 参数影子，改名参数"
                              f"或 var 影子，run351 同类）")
                        fail += 1
                for vn, _pos, d_at in line_shadows:
                    if vn in params:
                        shadowed[vn] = min(shadowed.get(vn, 99), d_at)
                depth += text.count("{") - text.count("}")
                if depth <= 0:
                    break
    return fail


def check_run351(name, s):
    """run351 两类本地真错（旧门禁全漏，CI exit65 才报）：
    ①跨类型误落：EmbyGridView 的 @State filterText/typeFilter 分页守卫
      误落同形 TMDBGridView.onAppear（Views2:470），本类型无此声明
      = cannot find in scope。启发式：存储属性（4 空格缩进 let/var）
      在本文件仅一个类型声明、却在另一类型裸用且该类型无任何同名
      声明（let/var/参数/闭包参/for/if-let/case）-> FAIL。全局声明、
      函数名同名者排除防误报；成员访问 .x、标签 x:、$x 不算裸用。
    ②解包后可选链：`if let r = try? await resolveEpisodeURL(next)`
      已解包（try? 扁平化，r 非可选），体内 r?.url 六处（Views2:
      4343-4348）必编译失败。if/guard/while let/var 绑定名在
      作用域内出现 NAME?. 或 NAME!. -> FAIL（同名重声明/闭包参
      影子后不再报；双重可选源为已知启发式边界，本仓无此形态）。
      2026-12-20 补强：while 绑定、逗号后第二绑定、if a, let r
      形态、跨行条件续行、去掉 40 行上限（旧版 41 行外全漏，
      改按花括号深度定作用域）、guard else 块内不报。"""
    masked = mask_code(s)
    lines = masked.split("\n")
    fail = 0
    # ② 解包后可选链。13:19 同类残留：简写绑定 if let r / guard
    # let r（旧版只查显式赋值，体内 r?. 全漏；作用域外 r?. 指回
    # 可选属性合法，靠深度定界+同行块尾截断不误报）、case 模式
    # 绑定（if case let r? / .some(let r) / let .some(r)）、元组
    # 绑定 if let (r, s)、for case 绑定、switch case 绑定、
    # 可选调用/下标 r?() r?[0] 与强制 r!() r![0]、条件行首逗号
    # 续行。双重可选源为已知启发式边界，本仓无此形态。
    bind_re = re.compile(
        r"\b(?:let|var)\s+([A-Za-z_]\w*)\s*=(?![=>])")

    def cond_bindings(cond):
        names = [bm.group(1) for bm in bind_re.finditer(cond)]
        # 简写绑定 let r（后跟逗号/else/条件尾，显式赋值不重复）
        names += [bm.group(1) for bm in re.finditer(
            r"\b(?:let|var)\s+([A-Za-z_]\w*)\s*(?=,|else\b|$)", cond)]
        # 元组绑定 let (r, s) =
        for tm in re.finditer(r"\b(?:let|var)\s+\(([^)]*)\)\s*=",
                              cond):
            names += [x.strip() for x in tm.group(1).split(",")
                      if re.fullmatch(r"[A-Za-z_]\w*", x.strip())]
        # case 模式绑定
        names += [bm.group(1) for bm in re.finditer(
            r"\bcase\s+let\s+([A-Za-z_]\w*)\?", cond)]
        names += [bm.group(1) for bm in re.finditer(
            r"\.[A-Za-z_]\w*\(\s*let\s+([A-Za-z_]\w*)", cond)]
        for tm in re.finditer(
                r"\blet\s+\.[A-Za-z_]\w*\(([^)]*)\)", cond):
            names += [x.strip() for x in tm.group(1).split(",")
                      if re.fullmatch(r"[A-Za-z_]\w*", x.strip())]
        seen, out = set(), []
        for bn in names:
            if bn not in seen:
                seen.add(bn)
                out.append(bn)
        return out

    depth_start, _d = [], 0
    for _line in lines:
        depth_start.append(_d)
        _d += _line.count("{") - _line.count("}")
    reported = set()
    pending_kind = None   # 条件续行（行尾逗号/&&/||）
    cond_candidate = None  # 条件未闭合，下一行行首逗号续行
    for i, line in enumerate(lines):
        # 事件扫描：if/guard/while/for-case/switch-case 可在同行
        # { } ; 之后（func f() { if let r = y { r?. } } 旧版行首
        # 锚定全漏）；作用域按事件所在花括号深度定界。
        events = []  # (kind, cond 文本, 关键词位置, base 深度)
        for km in re.finditer(
                r"(?:^\s*|[{};]\s*)(?:else\s+)?(if|guard|while)\b", line):
            pos = km.start(1)
            cond = line[pos:].split("{", 1)[0]
            base = depth_start[i] + line[:pos].count("{") \
                - line[:pos].count("}")
            events.append((km.group(1), cond, pos, base))
        for km in re.finditer(r"(?:^\s*|[{};]\s*)(for)\s+case\b", line):
            pos = km.start(1)
            cond = line[pos:].split("{", 1)[0]
            base = depth_start[i] + line[:pos].count("{") \
                - line[:pos].count("}")
            events.append(("if", cond, pos, base))
        for km in re.finditer(
                r"(?:^\s*|[{};]\s*)(case)\b[^:;{}]*\blet\b", line):
            pos = km.start(1)
            cond = line[pos:].split(":", 1)[0]
            base = depth_start[i] + line[:pos].count("{") \
                - line[:pos].count("}")
            events.append(("switchcase", cond, pos, base))
        if not events and pending_kind and re.match(
                r"\s*(?:,|let|var)\b", line):
            events.append((pending_kind, line.split("{", 1)[0], 0,
                           depth_start[i]))
        elif not events and cond_candidate and re.match(
                r"\s*(?:,\s*)?(?:let|var)\b", line):
            events.append((cond_candidate, line.split("{", 1)[0], 0,
                           depth_start[i]))
        kinds = [kind for kind, _c, pos, _b in events
                 if kind != "switchcase" and "{" not in line[pos:]]
        if kinds:
            if line.rstrip().endswith((",", "&&", "||")):
                pending_kind, cond_candidate = kinds[-1], None
            else:
                pending_kind, cond_candidate = None, kinds[-1]
        else:
            pending_kind = cond_candidate = None
        bindings = [(kind, bn, pos, base)
                    for kind, cond, pos, base in events
                    for bn in cond_bindings(cond)]
        for bkind, bn, pos, base in bindings:
            if bn == "self":
                continue
            chain_re = re.compile(
                rf"(?<![\w.]){bn}(?:\?\.|!\.|\?\(|\?\[|!\(|!\[)")
            shadow_re = re.compile(
                rf"\b(?:let|var)\s+{bn}\b"
                rf"|\{{\s*\(?{bn}\b[^}}]*\bin\b"
                rf"|\bfor\s+(?:case\s+)?(?:let\s+)?{bn}\b"
                rf"|\bfunc\s+\w+\s*\([^)]*\b{bn}\s*:")
            in_else = bkind == "guard" and bool(
                re.search(r"\belse\s*\{", line[pos:])) \
                and line.count("{") > line.count("}")

            def matching_brace(text, open_at):
                depth = 0
                for k in range(open_at, len(text)):
                    depth += text[k] == "{"
                    depth -= text[k] == "}"
                    if depth == 0:
                        return k
                return None

            # 同行可查文本：if/while 块在同行闭合后 r?. 指外层，
            # guard else 块内 r?. 指外层，两处都须截掉防误报
            same_line = line[pos:]
            if bkind in ("if", "while") and "{" in same_line:
                close_at = matching_brace(same_line,
                                          same_line.index("{"))
                if close_at is not None:
                    same_line = same_line[:close_at + 1]
            elif bkind == "guard":
                else_m = re.search(r"\belse\s*\{", same_line)
                if else_m:
                    close_at = matching_brace(same_line,
                                              else_m.end() - 1)
                    same_line = same_line[:else_m.start()] + (
                        same_line[close_at + 1:]
                        if close_at is not None else "")
            for j in range(i, len(lines)):
                if j > i and depth_start[j] < base:
                    break  # 出绑定作用域，同名可选属性 ?. 合法
                if bkind in ("if", "while") and j > i \
                        and depth_start[j] <= base:
                    break  # if/while/for 块结束
                if bkind == "switchcase" and j > i \
                        and depth_start[j] == base \
                        and re.match(r"\s*(?:case|default)\b", lines[j]):
                    break  # 下一 case，绑定失效
                if in_else and j > i:
                    if depth_start[j] <= base:
                        in_else = False  # guard else 块结束，绑定生效
                    else:
                        continue  # else 块内绑定未生效，?. 指外层
                if j > i and shadow_re.search(lines[j]):
                    break  # 同名重声明/影子，后续 ?. 可能合法
                text = same_line if j == i else lines[j]
                if chain_re.search(text) \
                        and (j, bn) not in reported:
                    reported.add((j, bn))
                    print(f"{name}:{j + 1} 解包后可选链 {bn}?."
                          f"（:{i + 1} {bkind} let 已解包，改 {bn}.，"
                          f"run351 同类）")
                    fail += 1
    # ① 跨类型误落：按顶层类型段（extension 同名合并）查
    segs, depth, cur = [], 0, None
    globals_ = set()
    type_re = re.compile(
        r"\s*(?:@\w+\s+)*(?:public\s+|private\s+|fileprivate\s+|internal\s+|"
        r"open\s+|final\s+)*(?:struct|class|enum|actor|extension)\s+"
        r"([A-Za-z_][\w.]*)")
    for n, line in enumerate(lines, 1):
        if depth == 0:
            tm = type_re.match(line)
            if tm:
                cur = (tm.group(1), [])
                segs.append(cur)
            else:
                globals_ |= set(re.findall(
                    r"^\s*(?:let|var|func)\s+([A-Za-z_]\w*)", line))
                if re.match(r"\s*(?:public\s+|private\s+|fileprivate\s+|"
                            r"internal\s+|open\s+|final\s+|static\s+)*"
                            r"(?:func|let|var)\b", line):
                    cur = None  # 顶层自由函数/变量不归上一类型段
        if cur:
            cur[1].append((n, line))
        depth += line.count("{") - line.count("}")
    by_type = {}
    for tname, seg_lines in segs:
        by_type.setdefault(tname, []).extend(seg_lines)
    stored_re = re.compile(
        r"^    (?:@\w+(?:\([^)]*\))?\s+)*"
        r"(?:public\s+|private(?:\(set\))?\s+|fileprivate\s+|internal\s+|"
        r"open\s+|final\s+|static\s+|class\s+|weak\s+|lazy\s+|override\s+)*"
        r"(?:let|var)\s+([A-Za-z_]\w*)")
    owners, declared, func_names = {}, {}, set()
    for tname, seg_lines in by_type.items():
        decl = set()
        seg_text = "\n".join(line for _n, line in seg_lines)
        if re.search(r"\bcatch\b", seg_text):
            decl.add("error")  # catch 隐式 error
        # 多行 func/init 参数表（平衡括号取参，内部名=冒号前末 token）
        for fm in re.finditer(
                r"\b(?:func\s+([A-Za-z_]\w*)|init)\s*(?:<[^>]*>)?\s*\(",
                seg_text):
            if fm.group(1):
                func_names.add(fm.group(1))
            i, d = fm.end(), 1
            while i < len(seg_text) and d:
                d += (seg_text[i] == "(") - (seg_text[i] == ")")
                i += 1
            parts, cur_part, d = [], "", 0
            for ch in seg_text[fm.end():i - 1]:
                if ch == "," and d == 0:
                    parts.append(cur_part); cur_part = ""
                    continue
                d += ch in "([{"; d -= ch in ")]}"
                cur_part += ch
            parts.append(cur_part)
            for part in parts:
                head = part.split(":", 1)[0].split("=")[0]
                toks = re.findall(r"[A-Za-z_]\w*", head)
                if toks and ":" in part:
                    decl.add(toks[-1])
        for _n, line in seg_lines:
            decl |= set(re.findall(r"\b(?:let|var)\s+([A-Za-z_]\w*)", line))
            decl |= set(re.findall(r"\bfor\s+([A-Za-z_]\w*)\s+in\b", line))
            decl |= set(re.findall(r"\bcase\s+([A-Za-z_]\w*)", line))
            # 元组解构 let (data, resp) / if let (data, _) / let (a, b, body)
            for tm in re.finditer(r"\b(?:let|var)\s+\(([^)]*)\)", line):
                decl |= {x.strip() for x in tm.group(1).split(",")
                         if re.fullmatch(r"[A-Za-z_]\w*", x.strip())}
            # enum case 名单 case ok(Data), oversize, failed(String)
            for em in re.finditer(r"\bcase\s+([^\n{]+)", line):
                for part in em.group(1).split(","):
                    cm2 = re.match(r"\s*\.?([A-Za-z_]\w*)", part)
                    if cm2:
                        decl.add(cm2.group(1))
            for cm in re.finditer(r"\{\s*([A-Za-z_][\w\s,]*?)\s+in\b", line):
                decl |= {x.strip() for x in cm.group(1).split(",")
                         if re.fullmatch(r"[A-Za-z_]\w*", x.strip())}
            sm = stored_re.match(line)
            if sm:
                owners.setdefault(sm.group(1), set()).add(tname)
        declared[tname] = decl
    unique = {p: next(iter(ts)) for p, ts in owners.items()
              if len(ts) == 1 and p not in globals_ and p not in func_names}
    prop_res = {prop: re.compile(rf"(?<![\w.$]){prop}\b(?!\s*:)")
                for prop in unique}
    for tname, seg_lines in by_type.items():
        for n, line in seg_lines:
            for prop, owner in unique.items():
                if owner == tname or prop in declared[tname] \
                        or prop not in line:
                    continue
                for m in prop_res[prop].finditer(line):
                    if re.search(r"\b(?:let|var|func)\s+$",
                                 line[:m.start()]):
                        continue
                    print(f"{name}:{n} {prop} 在 {tname} 内未声明"
                          f"（仅 {owner} 声明，疑跨类型误落，run351 同类）")
                    fail += 1
                    break
    return fail


def check_text(name, s):
    """返回 (fail 数, warning 数)，并打印命中行。"""
    fail = check_strings(name, s)
    fail += check_extension_stored(name, s)
    fail += check_run347(name, s)
    fail += check_param_assign(name, s)
    fail += check_run351(name, s)
    bf, warn = check_body_span(name, s)
    fail += bf
    # 粘连/print 查 masked 行（注释与字符串字面量已抹除、插值内
    # 代码保留）：旧版查原始行且含引号整行跳过，let s = "x";
    # if a==b 同行全漏，字符串内 print( 又误报。2026-12-20 补强。
    raw_lines = s.splitlines()
    for n, code in enumerate(mask_code(s).splitlines(), 1):
        if STICKY.search(code):
            print(f"{name}:{n} 粘连 {raw_lines[n - 1].strip()[:80]}")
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
        if c == "/" and s.startswith("//", i):
            j = s.find("\n", i)
            i = len(s) if j < 0 else j
            continue
        if c == "/" and s.startswith("/*", i):  # Swift 块注释可嵌套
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
        if c == '"' and s.startswith('"""', i):
            j = s.find('"""', i + 3)
            j = len(s) if j < 0 else j + 3
            ln += s[i:j].count("\n")
            i = j
            continue
        m = _RAW_OPEN.match(s, i) if c == "#" else None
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


@functools.lru_cache(maxsize=64)
def mask_code(s):
    """只留代码/插值内代码，注释与字符串字面量抹成空格（保行号）。
    lru_cache：同一文本五子检查/main/closure 共用一份 masked，
    判定口径不变（纯函数）；64 份上限约数 MB。"""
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
        if c == "/" and s.startswith("//", i):
            j = s.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
            continue
        if c == "/" and s.startswith("/*", i):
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
        m = _STR_OPEN.match(s, i) if c in '"#' else None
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
                return masked[i:j + 1], _line_at(_line_starts(masked), i)
    return None, 0


def check_closure(bodies):
    """bodies: {类型名: (文件, body, 起始行)}。返回 fail 数并打印缺口。"""
    defs, calls = {}, {}
    for type_name, (fname, body, start) in bodies.items():
        defs[type_name] = set(re.findall(
            r"\bfunc\s+([A-Za-z_]\w*)\s*(?:<[^>]*>)?\s*\(", body))
        found = {}
        starts = _line_starts(body)
        # self.foo() 亦是本家调用（旧版点号前顾全漏）；obj.foo() 不算。
        # 监工 14:53 FAIL：Self./self?./self!. 漏检、obj. foo 误报。
        # 接收者一并捕获后过滤：仅 self/Self/super（含 ?/! 与
        # (self). 括号接收者）算本家，其余接收者（obj. / obj?. /
        # obj? . / (obj).）一律跳过。尾随闭包调用 foo { } 同认
        # （var/let/func 声明头不算调用，见下）。
        # func 前缀判定向后扫空白与优化前 \bfunc\s+$ 全文前缀严格
        # 等义（16 字符窗口截断在 func 与名间隔 >12 空白时不等义，
        # 2026-12-20 复核修正，扫描长度只与空白串长成正比）。
        for m in re.finditer(
                r"(?<![\w.])(?:\(?\s*([A-Za-z_]\w*)\s*\)?\s*[?!]?\s*\.\s*)?"
                r"([a-z][A-Za-z0-9_]*)\s*(?:\(|\{)",
                body):
            if m.group(1) and m.group(1) not in ("self", "Self", "super"):
                continue
            j = m.start()
            while j > 0 and body[j - 1].isspace():
                j -= 1
            if body[j - 4:j] == "func" and (j == 4 or not (
                    body[j - 5].isalnum() or body[j - 5] == "_")):
                continue
            if m.group(0).rstrip().endswith("{"):
                # 尾随闭包形态须排除声明头：var panelView: some
                # View { / let x { 不是调用（名在声明关键字之后，
                # 中间隔类型标注亦然，按本行声明头判）
                line_head = body[body.rfind("\n", 0, m.start()) + 1:m.start()]
                if re.search(r"\b(?:var|let|func)\b[^={]*$", line_head):
                    continue
            found.setdefault(m.group(2), []).append(
                start + _line_at(starts, m.start()) - 1)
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
        # run347: extension 存属性（static let 亦然）须 FAIL，计算属性须 PASS
        ("ext-stored-static",
         "extension Theme {\n    static let c = 1\n}\n", 1),
        ("ext-stored-var",
         "extension Foo {\n    var x = 1\n}\n", 1),
        ("ext-computed-ok",
         "extension Theme {\n    static var c: Int { 1 }\n}\n", 0),
        ("ext-func-ok",
         "extension Foo {\n    func f() { let x = 1 }\n}\n", 0),
        # run347: body 跨度 >260 须 FAIL
        ("body-span-fail",
         "struct V: View {\n    var body: some View {\n"
         + "        Text(\"x\")\n" * 270 + "    }\n}\n", 1),
        ("body-span-ok",
         "struct V: View {\n    var body: some View { Text(\"x\") }\n}\n", 0),
        # run347 五类：重复赋值/重复声明/let赋值/frame混标签/$未声明
        ("chained-assign-fail",
         "struct V {\n    var x: Int? = nil = nil\n}\n", 1),
        ("chained-assign-ok",
         "struct V {\n    var x: Int? = nil\n    var y = a == nil\n}\n", 0),
        ("dup-decl-fail",
         "func f() {\n    var text = a\n    var text = text\n}\n", 1),
        ("dup-param-shadow-ok",
         "func f(chunk: Int) {\n    var chunk = chunk\n    chunk = 1\n}\n", 0),
        ("dup-switch-case-ok",
         "func f() {\n    switch op {\n    case .a:\n        let x = 1\n"
         "    default:\n        let x = 2\n    }\n}\n", 0),
        ("let-shadow-assign-fail",
         "func f() {\n    if let e {\n        g { e = nil }\n    }\n}\n", 1),
        ("let-noinit-branch-ok",
         "func f() {\n    let x: Int\n    if a { x = 1 } else { x = 2 }\n}\n", 0),
        ("frame-mix-fail",
         "struct V: View {\n    var body: some View {\n"
         "        Text(\"x\").frame(width: 10, maxHeight: 20)\n    }\n}\n", 1),
        ("frame-chain-ok",
         "struct V: View {\n    var body: some View {\n"
         "        Text(\"x\").frame(width: 10).frame(maxHeight: 20)\n    }\n}\n", 0),
        ("dollar-undeclared-fail",
         "struct V: View {\n    var body: some View {\n"
         "        QualityTabBar(selected: $qualityTab)\n    }\n}\n", 1),
        ("param-assign-fail",
         "struct V {\n    func f(_ e: String) { g { e = nil } }\n}\n", 1),
        ("param-shadow-var-ok",
         "struct V {\n    func f(_ e: String) { var e = e; e = \"x\" }\n}\n", 0),
        ("param-inout-ok",
         "struct V {\n    func f(_ e: inout String) { e = \"x\" }\n}\n", 0),
        ("dollar-declared-ok",
         "struct V: View {\n    @State var qualityTab = \"all\"\n"
         "    var body: some View {\n"
         "        QualityTabBar(selected: $qualityTab)\n    }\n}\n", 0),
        # run351: 解包后可选链须 FAIL，未解包可选链须 PASS
        ("optchain-after-iflet-fail",
         "func f() async {\n    if let r = try? await g() {\n"
         "        x = r?.url\n    }\n}\n", 1),
        ("optchain-unwrapped-ok",
         "func f() async {\n    if let r = try? await g() {\n"
         "        x = r.url\n    }\n}\n", 0),
        ("optchain-plain-ok",
         "func f() {\n    let r: Int? = nil\n    x = r?.description\n}\n", 0),
        # run351: 唯一存储属性跨类型裸用须 FAIL，本家/自声明须 PASS
        ("cross-type-prop-fail",
         "struct A {\n    @State var filterText = \"\"\n"
         "    var body: some View { Text(filterText) }\n}\n"
         "struct B {\n    var body: some View { Text(filterText) }\n}\n", 1),
        ("cross-type-prop-own-ok",
         "struct A {\n    @State var filterText = \"\"\n"
         "    var body: some View { Text(filterText) }\n}\n"
         "struct B {\n    @State var filterText = \"\"\n"
         "    var body: some View { Text(filterText) }\n}\n", 0),
        ("cross-type-prop-local-ok",
         "struct A {\n    @State var filterText = \"\"\n"
         "    var body: some View { Text(filterText) }\n}\n"
         "struct B {\n    func f() { let filterText = \"x\"; g(filterText) }\n}\n",
         0),
        # 2026-12-20 等义复核补强样本（修前全漏/误报，见各检查注释）
        ("sticky-beside-string-fail",
         'let s = "x"; if a==b { }\n', 1),
        ("sticky-in-string-ok", 'let s = "a==b"\n', 0),
        ("print-in-string-ok", 'let s = "print(1)"\n', 0),
        ("unterminated-block-comment-fail",
         "let x = 1\n/* abc\nlet y = 2\n", 1),
        ("ext-public-stored-fail",
         "public extension Foo {\n    static let c = 1\n}\n", 1),
        ("ext-stored-noinit-fail",
         "extension Foo {\n    var x: Int\n}\n", 1),
        ("ext-stored-eq-eol-fail",
         "extension Foo {\n    static let c =\n        1\n}\n", 1),
        ("ext-attr-stored-fail",
         "extension Foo {\n    @Foo var x = 1\n}\n", 1),
        ("ext-tuple-stored-fail",
         "extension Foo {\n    var (a, b) = (1, 2)\n}\n", 1),
        ("ext-computed-nextline-ok",
         "extension Foo {\n    var x: Int\n    { 1 }\n}\n", 0),
        ("chained-string-fail",
         'struct V {\n    var x: String? = "a" = "b"\n}\n', 1),
        ("chained-call-fail",
         "struct V {\n    var x = f() = 1\n}\n", 1),
        ("chained-not-fail",
         "func f() {\n    var x = !y = true\n}\n", 1),
        ("chained-subscript-fail",
         "func f() {\n    var x = a[0] = 1\n}\n", 1),
        ("compare-ops-ok",
         "func f() {\n    let x = a == b\n    let y = a >= b\n"
         "    let z = a != b\n    g(x, y, z)\n}\n", 0),
        ("dup-sameline-fail",
         "func f() {\n    var x = 1; var x = 2\n}\n", 1),
        ("multi-let-assign-fail",
         "func f() {\n    let a = 1, b = 2\n    b = 3\n}\n", 1),
        ("multi-let-ok",
         "func f() {\n    let a = 1, b = 2\n    g(a, b)\n}\n", 0),
        ("tuple-let-assign-fail",
         "func f() {\n    let (a, b) = (1, 2)\n    b = 3\n}\n", 1),
        ("generic-multi-ok",
         "struct V {\n    var t: Task<Void, Never>? = nil\n}\n", 0),
        ("nested-enum-sameline-ok",
         "enum A { static let m = 1; static let l = 2 }\n"
         "enum B { static let m = 3; static let l = 4 }\n", 0),
        ("param-multiline-fail",
         "struct V {\n    func f(\n        _ e: String\n    ) {\n"
         '        e = "x"\n    }\n}\n', 1),
        ("param-generic-fail",
         "struct V {\n    func f<T>(_ e: T) { e = e }\n}\n", 1),
        ("param-init-fail",
         'struct V {\n    init(_ e: String) { e = "x" }\n}\n', 1),
        ("param-tuple-assign-fail",
         "struct V {\n    func f(_ e: Int) { (e, x) = (1, 2) }\n}\n",
         1),
        ("param-let-shadow-assign-fail",
         "struct V {\n    func f(_ e: String?) {\n"
         '        if let e { e = "x" }\n    }\n}\n', 1),
        ("param-shadow-out-of-block-fail",
         "struct V {\n    func f(_ e: String) {\n"
         "        if a { var e = e; g(e) }\n"
         '        e = "x"\n    }\n}\n', 1),
        ("param-assign-before-shadow-fail",
         "struct V {\n    func f(_ e: String) {\n"
         '        e = "x"; var e = e\n    }\n}\n', 1),
        ("param-protocol-ok",
         "protocol P { func f(_ e: String) }\n"
         'struct V { func g() { let e = "x"; h(e) } }\n', 0),
        ("optchain-while-fail",
         "func f() {\n    while let r = next() {\n"
         "        x = r?.url\n    }\n}\n", 1),
        ("optchain-second-binding-fail",
         "func f() {\n    if let a = x, let r = y {\n"
         "        z = r?.url\n    }\n}\n", 1),
        ("optchain-if-comma-fail",
         "func f() {\n    if a, let r = y {\n"
         "        z = r?.url\n    }\n}\n", 1),
        ("optchain-guard-far-fail",
         "func f() {\n    guard let r = y else { return }\n"
         + "    g()\n" * 45 + "    z = r?.url\n}\n", 1),
        ("optchain-force-fail",
         "func f() {\n    if let r = y { z = r!.url }\n}\n", 1),
        ("optchain-guard-else-ok",
         "func f() {\n    guard let r = y else {\n"
         "        g(r?.url)\n        return\n    }\n"
         "    z = r.url\n}\n", 0),
        # 2026-12-20 13:19 同类残留补强（修前 fail=0，见各检查注释）
        ("nested-dup-if-fail",
         "func f() { if a { var x = 1; var x = 2 } }\n", 1),
        ("nested-dup-enum-fail",
         "enum A { static let m = 1; static let m = 2 }\n", 1),
        ("nested-dup-struct-fail",
         "struct A { var x = 1; var x = 2 }\n", 1),
        ("nested-dup-closure-fail",
         "func f() { g { var x = 1; var x = 2 } }\n", 1),
        ("openline-dup-fail",
         "func f() { var x = 1\n var x = 2 }\n", 1),
        ("nested-let-assign-fail",
         "func f() { if a { let x = 1; x = 2 } }\n", 1),
        ("shadow-inner-ok",
         "func f() { var x = 1; if a { var x = 2; g(x) } }\n", 0),
        ("shadow-closed-ok",
         "func f() { if a { var x = 1 }; var x = 2 }\n", 0),
        ("shadow-else-ok",
         "func f() { if a { var x = 1 } else { var x = 2 } }\n", 0),
        ("for-let-assign-fail",
         "func f() { for x in ys { x = 1 } }\n", 1),
        ("closure-param-assign-fail",
         "func f() { g { e in e = 1 } }\n", 1),
        ("closure-capture-assign-fail",
         "func f() { g { [x = y] in x = 1 } }\n", 1),
        ("catch-assign-fail",
         "func f() { do { try g() } catch let e { e = nil } }\n", 1),
        ("catch-implicit-assign-fail",
         "func f() { do { try g() } catch { error = nil } }\n", 1),
        ("tuple-let-assign-fail2",
         "func f() { let x = 1; var y = 2; (x, y) = (3, 4) }\n", 1),
        ("dollar0-assign-fail",
         "func f() { g { $0 = 1 } }\n", 1),
        ("guard-else-outer-ok",
         "func f() {\n var e: Int? = nil\n"
         " guard let e else { e = nil; return }\n g(e)\n}\n", 0),
        ("guard-after-assign-fail",
         "func f() {\n var e: Int? = nil\n"
         " guard let e else { return }\n e = nil\n}\n", 1),
        ("case-binding-assign-fail",
         "func f() { switch y { case let x: x = 1 "
         "default: break } }\n", 1),
        ("case-shadow-ok",
         "func f() { switch y { case .a: let x = 1; g(x) "
         "case .b: let x = 2; g(x) } }\n", 0),
        ("chain-paren-fail", "func f() { x = (y = 1) }\n", 1),
        ("chain-binop-fail", "func f() { x = a + b = 1 }\n", 1),
        ("chain-nested-call-fail",
         "func f() { x = f(g()) = 1 }\n", 1),
        ("chain-ternary-fail",
         "func f() { x = a ? b : c = 1 }\n", 1),
        ("chain-compound-fail", "func f() { x = y += 1 }\n", 1),
        ("chain-eol-fail", "func f() { var x =\n y = 1 }\n", 1),
        ("chain-nextline-eq-fail", "func f() { x = y\n = 1 }\n", 1),
        ("chain-tuple-fail",
         "func f() { (x, y) = (1, 2) = 3 }\n", 1),
        ("chain-ok-closure",
         "func f() { x = { y = 1 } }\n", 0),
        ("chain-ok-capture",
         "func f() { g { [x = 1, y = 2] in h() } }\n", 0),
        ("chain-ok-enum-raw",
         "enum E: Int { case a = 1, b = 2 }\n", 0),
        ("chain-ok-observer",
         "struct V { var x = 1 { didSet { y = 2 } } }\n", 0),
        ("param-tuple-second-fail",
         "struct V { func f(_ e: Int) { (x, e) = (1, 2) } }\n", 1),
        ("param-tuple-nested-fail",
         "struct V { func f(_ e: Int) { (x, (e, y)) = (1, (2, 3)) } }\n",
         1),
        ("param-subscript-fail",
         "struct V { subscript(_ e: Int) -> Int { e = 1; return e } }\n",
         1),
        ("param-setter-fail",
         "struct V { var x: Int { get { 1 } set(e) { e = 1 } } }\n", 1),
        ("param-setter-implicit-fail",
         "struct V { var x: Int { get { 1 } "
         "set { newValue = 1 } } }\n", 1),
        ("param-willset-fail",
         "struct V { var x = 0 { willSet(e) { e = 1 } } }\n", 1),
        ("param-didset-implicit-fail",
         "struct V { var x = 0 { didSet { oldValue = 1 } } }\n", 1),
        ("param-where-long-fail",
         "struct V { func f<T>(_ e: T) where T: Equatable,\n"
         " T: Hashable,\n T: Codable,\n T: Sendable,\n"
         " T: Comparable,\n T: Decodable { e = e } }\n", 1),
        ("param-body-far-fail",
         "struct V { func f(_ e: Int) {\n" + " g()\n" * 650
         + " e = 1 } }\n", 1),
        ("param-sig-long-fail",
         "struct V { func f(\n _ e: Int,\n"
         + " _ p: Int = 0,\n" * 25 + " _ q: Int = 0) { e = 1 } }\n", 1),
        ("opt-shorthand-fail",
         "func f() { if let r { g(r?.url) } }\n", 1),
        ("opt-shorthand-guard-fail",
         "func f() { guard let r else { return }; g(r?.url) }\n", 1),
        ("opt-shorthand-outside-ok",
         "struct V { var r: Int?; func f() { if let r { g(r) }; "
         "g(r?.description) } }\n", 0),
        ("opt-case-pattern-fail",
         "func f() { if case let r? = y { g(r?.url) } }\n", 1),
        ("opt-case-some-fail",
         "func f() { if case .some(let r) = y { g(r?.url) } }\n", 1),
        ("opt-tuple-bind-fail",
         "func f() { if let (r, s) = pair { g(r?.url) } }\n", 1),
        ("opt-for-case-fail",
         "func f() { for case let r? in ys { g(r?.url) } }\n", 1),
        ("opt-switch-case-fail",
         "func f() { switch y { case let r?: g(r?.url) "
         "default: break } }\n", 1),
        ("opt-switch-next-ok",
         "func f() {\n switch y {\n case let r?: g(r)\n"
         " default: g(r?.url)\n }\n}\n", 0),
        ("opt-call-fail",
         "func f() { if let r = y { r?() } }\n", 1),
        ("opt-subscript-fail",
         "func f() { if let r = y { g(r?[0]) } }\n", 1),
        ("opt-leading-comma-fail",
         "func f() { if let a = x\n, let r = y { g(r?.url) } }\n", 1),
        ("opt-ternary-ok",
         "func f() { if let r = y { x = r ? .a : .b } }\n", 0),
        ("sticky-unicode-fail",
         "func f() { if 变量==变量 {} }\n", 1),
        ("sticky-and-fail", "func f() { if a&&b {} }\n", 1),
        ("sticky-or-fail", "func f() { if a||b {} }\n", 1),
        ("sticky-pluseq-fail", "func f() { x+=1 }\n", 1),
        ("sticky-assign-fail", "func f() { x=1 }\n", 1),
        ("sticky-string-member-fail",
         'func f() { if "x"==.a {} }\n', 1),
        ("sticky-ok-spaced",
         "func f() { if a && b || c { x += 1; y = 2 } }\n", 0),
        ("sticky-ok-optional",
         "func f() { g(a?.b ?? c) }\n", 0),
        ("ext-sameline-fail", "extension Foo { var x = 1 }\n", 1),
        ("ext-unowned-fail",
         "extension Foo {\n unowned var x: Bar\n}\n", 1),
        ("ext-observer-fail",
         "extension Foo {\n var x: Int { willSet {} }\n}\n", 1),
        ("ext-getset-ok",
         "extension Foo {\n var x: Int { get { 1 } set {} }\n}\n", 0),
        # 监工 14:53：签名超 80 行/where 超 20 行参数赋值须 FAIL
        ("param-assign-long-sig-fail",
         "func f(\n" + "".join(f"    a{i}: Int,\n" for i in range(85))
         + "    e: Int) {\n    e = 1\n}\n", 1),
        ("param-assign-long-where-fail",
         "func f<T>(e: T) -> Int\n    where T: Equatable\n"
         + "    , T: Hashable\n" * 24
         + "{\n    e = 1\n    return 0\n}\n", 1),
        ("param-init-failable-fail",
         "struct V { init?(_ e: Int) { e = 1 } }\n", 1),
        ("param-init-force-fail",
         "struct V { init!(_ e: Int) { e = 1 } }\n", 1),
        ("param-willset-newline-fail",
         "struct V { var x = 0 { willSet(e)\n { e = 1 } } }\n", 1),
        ("param-set-newline-fail",
         "struct V { var x: Int { get { 1 } set(e)\n"
         " { e = 1 } } }\n", 1),
        ("param-didset-implicit-newline-fail",
         "struct V { var x = 0 { didSet\n"
         " { oldValue = 1 } } }\n", 1),
        ("param-closure-inout-type-fail",
         "struct V { func f(_ e: (inout Int) -> Void)"
         " { e = e } }\n", 1),
        ("param-inout-ok2",
         "struct V { func f(_ e: inout Int) { e = 1 } }\n", 0),
        ("param-assign-protocol-ok",
         "protocol P {\n    func f(e: Int)\n}\n"
         "func g() {\n    var e = 0\n    e = 1\n}\n", 0),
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
        ("closure-self-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { self.setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-generic-def-ok", {
            "RexOverlay": ("Rex.swift",
                           "{ func setSpeed<T>(_ o: T) { }"
                           " func f() { setSpeed(1) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
        ("closure-string-not-call", {
            "RexOverlay": ("Rex.swift",
                           mask_code('{ let s = "setSpeed(false)" }'), 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
        # 监工 14:53：Self./self?./self!. 本家调用须 FAIL，obj. 不误报
        ("closure-Self-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { Self.setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-self-opt-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { self?.setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-self-force-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { self!.setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-obj-call-ok", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { obj. setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
        ("closure-super-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { super.setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-paren-self-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { (self).setSpeed(false) } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-trailing-call-missing", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { setSpeed { } } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 1),
        ("closure-obj-trailing-ok", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { obj.setSpeed { } } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
        ("closure-computed-var-ok", {
            "RexOverlay": ("Rex.swift",
                           "{ var setSpeed: Int { 1 } }", 1),
            "AetherTrialView": ("A.swift",
                                "{ func setSpeed(_ o: Bool) { } }", 1),
        }, 0),
        ("closure-obj-opt-call-ok", {
            "RexOverlay": ("Rex.swift",
                           "{ func f() { obj? . setSpeed(false) } }", 1),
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
    # run347: 同 target 顶层类型重名 = Invalid redeclaration，本地先拦
    for d in ("Sources", "AetherKit", "FSKit", "WidgetKit"):
        seen = {}
        for p in sorted((ROOT / d).rglob("*.swift")):
            masked = mask_code(p.read_text())
            depth = 0
            for n, line in enumerate(masked.split("\n"), 1):
                if depth == 0:
                    m = re.match(
                        r"\s*(?:@\w+\s+)*(?:public\s+|private\s+|fileprivate\s+|"
                        r"internal\s+|open\s+|final\s+)*"
                        r"(struct|class|enum|actor|protocol|typealias)\s+([A-Za-z_]\w*)",
                        line)
                    if m:
                        if m.group(2) in seen:
                            print(f"{p.relative_to(ROOT)}:{n} 顶层类型重名 "
                                  f"{m.group(2)}（首见 {seen[m.group(2)]}）")
                            fail += 1
                        else:
                            seen[m.group(2)] = f"{p.name}:{n}"
                depth += line.count("{") - line.count("}")
    closure_fail = check_player_closure()
    print(f"CLOSURE {'FAIL' if closure_fail else 'PASS'} "
          f"types={len(PLAYER_UI)} fail={closure_fail}")
    fail += closure_fail
    print(f"GATE {'FAIL' if fail else 'PASS'} files={len(files)} fail={fail} warning={warn}")
    return 1 if fail else 0


if __name__ == "__main__":
    sys.exit(main())
