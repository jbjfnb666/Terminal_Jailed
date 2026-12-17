#!/usr/bin/env python3
"""把 .app 目录打包为 IPA（Payload/<App>.app），保留符号链接与可执行权限。

用法：pack_ipa.py <App.app> <output.ipa> [--level 6]
"""
import os
import stat
import sys
import time
import zipfile

def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    app = os.path.abspath(sys.argv[1])
    out = os.path.abspath(sys.argv[2])
    level = 6
    if "--level" in sys.argv:
        level = int(sys.argv[sys.argv.index("--level") + 1])
    if not os.path.isdir(app) or not app.endswith(".app"):
        sys.exit(f"not an .app bundle: {app}")
    root_name = os.path.basename(app)
    prefix = "Payload/" + root_name

    if os.path.exists(out):
        os.unlink(out)
    os.makedirs(os.path.dirname(out) or ".", exist_ok=True)

    started = time.time()
    files = 0
    total = 0
    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, allowZip64=True, compresslevel=level) as zf:
        for dirpath, dirnames, filenames in os.walk(app, topdown=True, followlinks=False):
            dirnames.sort()
            filenames.sort()
            rel_dir = os.path.relpath(dirpath, app)
            arc_dir = prefix if rel_dir == "." else prefix + "/" + rel_dir.replace(os.sep, "/")
            # 目录项（保留空目录与目录权限）
            di = zipfile.ZipInfo(arc_dir + "/")
            st = os.lstat(dirpath)
            di.create_system = 3
            di.external_attr = (stat.S_IFDIR | stat.S_IMODE(st.st_mode)) << 16 | 0x10
            di.date_time = time.localtime(st.st_mtime)[:6]
            zf.writestr(di, b"")
            for name in filenames:
                path = os.path.join(dirpath, name)
                arc = arc_dir + "/" + name
                st = os.lstat(path)
                if stat.S_ISLNK(st.st_mode):
                    zi = zipfile.ZipInfo(arc)
                    zi.create_system = 3
                    zi.external_attr = (stat.S_IFLNK | 0o777) << 16
                    zi.date_time = time.localtime(st.st_mtime)[:6]
                    zf.writestr(zi, os.readlink(path).encode("utf-8"))
                elif stat.S_ISREG(st.st_mode):
                    zf.write(path, arc, compress_type=zipfile.ZIP_DEFLATED, compresslevel=level)
                    total += st.st_size
                files += 1
                if files % 20000 == 0:
                    print(f"  packed {files} files, {total/1e6:.1f} MB source, {time.time()-started:.0f}s", flush=True)
    sz = os.path.getsize(out)
    print(f"IPA_OK {out} ({sz/1e6:.1f} MB, {sz/1024/1024:.2f} MiB, {files} files, {time.time()-started:.0f}s)")

if __name__ == "__main__":
    main()
