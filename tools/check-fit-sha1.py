#!/usr/bin/env python3
"""读取 FIT (.itb) 里 kernel@1 的 sha1，用于校验 NWRT 签名内核未被改动。

用法: check-fit-sha1.py <file.fit> [期望sha1]
输出: 实际 sha1；给了期望值时，不匹配退出码 1。
仅用标准库，解析扁平设备树(FDT)。
"""
import sys, struct, hashlib

BGN, END, PROP, NOP, ENDT = 1, 2, 3, 4, 9

def al(n): return (n + 3) & ~3

def parse(blob):
    _, _, ostr_off, str_off, _, _, _, _, str_size, _ = struct.unpack('>10I', blob[:40])
    strings = blob[str_off:str_off + str_size]
    root = {'children': [], 'props': {}}
    stack = [root]; p = ostr_off; first = True
    while p + 4 <= len(blob):
        tok = struct.unpack('>I', blob[p:p+4])[0]; p += 4
        if tok == BGN:
            e = blob.index(b'\0', p); name = blob[p:e].decode('utf8', 'replace'); p = al(e + 1)
            if first:
                first = False; continue
            node = {'name': name, 'children': [], 'props': {}}
            stack[-1]['children'].append(node); stack.append(node)
        elif tok == END:
            if len(stack) > 1: stack.pop()
        elif tok == PROP:
            ln, no = struct.unpack('>II', blob[p:p+8]); p += 8
            val = blob[p:p+ln]; p = al(p + ln)
            ne = strings.index(b'\0', no); nm = strings[no:ne].decode()
            stack[-1]['props'][nm] = val
        elif tok == ENDT:
            break
    return root

def child(n, name):
    for c in n['children']:
        if c['name'] == name: return c
    return None

def main():
    if len(sys.argv) < 2:
        print(__doc__, file=sys.stderr); sys.exit(2)
    path = sys.argv[1]
    blob = open(path, 'rb').read()
    root = parse(blob)
    imgs = child(root, 'images') or root
    kern = child(imgs, 'kernel@1') or child(imgs, 'kernel')
    if not kern or 'data' not in kern['props']:
        print('[check-fit][FAIL] 未找到 kernel@1 的 data 属性', file=sys.stderr); sys.exit(1)
    data = kern['props']['data']
    sha = hashlib.sha1(data).hexdigest()
    desc = kern['props'].get('description', b'').split(b'\0')[0].decode('utf8', 'replace')
    print(f"kernel@1: len={len(data)} desc={desc!r} sha1={sha}")
    if len(sys.argv) >= 3:
        want = sys.argv[2].strip().lower()
        if sha != want:
            print(f'[check-fit][FAIL] 期望 {want}，实际 {sha}（签名内核被改动？）', file=sys.stderr)
            sys.exit(1)
        print('[check-fit][OK] kernel sha1 匹配')

if __name__ == '__main__':
    main()
