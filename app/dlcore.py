# dlcore.py —— App 内嵌的通用下载器（yt-dlp），逻辑来自 phone/dl.py
# Swift 通过 PythonBridge 调用这里的函数，参数和返回值都是 JSON 字符串。
#
# 与 dl.py 的区别：iOS 上没有 ffmpeg，所以视频和音频分开的网站（B 站、YouTube 等）
# 会把两条流分别下载下来，由 Swift 端用 AVFoundation 合并。
#
# 下载分两步：probe 只解析（拿到标题、作者、作品 ID），fetch 才真正下载。
# 这样 App 可以在下载之前先查重、选相册。两步之间的解析结果存在 _PENDING 里。
# 文件最后一部分是 gallery-dl：列出帖子里的全部图片和视频（图文混排），不下载。
# 多图 / 多视频帖子、合集里的每一项都会下载（最多 MAX_ENTRIES 项）。

import copy
import json
import os
import sys
import traceback

# iPhone 能直接播放、AVFoundation 能合并的视频编码：H.264 和 HEVC。
# VP9 / AV1 相册不认，也合并不了，只在没有别的选择时才用
_OK = "vcodec~='^(avc|hvc|hev)'"

# 清晰度优先：先比分辨率，再比帧率；分辨率和帧率都一样时选 H.264（兼容性最好），
# 所以只有在 HEVC 能给出更高清晰度时才会用 HEVC（比如 B 站的 4K）
FORMAT_SORT = ["res", "fps", "vcodec:h264"]


def _format(max_h):
    """max_h 是清晰度上限（画面高度），0 / None = 不限，取网站给的最高清晰度"""
    h = f"[height<={int(max_h)}]" if max_h else ""
    return (
        f"bv*[{_OK}]{h}+ba[ext=m4a]/"   # 视频和音频分开的网站（B 站、YouTube）：最高清的视频 + m4a 音频
        f"b[{_OK}]{h}/"                 # 音视频在一个文件里的
        f"b[ext=mp4]{h}/"
        f"bv*{h}+ba/"                   # 其它编码：能下载，但 iPhone 多半合并不了或相册不收
        "b"
    )


class _Log:
    """把 yt-dlp 的输出写进日志文件，Swift 端每隔半秒读一次显示进度"""

    def __init__(self, path):
        self.fp = open(path, "a", encoding="utf-8") if path else None

    def write(self, msg):
        if self.fp:
            self.fp.write(msg.rstrip() + "\n")
            self.fp.flush()

    # yt-dlp logger 接口
    def debug(self, msg):
        if not msg.startswith("[debug] "):
            self.write(msg)

    def info(self, msg):
        self.write(msg)

    def warning(self, msg):
        self.write("警告：" + msg)

    def error(self, msg):
        self.write("错误：" + msg)

    def close(self):
        if self.fp:
            self.fp.close()


class _Cancel:
    """取消标志：Swift 端在用户点「取消」时建一个空文件。
    Python 调用没法从外面打断，只能在进度回调和各步骤之间自己检查"""

    def __init__(self, path):
        self.path = path

    def hit(self):
        return bool(self.path) and os.path.exists(self.path)


def _progress(log, cancel):
    last = {"pct": -10}

    def hook(d):
        if cancel.hit():
            import yt_dlp
            raise yt_dlp.utils.DownloadCancelled("已取消")
        if d.get("status") == "downloading":
            total = d.get("total_bytes") or d.get("total_bytes_estimate") or 0
            done = d.get("downloaded_bytes") or 0
            if total:
                pct = int(done * 100 / total)
                if pct >= last["pct"] + 10:
                    last["pct"] = pct
                    log.write(f"下载中 {pct}%（{done // 1048576} / {total // 1048576} MB）")
        elif d.get("status") == "finished":
            last["pct"] = -10
            log.write("一条流下载完成")

    return hook


def version(_=None):
    import yt_dlp
    return json.dumps({
        "yt_dlp": yt_dlp.version.__version__,
        "python": sys.version.split()[0],
        "source": os.path.dirname(os.path.dirname(yt_dlp.__file__)),
    }, ensure_ascii=False)


def reload(args_json):
    """更新 yt-dlp 之后重新加载：清掉已导入的模块，按新的 sys.path 重新导入"""
    a = json.loads(args_json or "{}")
    zip_path = a.get("zip")
    sys.path[:] = [p for p in sys.path if not p.endswith("yt-dlp.zip")]
    if zip_path and os.path.exists(zip_path):
        sys.path.insert(0, zip_path)
    for name in list(sys.modules):
        if name == "yt_dlp" or name.startswith("yt_dlp."):
            del sys.modules[name]
    return version()


# 一个链接最多保存多少项的默认值。多图 / 多视频帖子远小于这个数（Instagram 最多 20、微博 18）；
# 只是防止贴了一个几百集的合集链接时一口气全下。用户可以在设置里改，也可以设成不限
MAX_ENTRIES = 100


def _limit(a):
    """这一次的上限：参数 max_entries，0 = 不限（返回 None），没传就用默认值"""
    v = a.get("max_entries")
    if v is None:
        return MAX_ENTRIES
    v = int(v)
    return v if v > 0 else None

# probe 解析好、等 fetch 来下载的内容（同一个解释器里，两次调用之间一直在）
_PENDING = None


def _fail(msg):
    return json.dumps({"ok": False, "error": msg}, ensure_ascii=False)


def _cancelled():
    return json.dumps({"ok": False, "error": "已取消", "cancelled": True}, ensure_ascii=False)


def _opts(a, log, cancel, ck, out_dir=None):
    opts = {
        "outtmpl": os.path.join(out_dir or a["out_dir"], "%(extractor_key)s_%(id)s.f%(format_id)s.%(ext)s"),
        "format": a.get("format") or _format(a.get("max_height")),
        "format_sort": FORMAT_SORT,
        "noplaylist": True,  # 链接同时指向一个视频和它所在的合集时，只要这个视频
        "playlistend": _limit(a),
        "restrictfilenames": True,
        "overwrites": True,
        "logger": log,
        "progress_hooks": [_progress(log, cancel)],
        "noprogress": True,  # 进度由 _progress 每 10% 写一行
        "cachedir": a.get("cache_dir") or False,
    }
    if ck:
        opts["cookiefile"] = ck
    if a.get("generic") is False:
        # 不用 yt-dlp 的「通用」兜底（它会把任何网页都当成可能有视频去试）：不认识的网站直接报不支持
        opts["allowed_extractors"] = ["default", "-generic"]
    return opts


def supports(args_json):
    """这个网址有没有专门的提取器（不联网，只看网址的样子）。
    参数：url, gdl_zip
    返回：{"ytdlp": yt-dlp 里认它的提取器名字或 null, "gallery": gallery-dl 里的名字或 null}
    两个都是 null = 不支持的网站。yt-dlp 的「通用」提取器不算：它对任何网址都说行"""
    a = json.loads(args_json)
    url = a["url"]
    out = {"ytdlp": None, "gallery": None}
    try:
        from yt_dlp.extractor import gen_extractor_classes
        for ie in gen_extractor_classes():
            if ie.ie_key() != "Generic" and ie.suitable(url):
                out["ytdlp"] = ie.IE_NAME
                break
    except Exception as e:
        out["ytdlp_error"] = f"{type(e).__name__}: {e}"
    try:
        _gdl_path(a.get("gdl_zip"))
        from gallery_dl import extractor
        found = extractor.find(url)
        if found is not None:
            out["gallery"] = getattr(found, "category", None) or "gallery-dl"
    except Exception as e:
        out["gallery_error"] = f"{type(e).__name__}: {e}"
    return json.dumps(out, ensure_ascii=False)


def _strip(info):
    """去掉上一次选格式 / 下载留下的字段，得到可以重新处理的原始信息"""
    raw = dict(info)
    for k in ("requested_formats", "requested_downloads"):
        raw.pop(k, None)
    return raw


def _extract(url, opts):
    """只解析不下载。返回（[(原始信息, 选好格式的信息), ...]，帖子 / 合集本身的信息或 None）。
    多图 / 多视频帖子、合集里的每一项都在列表里"""
    import yt_dlp
    _patch_bilibili()
    with yt_dlp.YoutubeDL(opts) as ydl:
        # 「原始信息」必须是解析到底、带格式列表的那一份：短链（b23.tv 等）第一层只是一个跳转，
        # 拿它去下载的话每条流都会重新解析一遍，_compat 也找不到格式、补不上请求头
        done = ydl.extract_info(url, download=False)
        if done.get("_type") in ("playlist", "multi_video"):
            entries = [e for e in (done.get("entries") or []) if e]
            if not entries:
                raise Exception("这个链接里没有可下载的视频")
            return [(_strip(e), e) for e in entries], done
        return [(_strip(done), done)], None


def _compat(info):
    """个别网站的下载地址要多带一个请求头才给下（yt-dlp 还没修的已知问题，修了以后可以删）。
    B 站：*.bilivideo.com 的地址前面有一层防火墙，请求里没有 Range 头就回 HTTP 567
    （yt-dlp issue #17847）。给这些地址补上「从头开始」的 Range 头，原有的请求头（Referer）要一起带上：
    格式自己有 http_headers 时 yt-dlp 就不再用作品那一层的了"""
    from urllib.parse import urlsplit
    base = info.get("http_headers") or {}
    for f in info.get("formats") or []:
        u = f.get("url")
        host = (urlsplit(u).hostname or "") if isinstance(u, str) else ""
        if host.endswith(".bilivideo.com"):
            f["http_headers"] = {**base, **(f.get("http_headers") or {}), "Range": "bytes=0-"}
    return info


def _patch_bilibili():
    """B 站接口给每条音视频流都附了几个备用地址（backupUrl，B 站自己的其它服务器），yt-dlp 只用主地址。
    在中国大陆以外（用户在吉隆坡碰到过），分到的主地址有时直接回 HTTP 403，备用地址却能下。
    这里把备用地址记在格式的 _backup_urls 里，_download 在主地址失败时按顺序换着试。
    只是多记一份 B 站自己给的地址，不改请求、不伪造任何东西"""
    try:
        from yt_dlp.extractor import bilibili
    except Exception:
        return
    base = getattr(bilibili, "BilibiliBaseIE", None)
    if base is None or getattr(base, "_app_backup_urls", False) or not hasattr(base, "extract_formats"):
        return
    original = base.extract_formats

    def extract_formats(self, play_info, *args, **kwargs):
        formats = original(self, play_info, *args, **kwargs)
        try:
            dash = (play_info or {}).get("dash") or {}
            streams = list(dash.get("video") or []) + list(dash.get("audio") or [])
            streams += list((dash.get("dolby") or {}).get("audio") or [])
            flac = (dash.get("flac") or {}).get("audio")
            if isinstance(flac, dict):
                streams.append(flac)
            backups = {}
            for st in streams:
                if not isinstance(st, dict):
                    continue
                main = st.get("baseUrl") or st.get("base_url") or st.get("url")
                alt = [u for u in (st.get("backupUrl") or st.get("backup_url") or []) if isinstance(u, str)]
                if main and alt:
                    backups[main] = alt
            for f in formats or []:
                if f.get("url") in backups:
                    f["_backup_urls"] = backups[f["url"]]
        except Exception:
            pass  # 记不下来就算了，照常用主地址
        return formats

    base.extract_formats = extract_formats
    base._app_backup_urls = True


def _download(raw, chosen, opts):
    """把选好的每条流分别下载下来（音视频分开的由 Swift 端合并）。
    主地址下载失败、而网站给了备用地址时（B 站），换备用地址再试"""
    import yt_dlp
    parts = chosen.get("requested_formats") or [chosen]
    streams = []
    log = opts.get("logger")
    for f in parts:
        one = dict(opts, format=f["format_id"])
        backups = [None] + list(f.get("_backup_urls") or [])  # None = 主地址
        for k, alt in enumerate(backups):
            info = _strip(copy.deepcopy(raw))
            if alt:
                for g in info.get("formats") or []:
                    if g.get("format_id") == f["format_id"]:
                        g["url"] = alt
                if log:
                    log.write(f"换用 B 站给的备用地址（{k} / {len(backups) - 1}）")
            try:
                with yt_dlp.YoutubeDL(one) as ydl:
                    res = ydl.process_ie_result(_compat(info), download=True)
                    dl = (res.get("requested_downloads") or [{}])[0]
                    path = dl.get("filepath") or ydl.prepare_filename(res)
                break
            except yt_dlp.utils.DownloadCancelled:
                raise
            except Exception as e:
                if k == len(backups) - 1:
                    raise
                if log:
                    log.write(f"这个地址下载失败：{e}")
        streams.append({
            "path": path,
            "ext": f.get("ext"),
            "vcodec": f.get("vcodec") or "none",
            "acodec": f.get("acodec") or "none",
        })
    return streams


def _choose(chosen, opts):
    """按 opts 里的清晰度重新选一次格式（不联网：用的是已经解析好的格式列表）"""
    import yt_dlp
    with yt_dlp.YoutubeDL(dict(opts, logger=_Log(None))) as ydl:
        return ydl.process_ie_result(_strip(copy.deepcopy(chosen)), download=False)


def _heights(items):
    """这些视频一共有哪些清晰度可选（画面高度，从高到低）"""
    found = set()
    for _, chosen in items:
        for f in chosen.get("formats") or []:
            if f.get("height") and (f.get("vcodec") or "none") != "none":
                found.add(int(f["height"]))
    return sorted(found, reverse=True)


def _links(chosen):
    """选中的每条流的下载地址（音视频分开的有两条）"""
    out = []
    for f in chosen.get("requested_formats") or [chosen]:
        u = f.get("url") or f.get("manifest_url")
        if isinstance(u, str) and u.startswith("http"):
            out.append(u)
    return out


# 「每种清晰度的下载地址」最多算这么多次（项数 × 清晰度档数），再多就只给最高清晰度的
_LINK_BUDGET = 150


def _links_by_height(items, heights, opts):
    """{"0": [[第 1 项的地址…], [第 2 项的…]], "1080": […]}，"0" 是不限（最高清晰度）"""
    out = {"0": [_links(chosen) for _, chosen in items]}
    if len(heights) < 2 or len(items) * len(heights) > _LINK_BUDGET:
        return out
    for h in heights:
        try:
            o = dict(opts, format=_format(h))
            out[str(h)] = [_links(_choose(chosen, o)) for _, chosen in items]
        except Exception:
            pass  # 算不出来就不给这一档的地址，不影响下载
    return out


def _account(ck):
    return "使用账号：" + (os.path.basename(ck) if ck else "无（游客）")


def _meta(items, top):
    """作品信息。多项时作品 ID 和标题用帖子本身的（查重按帖子算），作者等信息以第 1 项为准"""
    first = items[0][1]
    multi = top if (top and len(items) > 1) else {}

    def g(*keys):
        for src in (first, top or {}):
            for k in keys:
                if src.get(k):
                    return src[k]
        return None

    ident = multi.get("id") or first.get("id")
    key = g("extractor_key") or ""
    return {
        "id": ident,
        "title": multi.get("title") or first.get("title") or ident,
        "extractor": key,
        # 作者：昵称可能重复，ID 通常唯一（相册归类用）
        "uploader": g("uploader", "channel", "creator"),
        "uploader_ids": [str(x) for x in (g("uploader_id"), g("channel_id")) if x],
        # Instagram 的 uploader_id 是数字，用户名（@ 后面那个）在 channel 里
        "handle": g("channel") if key.startswith("Instagram") else None,
        "timestamp": g("timestamp", "release_timestamp"),
        "upload_date": g("upload_date"),
        # 封面图（B 站的就是原始尺寸的封面）
        "thumbnail": g("thumbnail"),
    }


def probe(args_json):
    """第一步：只解析。
    参数：url, out_dir, cookies（按顺序尝试的 cookies 文件列表，null 表示游客）, log, cache_dir, cancel,
          max_height（清晰度上限，0 = 不限）, max_entries（一个链接最多几项，0 = 不限）,
          format（直接指定 yt-dlp 的格式串，一般不用）,
          generic（false = 不用 yt-dlp 的通用兜底，不认识的网站直接报错；App 里固定传 false）
    返回：{"ok": true, "id", "title", "extractor", "uploader", ...,
           "entries": 链接里的项数, "more": 是否可能还有超出 MAX_ENTRIES 的没算进来,
           "heights": 可选的清晰度（画面高度，从高到低）,
           "links": {"0": 每一项在最高清晰度下的下载地址, "1080": …}}"""
    global _PENDING
    _PENDING = None
    a = json.loads(args_json)
    log = _Log(a.get("log"))
    cancel = _Cancel(a.get("cancel"))
    try:
        cookies = a.get("cookies") or [None]
        last_err = None
        for i, ck in enumerate(cookies):
            if cancel.hit():
                return _cancelled()
            log.write(_account(ck))
            try:
                items, top = _extract(a["url"], _opts(a, log, cancel, ck))
            except Exception as e:  # 这个账号不行就换下一个，全部失败再报错
                last_err = e
                log.write(f"失败：{e}")
                continue
            _PENDING = {"args": a, "cookies": cookies, "index": i, "items": items}
            limit = _limit(a)
            heights = _heights(items)
            return json.dumps(dict(_meta(items, top), ok=True, entries=len(items),
                                   more=bool(limit) and len(items) >= limit,
                                   heights=heights,
                                   links=_links_by_height(items, heights, _opts(a, log, cancel, ck))),
                              ensure_ascii=False)
        return _fail(str(last_err))
    except Exception as e:
        log.write(traceback.format_exc())
        return _fail(f"{type(e).__name__}: {e}")
    finally:
        log.close()


def fetch(args_json):
    """第二步：下载 probe 解析好的内容，链接里的每一项都下载。
    参数：log, cancel, limit（只下载前几项；不传就是全部）, only（只下载这几项，从 1 数起；预览页勾选的）,
          max_height（预览页选的清晰度，0 = 不限；不传就用 probe 时的）
    返回：{"ok": true, "items": [{"streams": [{"path", "vcodec", "acodec", "ext"}], "urls": 下载地址} 或 {"error": "..."}, ...]}
    每一项放在各自的子文件夹里。某一项失败不影响其它项，失败的那一项带 error。
    用解析成功的那个账号下载；一项都没成功就按顺序换后面的账号，重新解析再下载"""
    global _PENDING
    p, _PENDING = _PENDING, None
    if not p:
        return _fail("没有待下载的内容")
    b = json.loads(args_json or "{}")
    a = p["args"]
    log = _Log(b.get("log") or a.get("log"))
    cancel = _Cancel(b.get("cancel") or a.get("cancel"))
    limit = b.get("limit")
    only = b.get("only")
    # 预览页选的清晰度：传了就按它重新选格式（对这次的所有视频生效），0 = 不限
    height = b.get("max_height")
    if height is not None:
        a = dict(a, max_height=int(height))
    try:
        cookies = p["cookies"]
        items = p["items"]
        last_err = None
        for i in range(p["index"], len(cookies)):
            if cancel.hit():
                return _cancelled()
            if i > p["index"]:
                log.write(_account(cookies[i]))
                try:
                    items, _ = _extract(a["url"], _opts(a, log, cancel, cookies[i]))
                except Exception as e:
                    last_err = e
                    log.write(f"失败：{e}")
                    continue
            todo = list(enumerate(items, 1))
            if only is not None:
                wanted = {int(x) for x in only}
                todo = [(n, it) for n, it in todo if n in wanted]
            elif limit:
                todo = todo[:limit]
            out = []
            for k, (n, (raw, chosen)) in enumerate(todo, 1):
                if cancel.hit():
                    return _cancelled()
                if len(todo) > 1:
                    log.write(f"第 {k} / {len(todo)} 项")
                sub = os.path.join(a["out_dir"], f"{n:03d}")
                os.makedirs(sub, exist_ok=True)
                try:
                    o = _opts(a, log, cancel, cookies[i], sub)
                    if height is not None:
                        chosen = _choose(chosen, o)
                    out.append({"streams": _download(raw, chosen, o), "urls": _links(chosen)})
                except Exception as e:
                    if cancel.hit():
                        return _cancelled()
                    last_err = e
                    log.write(f"失败：{e}")
                    out.append({"error": str(e)})
            if any("streams" in o for o in out):
                return json.dumps({"ok": True, "items": out}, ensure_ascii=False)
        return _fail(str(last_err))
    except Exception as e:
        log.write(traceback.format_exc())
        return _fail(f"{type(e).__name__}: {e}")
    finally:
        log.close()


# ---------------------------------------------------------------- gallery-dl：图片和图文混排
#
# yt-dlp 只管视频。gallery-dl（开源，GPL-2.0）会把一个帖子里的图片和视频一起列出来，
# 支持 X、微博、Pixiv、Bluesky、Reddit、Tumblr 等几百个网站。这里只用它「列出内容」：
# 拿到每一项的地址后交回 Swift，由 App 自己下载、合成实况、存进相册。
#
# 不做任何内容过滤：不按敏感标记、年龄分级、转发 / 引用等跳过内容，
# gallery-dl 里默认会跳过内容的开关都在 _gdl_setup 里关掉了。

_IMAGE_EXT = {"jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "avif", "bmp", "tif", "tiff"}
_VIDEO_EXT = {"mp4", "mov", "m4v", "webm", "mkv", "ts", "flv", "m3u8"}


def _gdl_path(zip_path):
    """App 里更新下来的 gallery-dl（PyPI 上的 wheel，本身就是 zip）存在时优先用它"""
    sys.path[:] = [p for p in sys.path if not p.endswith("gallery-dl.zip")]
    if zip_path and os.path.exists(zip_path):
        sys.path.insert(0, zip_path)


def gdl_version(args_json=None):
    a = json.loads(args_json or "{}")
    _gdl_path(a.get("gdl_zip"))
    import gallery_dl
    from gallery_dl import version
    return json.dumps({
        "gallery_dl": version.__version__,
        "source": os.path.dirname(os.path.dirname(gallery_dl.__file__)),
    }, ensure_ascii=False)


def gdl_reload(args_json):
    """更新 gallery-dl 之后重新加载：清掉已导入的模块，按新的 sys.path 重新导入"""
    for name in list(sys.modules):
        if name == "gallery_dl" or name.startswith("gallery_dl."):
            del sys.modules[name]
    return gdl_version(args_json)


def _gdl_setup(a, ck):
    from gallery_dl import config
    config.clear()
    config.set(("output",), "private", True)  # 保留 _fallback（备用地址）等内部字段
    cache_dir = a.get("cache_dir")
    config.set(("cache",), "file", os.path.join(cache_dir, "gallery-dl.sqlite3") if cache_dir else None)
    # 单次上限和 yt-dlp 一样；多取一项用来判断「后面还有没有」。不限时不设范围
    limit = _limit(a)
    if limit:
        config.set(("extractor",), "image-range", f"1-{limit + 1}")
    config.set(("extractor",), "cookies", ck or None)
    config.set(("extractor",), "cookies-update", False)  # 不往号池的 cookies 文件里回写
    # 默认会跳过内容的开关全部打开：被标成不可用的媒体、转发、微博的「电影」类视频
    config.set(("extractor", "twitter"), "unavailable", True)
    config.set(("extractor", "twitter"), "retweets", True)
    config.set(("extractor", "weibo"), "retweets", "original")
    config.set(("extractor", "weibo"), "movies", True)


def _dig(d, path):
    for key in path.split("."):
        if not isinstance(d, dict):
            return None
        d = d.get(key)
    return d


def _gdl_first(sources, *paths):
    for src in sources:
        for path in paths:
            v = _dig(src, path)
            if v not in (None, "", [], {}):
                return v
    return None


def _gdl_meta(job):
    """把各个网站叫法不同的字段整理成和 probe 一样的作品信息"""
    import calendar
    import datetime
    sources = [d for d in (job.data_meta[:1] + job.data_post[:1]) if isinstance(d, dict)]
    category = getattr(job.extractor, "category", "") or ""

    def first(*paths):
        return _gdl_first(sources, *paths)

    ident = first("tweet_id", "status.mblogid", "status.id", "post_id", "shortcode", "id", "gallery_id")
    # 作者：显示用的昵称，和用来认人的 ID（X 是 @ 后面的用户名）
    name = first("author.nick", "status.user.screen_name", "user.screen_name", "user.nick", "author.name",
                 "user.name", "uploader", "username", "artist", "owner.name")
    handle = first("author.name") if category == "twitter" else None
    ids = [first(p) for p in ("status.user.idstr", "status.user.id", "author.id", "user.idstr", "user.id",
                              "user_id", "uploader_id")]
    date = first("date", "status.date")
    timestamp = first("timestamp")
    if isinstance(date, datetime.datetime):
        timestamp = calendar.timegm(date.utctimetuple())
    seen = []
    for i in ids:
        i = str(i) if i not in (None, "") else ""
        if i and i not in seen:
            seen.append(i)
    return {
        "id": str(ident) if ident is not None else None,
        "title": first("content", "status.text_raw", "title", "description", "caption"),
        "extractor": category,
        "uploader": name,
        "uploader_ids": seen,
        "handle": handle,
        "timestamp": timestamp if isinstance(timestamp, (int, float)) else None,
        "upload_date": None,
        "thumbnail": None,
    }


def _gdl_items(job):
    import itertools
    out = []
    for url, kw in zip(job.data_urls, job.data_meta):
        ytdl = url.startswith("ytdl:")
        if ytdl:
            url = url[5:]
        ext = str(kw.get("extension") or "").lower()
        kind = "video" if (ytdl or ext in _VIDEO_EXT) else "image"
        fallback = []
        try:
            fb = kw.get("_fallback")
            if fb:
                fallback = [u for u in itertools.islice(fb, 3) if isinstance(u, str) and u.startswith("http")]
        except Exception:
            fallback = []
        kind_tag = kw.get("type")
        # 微博实况图：先给图片，紧跟着给它的动态视频，两项合成一项「实况」
        if (out and kind_tag == "livephoto" and kind == "video" and not ytdl
                and out[-1].get("type") == "livephoto" and out[-1]["kind"] == "image"):
            out[-1]["kind"] = "live"
            out[-1]["live"] = url
            continue
        out.append({"url": url, "ext": ext, "kind": kind, "ytdl": ytdl, "fallback": fallback, "type": kind_tag})
    return out


def gallery(args_json):
    """用 gallery-dl 列出一个链接里的全部图片和视频（不下载）。
    参数：url, cookies（按顺序尝试，null 表示游客）, log, cache_dir, cancel, gdl_zip, max_entries（0 = 不限）
    返回：{"ok": true, 作品信息（同 probe）, "referer", "more",
           "items": [{"url", "kind": image / video / live, "live"（实况的视频地址）, "fallback": [...], "ytdl": 需要交给 yt-dlp}]}
    这个网址 gallery-dl 不支持时返回 {"ok": false, "unsupported": true}"""
    a = json.loads(args_json)
    log = _Log(a.get("log"))
    cancel = _Cancel(a.get("cancel"))
    try:
        _gdl_path(a.get("gdl_zip"))
        from gallery_dl import extractor, job
        url = a["url"]
        if extractor.find(url) is None:
            return json.dumps({"ok": False, "unsupported": True, "error": "gallery-dl 不支持这个网址"}, ensure_ascii=False)
        last_err = None
        for ck in a.get("cookies") or [None]:
            if cancel.hit():
                return _cancelled()
            log.write(_account(ck))
            try:
                _gdl_setup(a, ck)
                # resolve=1：链接只是跳转（比如 t.co 短链）时，跟过去一层
                j = job.DataJob(url, file=None, resolve=1)
                j.run()
                if not j.data_urls:
                    raise j.exception or Exception("没有找到可保存的内容")
                items = _gdl_items(j)
                limit = _limit(a)
                more = bool(limit) and len(items) > limit
                if limit:
                    items = items[:limit]
                root = getattr(j.extractor, "root", None)
                log.write(f"gallery-dl 找到 {len(items)} 项")
                meta = _gdl_meta(j)
                if not meta["id"]:
                    meta["id"] = url  # 没有作品 ID 的（比如直接指向图片的链接）用网址本身查重
                return json.dumps(dict(meta, ok=True, entries=len(items), more=more,
                                       items=items, referer=(root + "/") if root else None),
                                  ensure_ascii=False, default=str)
            except Exception as e:  # 这个账号不行就换下一个，全部失败再报错
                last_err = e
                log.write(f"失败：{type(e).__name__}: {e}")
        return _fail(f"{type(last_err).__name__}: {last_err}")
    except Exception as e:
        log.write(traceback.format_exc())
        return _fail(f"{type(e).__name__}: {e}")
    finally:
        log.close()
