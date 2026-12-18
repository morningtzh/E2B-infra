import re, sys, codecs, urllib.request

def fetch(url):
    req = urllib.request.Request(url, headers={"User-Agent":"Mozilla/5.0"})
    return urllib.request.urlopen(req, timeout=40).read().decode('utf-8','replace')

def deltas(raw):
    unesc = raw.replace('\\\\"', '\x00').replace('\\"', '"').replace('\x00', '\\"')
    frags = re.findall(r'"insert"\s*:\s*"((?:[^"\\]|\\.)*)"', unesc)
    def dec(s):
        try: return codecs.decode(s,'unicode_escape').encode('latin-1','ignore').decode('utf-8','ignore')
        except Exception: return s
    t = ''.join(dec(f) for f in frags)
    return re.sub(r'\n\*\s{2,}', '\n', t)

if __name__ == '__main__':
    url = sys.argv[1]
    out = sys.argv[2]
    t = deltas(fetch(url))
    open(out,'w').write(t)
    print(f"{out}: {len(t)} chars")

# 为什么需要这个工具:
#
# docs.volcengine.com 是 SPA,但正文【是服务端渲染的】,就在 HTML 里 ——
# 只是存成 Quill delta 格式({"insert":"..."} 片段序列),嵌在双重转义的 JSON 中。
#
# 常规的"剥 HTML 标签转文本"只会得到左侧导航树(约 2 万字符的目录),
# 正文一个字都拿不到 —— 这会让人误判成"JS 渲染,抓不到"。
#
# 正确做法:反转义 -> 正则抽所有 "insert" 值 -> 按序拼接 -> unicode_escape 解码。
#
# 用法: python3 volc-doc-extract.py <url> <输出文件>
