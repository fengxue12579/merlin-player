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


def check_extension_stored(name, s):
    """run347 停线实锤：extension 不许存属性，static let 亦然
    （App.swift extension Theme { static let surfaceMuted } 本地真错，
    旧门禁全漏）。计算属性（var x: T { ... }）合法不报。"""
    masked = mask_code(s)
    fail = 0
    for m in re.finditer(r"(?m)^extension\s+([A-Za-z_][\w.]*)[^{]*\{", masked):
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
        start = masked[:i].count("\n") + 1
        d = 0
        for k, ln in enumerate(masked[i:j].split("\n")):
            if d == 1 and re.match(
                    r"\s*(?:public\s+|private\s+|fileprivate\s+|internal\s+|"
                    r"final\s+|static\s+|class\s+|weak\s+|lazy\s+)*"
                    r"(let|var)\s+[A-Za-z_]\w*\s*(?::[^={]+)?=[^=]", ln) \
                    and "{" not in ln.split("=")[0]:
                print(f"{name}:{start + k} extension {m.group(1)} 存属性"
                      f"（extension 不许存属性，改计算属性）{ln.strip()[:80]}")
                fail += 1
            d += ln.count("{") - ln.count("}")
    return fail


def check_body_span(name, s):
    """run340/run347 教训：View body 整链过长 type-check 超时。
    >260 行 FAIL 须拆 @ViewBuilder 分支，>170 行 WARN。返回 (fail, warn)。"""
    masked = mask_code(s)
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
        ln = masked[:m.start()].count("\n") + 1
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
    fail = 0
    # ① 同行链式赋值（字符串已抹除，跨行 `x = "s"\\n y =` 不误报）
    chained = re.compile(
        r"(?<![=!<>+\-*/%&|^])=(?!=)[ \t]*"
        r"(?:nil|true|false|-?\d[\d_]*(?:\.\d+)?|\.[A-Za-z]\w*|[A-Za-z_][\w.]*)"
        r"[ \t]*=(?![=>])")
    for m in chained.finditer(masked):
        ln = masked[:m.start()].count("\n") + 1
        print(f"{name}:{ln} 链式/重复赋值 {m.group(0).strip()[:60]}"
              f"（run347 同类，删多余 = …）")
        fail += 1
    # ②③ 作用域帧：重复声明 + let 赋值
    decl_re = re.compile(
        r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*"
        r"(?:public\s+|private(?:\(set\))?\s+|fileprivate\s+|internal\s+|"
        r"open\s+|final\s+|static\s+|class\s+|weak\s+|lazy\s+|override\s+|"
        r"mutating\s+)*(let|var)\s+([A-Za-z_]\w*)(.*)$")
    assign_re = re.compile(r"(?<![\w.])([A-Za-z_]\w*)\s*(?:\+=|-=|\*=|/=|=(?![=>]))")
    frames = [{}]  # name -> (let|var, 声明行)
    pending = []   # if/while let 绑定，挂下一个打开的分支帧
    prev = ""
    for n, line in enumerate(masked.split("\n"), 1):
        stripped = line.strip()
        if re.match(r"(case\b.*|default)\s*:\s*$", stripped):
            frames[-1] = {}  # switch 每 case 独立作用域
        if re.match(r"\s*(?:\}\s*)?(?:else\s+)?(?:if|while)\b", line):
            pending += re.findall(r"\blet\s+([A-Za-z_]\w*)", line)
        elif re.match(r"\s*guard\b", line):
            for bn in re.findall(r"\blet\s+([A-Za-z_]\w*)", line):
                frames[-1].setdefault(bn, ("let", n))
        elif prev.rstrip().endswith((",", "&&", "||")) \
                and re.match(r"\s*let\s+", line):
            pending += re.findall(r"\blet\s+([A-Za-z_]\w*)", line)
        else:
            dm = decl_re.match(line)
            if dm:
                kind, dname, rest = dm.groups()
                # 无初值 let（let x: T）允分支定值，不按常量报赋值
                eff = "let" if kind == "let" and re.search(
                    r"(?<![=!<>])=(?!=)", rest) else "var"
                if dname in frames[-1]:
                    print(f"{name}:{n} 同作用域重复声明 {dname}"
                          f"（首见 :{frames[-1][dname][1]}，run347 同类）")
                    fail += 1
                else:
                    frames[-1][dname] = (eff, n)
            if not re.search(r"\bfunc\s+[A-Za-z_]\w*\s*\(", line):
                for am in assign_re.finditer(line):
                    aname = am.group(1)
                    if re.search(r"\b(?:let|var)\s+$", line[:am.start()]):
                        continue
                    for fr in reversed(frames):
                        if aname in fr:
                            if fr[aname][0] == "let":
                                print(f"{name}:{n} let 常量赋值 {aname}"
                                      f"（声明 :{fr[aname][1]}，run347 同类，"
                                      f"影子绑定改名或改 var）")
                                fail += 1
                            break
        for ch in line:
            if ch == "{":
                frames.append({bn: ("let", n) for bn in pending})
                pending = []
            elif ch == "}":
                if len(frames) > 1:
                    frames.pop()
        if stripped:
            prev = line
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
            ln = masked[:m.start()].count("\n") + 1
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
    赋值合法不报；inout 参数合法不报。字符串/注释已抹除。"""
    masked = mask_code(s)
    lines = masked.split("\n")
    fail = 0
    for i, line in enumerate(lines):
        m = re.search(r"\bfunc\s+(\w+)\s*\(([^)]*)\)", line)
        if not m:
            continue
        params = []
        for part in m.group(2).split(","):
            pm = re.match(r"\s*(?:\w+\s+)?(\w+)\s*:(.*)$", part)
            if pm and "inout" not in pm.group(2):
                params.append(pm.group(1))
        if not params:
            continue
        depth, started, shadowed = 0, False, set()
        for j in range(i, min(len(lines), i + 600)):
            depth += lines[j].count("{") - lines[j].count("}")
            if "{" in lines[j]:
                started = True
            if j >= i:
                shadowed |= set(re.findall(r"\b(?:let|var)\s+(\w+)", lines[j]))
                for pname in params:
                    if pname in shadowed:
                        continue
                    if re.search(rf"(?<![\w.]){pname}\s*(?:\+=|-=|\*=|/=|=(?![=>]))",
                                 lines[j]):
                        print(f"{name}:{j + 1} 参数常量赋值 {pname}"
                              f"（{m.group(1)} 参数影子，改名参数或 var 影子，run351 同类）")
                        fail += 1
            if started and depth <= 0 and j > i:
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
      4343-4348）必编译失败。if/guard let 绑定名在随后 40 行内
      出现 NAME?. -> FAIL（同名 let/var 重声明后不再报；双重可选
      源为已知启发式边界，本仓无此形态）。"""
    masked = mask_code(s)
    lines = masked.split("\n")
    fail = 0
    # ② 解包后可选链
    # 只查显式赋值绑定：简写 if let controller（影子属性）作用域外
    # controller?. 指回可选属性，合法不报（AetherKit/App 多处实锤）
    bind_re = re.compile(
        r"\b(if|guard)\s+let\s+([A-Za-z_]\w*)\s*=(?![=>])")
    depth_start, _d = [], 0
    for _line in lines:
        depth_start.append(_d)
        _d += _line.count("{") - _line.count("}")
    for i, line in enumerate(lines):
        for bm in bind_re.finditer(line):
            bn = bm.group(2)
            if bn == "self":
                continue
            for j in range(i, min(len(lines), i + 41)):
                if j > i and depth_start[j] < depth_start[i]:
                    break  # 出绑定作用域，同名可选属性 ?. 合法
                if bm.group(1) == "if" and j > i \
                        and depth_start[j] <= depth_start[i]:
                    break  # if 块结束
                if j > i and re.search(
                        rf"\b(?:let|var)\s+{bn}\b", lines[j]):
                    break  # 同名重声明，后续 ?. 可能合法
                if re.search(rf"(?<![\w.]){bn}\?\.", lines[j]):
                    print(f"{name}:{j + 1} 解包后可选链 {bn}?."
                          f"（:{i + 1} if/guard let 已解包，改 {bn}.，"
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
    for tname, seg_lines in by_type.items():
        for n, line in seg_lines:
            for prop, owner in unique.items():
                if owner == tname or prop in declared[tname]:
                    continue
                for m in re.finditer(
                        rf"(?<![\w.$]){prop}\b(?!\s*:)", line):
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
    # run347: 同 target 顶层类型重名 = Invalid redeclaration，本地先拦
    for d in ("Sources", "AetherKit", "FSKit"):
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
