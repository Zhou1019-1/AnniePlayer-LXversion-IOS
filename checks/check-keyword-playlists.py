#!/usr/bin/env python3
"""安装后检查：是否有歌单/专辑/内容行来自关键词搜索（搜索框用户输入、艺人名为主题的除外）。
用法：python3 checks/check-keyword-playlists.py
"""
import re, sys, pathlib
root = pathlib.Path(__file__).resolve().parent.parent / "src"
files = ["V1ShelfProto.swift", "V1Player.swift", "V1Recommend.swift", "AudioMetaService.swift"]
pat = re.compile(r"searchSpecial\(keyword:|searchAlbums\(keyword:|\.search\(keyword:")
# 允许：用户主动搜索、艺人/专辑名主题（keyword 是变量名含 artist/name/title/singer/a、或字面量是艺人）
allow_ctx = ["performSearch", "runSearch", "debugOpenAlbum", "searchDemo", "search(keyword: kw", "search(keyword: name", "search(keyword: a.name", "keyword: a.name", "keyword: top.name", "keyword: topArtists", "keyword: item.title", "searchArtists", "search(keyword: q", "search(keyword: keyword"]
issues = []
for f in files:
    p = root / f
    if not p.exists(): continue
    lines = p.read_text(encoding="utf-8").splitlines()
    for i, line in enumerate(lines, 1):
        if pat.search(line):
            ctx = "\n".join(lines[max(0,i-12):i+1])
            if any(a in line for a in allow_ctx) or "artist" in ctx.lower() \
               or "tasteArtists" in ctx or "seeds" in ctx or "debugOpen" in ctx or "晴天 周杰伦" in line:
                continue
            issues.append((f, i, line.strip()))
if issues:
    print("NG：以下位置仍可能用关键词搜索喂歌单/专辑/内容行：")
    for f,i,l in issues: print(f"  {f}:{i}: {l}")
    sys.exit(1)
print("OK：未发现歌单/专辑来源的关键词搜索调用（艺人主题与用户主动搜索除外）。")
