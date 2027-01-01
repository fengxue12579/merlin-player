# -*- coding: utf-8 -*-
"""base.spider 兼容垫片（MerlinPlayer 内嵌 CPython 最小试验）。

TVBox/FongMi Python 源 `from base.spider import Spider` 后继承，
宿主（Chaquopy 沙盒）提供 fetch/post/html/log/loadModule 等。
iOS 内嵌 CPython 没有这层，本垫片用标准库补齐最小面：
- fetch/post: urllib 实现，返回带 .text/.content/.status_code/.headers/.json() 的响应对象
- html: 无 lxml/bs4 时回原文字符串（xpath 类源需另带纯 Python 解析库，见报告缺口）
- log: 结构化打印到 stderr（宿主日志通道）
- loadModule: 从同目录 import 依赖模块
只用标准库，真机与本地 harness 同一份代码。
"""
import importlib
import json
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request


class _Response:
    def __init__(self, status_code, headers, content):
        self.status_code = status_code
        self.headers = headers or {}
        self.content = content or b""

    @property
    def text(self):
        charset = "utf-8"
        ctype = ""
        for k, v in self.headers.items():
            if k.lower() == "content-type":
                ctype = v
                break
        if "charset=" in ctype:
            charset = ctype.split("charset=")[-1].split(";")[0].strip() or charset
        return self.content.decode(charset, errors="ignore")

    def json(self):
        return json.loads(self.text)


class Spider:
    def __init__(self):
        self.extend = None
        self._ctx = ssl.create_default_context()
        self._ctx.check_hostname = False
        self._ctx.verify_mode = ssl.CERT_NONE

    # ---- 宿主兼容面 ----
    def getName(self):
        return self.__class__.__name__

    def getDependence(self):
        return []

    def getProxyUrl(self):
        # TVBox 约定形态：宿主 Swift 侧识别回环 /proxy 地址并
        # 改写到 PyLocalProxyServer 本地端点，再以 query params
        # 调本源 localProxy；9978 本身没有服务在听，不要直连。
        # （2026-12-22 与 PythonSpiderHost 内嵌垫片同步）
        return "http://127.0.0.1:9978/proxy?do=py"

    def setExtendInfo(self, extend):
        self.extend = extend

    def init(self, extend=""):
        self.extend = extend

    def log(self, msg):
        try:
            text = msg if isinstance(msg, str) else json.dumps(msg, ensure_ascii=False)
        except Exception:
            text = str(msg)
        print("[spider] " + text[:2000], file=sys.stderr)

    def loadModule(self, name):
        return importlib.import_module(name)

    def html(self, content):
        # 随包带 bs4（纯 Python）：回 BeautifulSoup 对象，
        # .select/.find_all 类源可用；xpath 需 lxml（C 扩展，
        # 未随包）仍不可用，不假装。bs4 缺失回原文字符串。
        try:
            from bs4 import BeautifulSoup
            return BeautifulSoup(content or "", "html.parser")
        except Exception:
            return content

    # ---- 网络（标准库）----
    def _request(self, url, data=None, headers=None, timeout=15):
        hdrs = dict(headers or {})
        hdrs.setdefault("User-Agent", "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X)")
        body = None
        if data is not None:
            if isinstance(data, (dict, list)):
                body = json.dumps(data).encode("utf-8")
                hdrs.setdefault("Content-Type", "application/json")
            elif isinstance(data, str):
                body = data.encode("utf-8")
            else:
                body = data
        req = urllib.request.Request(url, data=body, headers=hdrs)
        try:
            with urllib.request.urlopen(req, timeout=timeout, context=self._ctx) as r:
                return _Response(r.status, dict(r.headers.items()), r.read())
        except urllib.error.HTTPError as e:
            return _Response(e.code, dict(e.headers.items()) if e.headers else {}, e.read())

    def fetch(self, url, params=None, headers=None, timeout=15):
        if params:
            sep = "&" if "?" in url else "?"
            url = url + sep + urllib.parse.urlencode(params)
        return self._request(url, headers=headers, timeout=timeout)

    def post(self, url, data=None, headers=None, timeout=15, **kw):
        if "json" in kw and data is None:
            data = kw["json"]
        return self._request(url, data=data, headers=headers, timeout=timeout)

    # ---- 接口默认空结构（子类覆盖）----
    def homeContent(self, filter=False):
        return {"class": [], "filters": {}, "list": []}

    def homeVideoContent(self):
        return {"list": []}

    def categoryContent(self, tid, pg, filter=False, extend=None):
        return {"page": int(pg or 1), "pagecount": 1, "limit": 20, "total": 0, "list": []}

    def detailContent(self, ids):
        return {"list": []}

    def searchContent(self, key, quick=False, pg="1"):
        return {"list": []}

    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "url": id}

    def liveContent(self, url):
        return ""

    def localProxy(self, params):
        return [404, "text/plain", b""]

    def isVideoFormat(self, url):
        return any(x in (url or "") for x in (".m3u8", ".mp4"))

    def manualVideoCheck(self):
        return False

    def action(self, action):
        return ""

    def destroy(self):
        pass
