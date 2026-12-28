"""iOS embedded Python compatibility shims and HTML selector helpers.

1. Provides `pdfa_json`, `pdfh_json`, `pd_json` for IosQuickJSBridge using
   BeautifulSoup + soupsieve (matching Android QuickJSBridge.kt's Jsoup
   `a&&b&&attr` + `=n` selector chain contract).
2. Registers lightweight pure-Python fallbacks for `lxml.etree` / `lxml.html`
   and `pyquery` when native C extensions are not bundled in the iOS IPA,
   so TVBox Python spiders importing `lxml` or `pyquery` keep working.
"""

import json
import re
import sys
import types

_ATTR_TAILS = {
    "text", "html", "outerhtml", "outer", "innerhtml", "inner",
    "href", "src", "data-src", "data-original", "data-original-src",
    "data-echo", "data-lazy", "data-lazysrc", "data-url", "data-href",
    "data-id", "data-vid", "data-name", "data-title", "data-pic",
    "title", "alt", "onclick", "onlick", "style", "id", "class",
    "key", "value", "poster", "content", "datetime", "url", "pic",
    "name", "actor", "area", "year", "lang", "type", "dir", "num",
    "sort", "remarks", "score", "vod_id", "author", "date", "width",
    "height", "srcset", "data-srcset",
}

_KNOWN_TAGS = {
    "html", "head", "body", "div", "span", "a", "img", "ul", "ol",
    "li", "dl", "dt", "dd", "p", "h1", "h2", "h3", "h4", "h5", "h6",
    "table", "tr", "td", "th", "tbody", "thead", "tfoot", "em",
    "strong", "b", "i", "u", "s", "small", "big", "section",
    "article", "header", "footer", "nav", "main", "aside", "video",
    "audio", "source", "iframe", "script", "style", "form", "input",
    "button", "select", "option", "textarea", "label", "br", "hr",
    "figure", "figcaption", "picture", "time", "font", "center",
    "pre", "code", "svg", "canvas", "amp-img", "ins", "sup", "sub",
}

_INDEX_TAIL = re.compile(r"^(.*?)=(\d+)$")
_EQ_PSEUDO = re.compile(r":eq\((\d+)\)")


def _is_attr_tail(part):
    p = part.strip()
    if not p:
        return False
    for ch in p:
        if not (ch.isalnum() or ch in "-_:"):
            return False
    if p.endswith(":"):
        return False
    lower = p.lower()
    if lower in _ATTR_TAILS:
        return True
    if ":" in lower:
        return False
    return lower not in _KNOWN_TAGS


def _split_chain(rule):
    parts = [p.strip() for p in str(rule or "").split("&&") if p.strip()]
    if not parts:
        return [], "Text"
    if len(parts) == 1:
        return [parts[0]], "Text"
    if _is_attr_tail(parts[-1]):
        return parts[:-1], parts[-1]
    return parts, "Text"


def _select_one_step(element, selector):
    eq_idx = -1
    m = _EQ_PSEUDO.search(selector)
    if m:
        eq_idx = int(m.group(1))
        selector = _EQ_PSEUDO.sub("", selector).strip()
    try:
        hits = [element] if not selector else element.select(selector)
    except Exception:
        return []
    if eq_idx >= 0:
        return [hits[eq_idx]] if eq_idx < len(hits) else []
    return hits


def _select_chain(doc, selectors):
    current = [doc]
    for selector in selectors:
        base = selector
        idx = -1
        m = _INDEX_TAIL.match(selector)
        if m:
            base = m.group(1)
            idx = int(m.group(2))
        nxt = []
        for elem in current:
            hits = _select_one_step(elem, base)
            if idx >= 0:
                if idx < len(hits):
                    nxt.append(hits[idx])
            else:
                nxt.extend(hits)
        if not nxt:
            return []
        current = nxt
    return current


def _extract_attr(element, attr):
    key = (attr or "").lower()
    if key in ("", "text"):
        return element.get_text(" ", strip=True)
    if key in ("html", "outerhtml", "outer"):
        return str(element)
    if key in ("innerhtml", "inner"):
        return element.decode_contents()
    val = element.get(attr)
    if val is None:
        val = element.get(key)
    if isinstance(val, list):
        return " ".join(str(x) for x in val)
    return "" if val is None else str(val)


def _parse_soup(html_text):
    from bs4 import BeautifulSoup
    return BeautifulSoup(html_text or "", "html.parser")


def pdfa_json(arg_json):
    try:
        obj = json.loads(arg_json or "{}")
        doc = _parse_soup(obj.get("html", ""))
        selectors, _ = _split_chain(obj.get("selector", ""))
        elements = _select_chain(doc, selectors)
        return json.dumps([str(e) for e in elements], ensure_ascii=False)
    except Exception:
        return "[]"


def pdfh_json(arg_json):
    try:
        obj = json.loads(arg_json or "{}")
        doc = _parse_soup(obj.get("html", ""))
        selectors, attr = _split_chain(obj.get("selector", ""))
        hits = _select_chain(doc, selectors)
        if not hits:
            return ""
        return _extract_attr(hits[0], attr)
    except Exception:
        return ""


def pd_json(arg_json):
    try:
        obj = json.loads(arg_json or "{}")
        doc = _parse_soup(obj.get("html", ""))
        selector = obj.get("selector", "")
        attr_arg = obj.get("attr", "")
        if attr_arg:
            selectors, _ = _split_chain(selector)
            hits = _select_chain(doc, selectors)
            return _extract_attr(hits[0], attr_arg) if hits else ""
        selectors, attr = _split_chain(selector)
        hits = _select_chain(doc, selectors)
        return _extract_attr(hits[0], attr) if hits else ""
    except Exception:
        return ""


# ---------------------------------------------------------------------------
# Pure-Python lxml / pyquery fallback shim (only used when native C extensions
# are unavailable on iOS).
# ---------------------------------------------------------------------------


class _SoupNode:
    """Minimal lxml Element adapter backed by BeautifulSoup."""

    def __init__(self, tag):
        self._tag = tag

    @property
    def tag(self):
        return getattr(self._tag, "name", "") or ""

    @property
    def text(self):
        return self._tag.string if hasattr(self._tag, "string") else ""

    @property
    def attrib(self):
        return getattr(self._tag, "attrs", {}) or {}

    def get(self, key, default=None):
        val = self.attrib.get(key, default)
        if isinstance(val, list):
            return " ".join(str(x) for x in val)
        return val

    def text_content(self):
        return self._tag.get_text()

    def cssselect(self, expr):
        try:
            return [_SoupNode(e) for e in self._tag.select(expr)]
        except Exception:
            return []

    def xpath(self, expr):
        return _eval_simple_xpath(self._tag, expr)

    def __str__(self):
        return str(self._tag)


def _match_pred(tag, pred):
    pred = pred.strip()
    if not pred:
        return True
    m_contains = re.match(r"contains\(@([a-zA-Z0-9_-]+)\s*,\s*['\"]([^'\"]*)['\"]\)", pred)
    if m_contains:
        attr, needle = m_contains.group(1), m_contains.group(2)
        val = tag.get(attr, "")
        if isinstance(val, list):
            val = " ".join(val)
        return needle in str(val)
    m_eq = re.match(r"@([a-zA-Z0-9_-]+)\s*=\s*['\"]([^'\"]*)['\"]", pred)
    if m_eq:
        attr, expected = m_eq.group(1), m_eq.group(2)
        val = tag.get(attr, "")
        if isinstance(val, list):
            val = " ".join(val)
        return str(val) == expected
    m_has = re.match(r"@([a-zA-Z0-9_-]+)$", pred)
    if m_has:
        return tag.has_attr(m_has.group(1))
    return True


def _eval_simple_xpath(root, expr):
    expr = (expr or "").strip()
    if not expr:
        return []
    if "|" in expr and not re.search(r"['\"][^'\"]*\|", expr):
        out = []
        for sub in expr.split("|"):
            out.extend(_eval_simple_xpath(root, sub.strip()))
        return out
    if expr.startswith("string(") and expr.endswith(")"):
        inner = _eval_simple_xpath(root, expr[7:-1].strip())
        if not inner:
            return ""
        first = inner[0]
        return first if isinstance(first, str) else first.text_content()

    # Tokenize leading // or /
    steps = []
    pos = 0
    s = expr
    if s.startswith("."):
        s = s[1:]
    while pos < len(s):
        if s[pos:pos + 2] == "//":
            axis = "desc"
            pos += 2
        elif s[pos] == "/":
            axis = "child"
            pos += 1
        else:
            axis = "child"
        # Read until next / outside brackets/quotes
        depth = 0
        quote = None
        start = pos
        while pos < len(s):
            ch = s[pos]
            if quote:
                if ch == quote:
                    quote = None
            elif ch in ("'", '"'):
                quote = ch
            elif ch == "[":
                depth += 1
            elif ch == "]":
                depth = max(0, depth - 1)
            elif ch == "/" and depth == 0:
                break
            pos += 1
        token = s[start:pos].strip()
        if token:
            steps.append((axis, token))

    nodes = [root]
    for axis, token in steps:
        if token == "text()":
            out = []
            for n in nodes:
                if axis == "desc":
                    txt = n.get_text()
                    if txt:
                        out.append(txt)
                else:
                    for ch in n.children:
                        if isinstance(ch, str) and ch:
                            out.append(str(ch))
            return out
        if token.startswith("@"):
            attr = token[1:]
            out = []
            for n in nodes:
                val = n.get(attr)
                if val is not None:
                    out.append(" ".join(val) if isinstance(val, list) else str(val))
            return out

        m = re.match(r"^([a-zA-Z0-9_:*.-]+)(.*)$", token)
        if not m:
            return []
        tag_name = m.group(1)
        preds = re.findall(r"\[([^\]]+)\]", m.group(2))
        nxt = []
        for n in nodes:
            if not hasattr(n, "find_all"):
                continue
            search_name = None if tag_name == "*" else tag_name
            found = n.find_all(search_name, recursive=(axis == "desc"))
            filtered = []
            idx_filter = None
            for p in preds:
                if p.strip().isdigit():
                    idx_filter = int(p.strip()) - 1
            for cand in found:
                ok = True
                for p in preds:
                    if p.strip().isdigit():
                        continue
                    if not _match_pred(cand, p):
                        ok = False
                        break
                if ok:
                    filtered.append(cand)
            if idx_filter is not None:
                if 0 <= idx_filter < len(filtered):
                    nxt.append(filtered[idx_filter])
            else:
                nxt.extend(filtered)
        nodes = nxt
        if not nodes:
            return []
    return [_SoupNode(n) for n in nodes]


class _PyQueryShim:
    """Minimal PyQuery adapter backed by BeautifulSoup + soupsieve."""

    def __init__(self, context=""):
        from bs4 import BeautifulSoup, Tag
        if isinstance(context, _PyQueryShim):
            self._nodes = list(context._nodes)
        elif isinstance(context, Tag):
            self._nodes = [context]
        elif isinstance(context, list):
            self._nodes = [n for n in context if isinstance(n, Tag)]
        else:
            soup = BeautifulSoup(str(context or ""), "html.parser")
            self._nodes = [soup]

    def __call__(self, selector):
        return self.find(selector)

    def find(self, selector):
        out = []
        for n in self._nodes:
            try:
                out.extend(_select_one_step(n, selector))
            except Exception:
                pass
        return _PyQueryShim(out)

    def items(self, selector=None):
        target = self.find(selector) if selector else self
        for n in target._nodes:
            yield _PyQueryShim([n])

    def eq(self, idx):
        try:
            return _PyQueryShim([self._nodes[idx]])
        except Exception:
            return _PyQueryShim([])

    def text(self):
        return " ".join(n.get_text(" ", strip=True) for n in self._nodes).strip()

    def html(self):
        if not self._nodes:
            return ""
        return self._nodes[0].decode_contents()

    def outer_html(self):
        return "".join(str(n) for n in self._nodes)

    def attr(self, name, value=None):
        if not self._nodes:
            return "" if value is None else self
        if value is not None:
            self._nodes[0][name] = value
            return self
        val = self._nodes[0].get(name)
        if isinstance(val, list):
            return " ".join(str(x) for x in val)
        return "" if val is None else str(val)

    def remove(self, selector=None):
        targets = self.find(selector)._nodes if selector else self._nodes
        for n in targets:
            try:
                n.decompose()
            except Exception:
                pass
        return self

    def __len__(self):
        return len(self._nodes)

    def __bool__(self):
        return bool(self._nodes)

    def __iter__(self):
        return iter(self._nodes)

    def __str__(self):
        return self.outer_html()


def _install_lxml_shim():
    try:
        import lxml.etree  # noqa: F401
        return
    except Exception:
        pass
    lxml_mod = types.ModuleType("lxml")
    etree_mod = types.ModuleType("lxml.etree")
    html_mod = types.ModuleType("lxml.html")

    def _html_parse(text):
        from bs4 import BeautifulSoup
        if isinstance(text, bytes):
            text = text.decode("utf-8", "ignore")
        return _SoupNode(BeautifulSoup(text or "", "html.parser"))

    def _tostring(node, encoding="unicode", **kwargs):
        s = str(node)
        if encoding == "unicode":
            return s
        return s.encode(encoding or "utf-8", "ignore")

    etree_mod.HTML = _html_parse
    etree_mod.fromstring = _html_parse
    etree_mod.tostring = _tostring
    html_mod.fromstring = _html_parse
    html_mod.tostring = _tostring
    lxml_mod.etree = etree_mod
    lxml_mod.html = html_mod
    sys.modules["lxml"] = lxml_mod
    sys.modules["lxml.etree"] = etree_mod
    sys.modules["lxml.html"] = html_mod


def _install_pyquery_shim():
    try:
        import pyquery  # noqa: F401
        return
    except Exception:
        pass
    pq_mod = types.ModuleType("pyquery")
    pq_mod.PyQuery = _PyQueryShim
    sys.modules["pyquery"] = pq_mod


def install_shims():
    _install_lxml_shim()
    _install_pyquery_shim()
