#!/usr/bin/env python3
"""Deck Player: разбор электронных книг для читалки.

Понимает EPUB, FB2, FB2.ZIP и TXT (UTF-8, UTF-16, Windows-1251).
Достаёт название, автора, аннотацию, обложку и текст, разбитый на блоки
(заголовки, абзацы, цитаты, разрывы страниц), плюс оглавление.

Запуск:
  deck-book.py cover <книга> <база>   -> <база>.json и обложка <база>.jpg|png
  deck-book.py text  <книга> <база>   -> то же и текст в <база>.text.json

Только стандартная библиотека Python: скрипт работает внутри песочницы mpv.
"""
import base64
import json
import os
import posixpath
import re
import sys
import zipfile
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from urllib.parse import unquote

WS = re.compile(r"\s+")
CHAPTER_RE = re.compile(r"^(глава|часть|книга|пролог|эпилог|chapter|part|prologue|epilogue)\b", re.I)


def clean(s):
    return WS.sub(" ", s or "").strip()


def local(tag):
    return tag.rsplit("}", 1)[-1] if isinstance(tag, str) else ""


class Book:
    def __init__(self):
        self.title = None
        self.author = None
        self.annotation = None
        self.cover = None  # bytes
        self.blocks = []
        self.toc = []

    def add(self, kind, text=""):
        text = clean(text)
        if kind == "pb":
            if self.blocks and self.blocks[-1][0] != "pb":
                self.blocks.append(["pb", ""])
            return
        if not text:
            return
        if kind in ("h1", "h2", "h3") and len(text) > 160:
            kind = "p"
        self.blocks.append([kind, text])

    def chapter(self, title, at=None):
        title = clean(title)
        if title:
            self.toc.append([title[:120], len(self.blocks) if at is None else at])


# --- EPUB -------------------------------------------------------------------

BLOCK_TAGS = {"p", "div", "li", "blockquote", "section", "article", "h1", "h2", "h3", "h4", "h5", "h6",
              "tr", "dd", "dt", "pre", "figcaption", "table", "ul", "ol", "body", "aside", "header", "footer"}
SKIP_TAGS = {"script", "style", "head", "title", "svg", "math", "nav"}


class XHTML(HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.out = []
        self.buf = []
        self.kind = "p"
        self.skip = 0
        self.quote = 0

    def flush(self):
        t = clean("".join(self.buf))
        self.buf = []
        if t:
            self.out.append([self.kind, t])
        self.kind = "q" if self.quote else "p"

    def handle_starttag(self, tag, attrs):
        if tag in SKIP_TAGS:
            self.skip += 1
            return
        if tag == "br":
            self.flush()
        elif tag in BLOCK_TAGS:
            self.flush()
            if tag == "h1":
                self.kind = "h1"
            elif tag == "h2":
                self.kind = "h2"
            elif tag in ("h3", "h4", "h5", "h6"):
                self.kind = "h3"
            elif tag == "blockquote":
                self.quote += 1
                self.kind = "q"

    def handle_startendtag(self, tag, attrs):
        if tag == "br":
            self.flush()

    def handle_endtag(self, tag):
        if tag in SKIP_TAGS:
            self.skip = max(0, self.skip - 1)
            return
        if tag in BLOCK_TAGS:
            self.flush()
            if tag == "blockquote":
                self.quote = max(0, self.quote - 1)
                self.kind = "q" if self.quote else "p"

    def handle_data(self, data):
        if not self.skip:
            self.buf.append(data)


class NavLinks(HTMLParser):
    """Оглавление EPUB 3 (nav.xhtml): href -> подпись."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.links = []
        self.href = None
        self.text = []

    def handle_starttag(self, tag, attrs):
        if tag == "a":
            self.href = dict(attrs).get("href")
            self.text = []

    def handle_endtag(self, tag):
        if tag == "a" and self.href:
            self.links.append((self.href, clean("".join(self.text))))
            self.href = None

    def handle_data(self, data):
        if self.href is not None:
            self.text.append(data)


def decode_html(data):
    m = re.search(rb'encoding=["\']([\w-]+)', data[:200]) or re.search(rb'charset=["\']?([\w-]+)', data[:2000])
    enc = m.group(1).decode("ascii", "ignore") if m else "utf-8"
    try:
        return data.decode(enc, "replace")
    except LookupError:
        return data.decode("utf-8", "replace")


def read_epub(path, need_text):
    z = zipfile.ZipFile(path)
    names = set(z.namelist())
    opf_path = None
    try:
        for el in ET.fromstring(z.read("META-INF/container.xml")).iter():
            if local(el.tag) == "rootfile":
                opf_path = el.get("full-path")
                break
    except (KeyError, ET.ParseError):
        pass
    if not opf_path:
        opf_path = next((n for n in names if n.lower().endswith(".opf")), None)
    if not opf_path:
        raise ValueError("в EPUB нет описания книги (.opf)")
    base = posixpath.dirname(opf_path)
    opf = ET.fromstring(z.read(opf_path))
    b = Book()
    manifest, spine = {}, []
    cover_id, toc_id = None, None
    for el in opf.iter():
        n = local(el.tag)
        if n == "title" and b.title is None:
            b.title = clean(el.text)
        elif n == "creator" and b.author is None:
            b.author = clean(el.text)
        elif n == "description" and b.annotation is None:
            b.annotation = clean(re.sub(r"<[^>]+>", " ", el.text or ""))
        elif n == "meta" and el.get("name") == "cover":
            cover_id = el.get("content")
        elif n == "item":
            manifest[el.get("id")] = (el.get("href") or "", el.get("media-type") or "", el.get("properties") or "")
        elif n == "itemref":
            spine.append(el.get("idref"))
        elif n == "spine":
            toc_id = el.get("toc")

    def full(href):
        return posixpath.normpath(posixpath.join(base, unquote(href.split("#")[0])))

    cov = next((h for h, mt, pr in manifest.values() if "cover-image" in pr.split()), None)
    if not cov and cover_id in manifest:
        cov = manifest[cover_id][0]
    if not cov:
        cov = next((h for i, (h, mt, pr) in manifest.items()
                    if mt.startswith("image/") and "cover" in (str(i) + h).lower()), None)
    if cov:
        try:
            b.cover = z.read(full(cov))
        except KeyError:
            pass
    if not need_text:
        return b

    titles = {}
    try:
        if toc_id in manifest:
            ncx = ET.fromstring(z.read(full(manifest[toc_id][0])))
            for np in ncx.iter():
                if local(np.tag) != "navPoint":
                    continue
                label, src = None, None
                for ch in np.iter():
                    if local(ch.tag) == "text" and label is None:
                        label = clean(ch.text)
                    elif local(ch.tag) == "content" and src is None:
                        src = ch.get("src")
                if label and src:
                    titles.setdefault(full(src), label)
        for h, mt, pr in manifest.values():
            if "nav" in pr.split():
                nav = NavLinks()
                nav.feed(decode_html(z.read(full(h))))
                navbase = posixpath.dirname(full(h))
                for href, label in nav.links:
                    if label:
                        titles.setdefault(posixpath.normpath(posixpath.join(navbase, unquote(href.split("#")[0]))), label)
    except (KeyError, ET.ParseError):
        pass

    for idref in spine:
        href, mt, _ = manifest.get(idref, ("", "", ""))
        if not href or not ("html" in mt or href.lower().endswith((".htm", ".html", ".xhtml"))):
            continue
        try:
            data = z.read(full(href))
        except KeyError:
            continue
        p = XHTML()
        p.feed(decode_html(data))
        p.close()
        p.flush()
        if not p.out:
            continue
        b.add("pb")
        title = titles.get(full(href)) or next((t for k, t in p.out if k in ("h1", "h2")), None)
        b.chapter(title)
        for kind, text in p.out:
            b.add(kind, text)
    return b


# --- FB2 --------------------------------------------------------------------

def parse_xml(data):
    try:
        return ET.fromstring(data)
    except (ET.ParseError, LookupError, ValueError):
        m = re.match(rb'\s*<\?xml[^>]*encoding=["\']([\w-]+)', data)
        enc = m.group(1).decode("ascii", "ignore") if m else "utf-8"
        try:
            text = data.decode(enc, "replace")
        except LookupError:
            text = data.decode("cp1251", "replace")
        text = re.sub(r"^﻿?\s*<\?xml[^>]*\?>", "", text)
        return ET.fromstring(text)


def text_of(e):
    return clean("".join(e.itertext()))


def read_fb2(data, need_text):
    root = parse_xml(data)
    b = Book()
    binaries = {}
    cover_ref = None
    for el in root:
        n = local(el.tag)
        if n == "binary":
            binaries[el.get("id")] = el.text or ""
        elif n == "description":
            for ti in el:
                if local(ti.tag) != "title-info":
                    continue
                for f in ti:
                    t = local(f.tag)
                    if t == "book-title" and not b.title:
                        b.title = text_of(f)
                    elif t == "author" and not b.author:
                        parts = {local(x.tag): text_of(x) for x in f}
                        name = " ".join(x for x in (parts.get("first-name"), parts.get("middle-name"),
                                                     parts.get("last-name")) if x)
                        b.author = name or parts.get("nickname")
                    elif t == "annotation":
                        b.annotation = " ".join(text_of(p) for p in f) or text_of(f)
                    elif t == "coverpage":
                        for img in f.iter():
                            for k, v in img.attrib.items():
                                if k.endswith("href"):
                                    cover_ref = v.lstrip("#")
    if cover_ref and cover_ref in binaries:
        try:
            b.cover = base64.b64decode(binaries[cover_ref])
        except ValueError:
            pass
    if not need_text:
        return b

    def walk_quote(e):
        for ch in e:
            t = local(ch.tag)
            if t in ("p", "v", "text-author", "subtitle"):
                b.add("q", text_of(ch))
            elif t == "title":
                b.add("h3", text_of(ch))
            elif t in ("stanza", "poem", "cite", "epigraph"):
                walk_quote(ch)

    def walk(e, depth):
        for ch in e:
            t = local(ch.tag)
            if t == "title":
                title = ". ".join(text_of(p) for p in ch if local(p.tag) == "p") or text_of(ch)
                if 1 <= depth <= 2:
                    b.chapter(title)
                b.add("h1" if depth <= 1 else ("h2" if depth == 2 else "h3"), title)
            elif t == "section":
                if depth == 0:
                    b.add("pb")
                walk(ch, depth + 1)
            elif t == "p":
                b.add("p", text_of(ch))
            elif t == "subtitle":
                b.add("h3", text_of(ch))
            elif t in ("epigraph", "cite", "poem", "stanza"):
                walk_quote(ch)
            elif t in ("text-author", "table"):
                b.add("q" if t == "text-author" else "p", text_of(ch))

    for body in root:
        if local(body.tag) == "body" and body.get("name") not in ("notes", "comments"):
            walk(body, 0)
    return b


# --- TXT --------------------------------------------------------------------

def read_txt(path, need_text):
    b = Book()
    b.title = os.path.splitext(os.path.basename(path))[0]
    if not need_text:
        return b
    with open(path, "rb") as f:
        data = f.read(64 * 1024 * 1024)
    if data[:2] in (b"\xff\xfe", b"\xfe\xff"):
        text = data.decode("utf-16", "replace")
    else:
        try:
            text = data.decode("utf-8-sig")
        except UnicodeDecodeError:
            text = data.decode("cp1251", "replace")
    text = text.replace("\r\n", "\n").replace("\r", "\n")
    lines = text.split("\n")
    blank = sum(1 for x in lines if not x.strip())
    if blank > len(lines) / 8:
        paras = [" ".join(x.split("\n")) for x in re.split(r"\n\s*\n", text)]
    else:
        paras = lines
    for para in paras:
        para = clean(para)
        if not para:
            continue
        if len(para) < 80 and CHAPTER_RE.match(para):
            b.add("pb")
            b.chapter(para)
            b.add("h2", para)
        else:
            b.add("p", para)
    return b


# --- общее ------------------------------------------------------------------

def read_book(path, need_text):
    low = path.lower()
    if low.endswith(".epub"):
        return read_epub(path, need_text)
    if low.endswith(".fb2"):
        with open(path, "rb") as f:
            return read_fb2(f.read(), need_text)
    if low.endswith(".zip"):
        with zipfile.ZipFile(path) as z:
            name = next((n for n in z.namelist() if n.lower().endswith(".fb2")), None)
            if not name:
                raise ValueError("в архиве нет .fb2")
            return read_fb2(z.read(name), need_text)
    return read_txt(path, need_text)


def write_json(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False)
    os.replace(tmp, path)


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("cover", "text"):
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    mode, path, base = sys.argv[1:]
    name = os.path.basename(path)
    title = re.sub(r"\.(fb2\.zip|epub|fb2|txt)$", "", name, flags=re.I)
    try:
        b = read_book(path, mode == "text")
    except Exception as e:  # битая книга: всё равно отдаём название, чтобы карточка не мигала
        print("deck-book: %s: %s" % (name, e), file=sys.stderr)
        write_json(base + ".json", {"title": title, "author": None, "cover": None, "error": str(e)})
        sys.exit(1)
    cover = None
    if b.cover and len(b.cover) > 100:
        ext = ".png" if b.cover[:4] == b"\x89PNG" else (".gif" if b.cover[:3] == b"GIF" else ".jpg")
        cover = base + ext
        with open(cover, "wb") as f:
            f.write(b.cover)
    info = {"title": b.title or title, "author": b.author, "annotation": b.annotation, "cover": cover}
    write_json(base + ".json", info)
    if mode == "text":
        if not any(k != "pb" for k, _ in b.blocks):
            print("deck-book: %s: текст не найден" % name, file=sys.stderr)
            sys.exit(1)
        while b.blocks and b.blocks[0][0] == "pb":
            b.blocks.pop(0)
            b.toc = [[t, max(0, i - 1)] for t, i in b.toc]
        info["blocks"] = b.blocks
        info["toc"] = b.toc
        write_json(base + ".text.json", info)


if __name__ == "__main__":
    main()
