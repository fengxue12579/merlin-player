# -*- coding: utf-8 -*-
"""宿主桥：Swift 只传 JSON 字符串进来、拿 JSON 字符串出去。

dispatch(spider_path, method, args_json, extend_json) -> result_json
- 按文件路径加载 spider 模块（源文件可放沙盒，import base.spider 走垫片）
- 实例缓存：同一路径复用一个 Spider 实例（init 只跑一次）；
  文件 mtime/size 变化（用户更新了 .py）自动重载，不用重启 App
- localProxy 归一：TVBox 约定回 [status, contentType, body, headers?]，
  body 可为 bytes/str；统一回 {status, contentType, bodyBase64, headers}
  给 Swift 本地 HTTP 服务回写（播放器只认 http 地址）
- bytes 结果统一标 {"__bytes_b64__": ...}，不让 json default=str 把
  二进制毁成 "b'...'" 字符串
- 异常不抛回 Swift：回 {"__error__": "类型: 信息"}，宿主转人话
本地 harness 与真机内嵌 CPython 共用本文件。
"""
import base64
import importlib.util
import json
import os
import sys
import traceback

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

# key -> (mtime_ns, size, instance)
_INSTANCES = {}


def _load_instance(spider_path, extend):
    key = os.path.abspath(spider_path)
    st = os.stat(key)
    hit = _INSTANCES.get(key)
    if hit and hit[0] == st.st_mtime_ns and hit[1] == st.st_size:
        return hit[2]
    # spider 同目录入 sys.path：源里 import 同目录依赖模块能找到
    spider_dir = os.path.dirname(key)
    if spider_dir not in sys.path:
        sys.path.insert(0, spider_dir)
    # 唯一模块名带 mtime：重载时旧模块不与新模块串符号
    name = "merlin_spider_%x_%x" % (abs(hash(key)), st.st_mtime_ns)
    spec = importlib.util.spec_from_file_location(name, key)
    if spec is None or spec.loader is None:
        raise ImportError("无法加载 spider 文件: " + spider_path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    cls = getattr(mod, "Spider", None)
    if cls is None:
        raise AttributeError("spider 文件无 Spider 类")
    inst = cls()
    if hasattr(inst, "setExtendInfo"):
        try:
            inst.setExtendInfo(extend)
        except Exception:
            pass
    if hasattr(inst, "init"):
        inst.init(extend if extend is not None else "")
    _INSTANCES[key] = (st.st_mtime_ns, st.st_size, inst)
    return inst


def _jsonable(v):
    if isinstance(v, (bytes, bytearray)):
        return {"__bytes_b64__": base64.b64encode(bytes(v)).decode("ascii")}
    if isinstance(v, dict):
        return {str(k): _jsonable(x) for k, x in v.items()}
    if isinstance(v, (list, tuple)):
        return [_jsonable(x) for x in v]
    if isinstance(v, (str, int, float, bool)) or v is None:
        return v
    return str(v)


def _normalize_local_proxy(result):
    """TVBox localProxy 回包三形态归一：
    [status, contentType, body] / [status, contentType, body, headers] /
    已是 dict 则原样补 bodyBase64。"""
    if isinstance(result, dict):
        out = dict(result)
        body = out.pop("body", b"")
        if isinstance(body, str):
            body = body.encode("utf-8")
        out.setdefault("status", 200)
        out.setdefault("contentType", "application/octet-stream")
        out.setdefault("headers", {})
        out["bodyBase64"] = base64.b64encode(body or b"").decode("ascii")
        return out
    if isinstance(result, (list, tuple)) and len(result) >= 3:
        status, ctype, body = result[0], result[1], result[2]
        headers = result[3] if len(result) > 3 and isinstance(result[3], dict) else {}
        if isinstance(body, str):
            body = body.encode("utf-8")
        return {
            "status": int(status),
            "contentType": str(ctype or "application/octet-stream"),
            "headers": {str(k): str(v) for k, v in headers.items()},
            "bodyBase64": base64.b64encode(body or b"").decode("ascii"),
        }
    return {"status": 404, "contentType": "text/plain", "headers": {},
            "bodyBase64": ""}


def dispatch(spider_path, method, args_json="[]", extend_json="null"):
    try:
        args = json.loads(args_json) if args_json else []
        extend = json.loads(extend_json) if extend_json else None
        inst = _load_instance(spider_path, extend)
        fn = getattr(inst, method, None)
        if fn is None:
            return json.dumps({"__error__": "spider 无方法 " + method}, ensure_ascii=False)
        result = fn(*args)
        if method == "localProxy":
            result = _normalize_local_proxy(result)
        return json.dumps(_jsonable(result), ensure_ascii=False)
    except Exception as e:
        traceback.print_exc(file=sys.stderr)
        return json.dumps(
            {"__error__": type(e).__name__ + ": " + str(e)[:500]},
            ensure_ascii=False,
        )
