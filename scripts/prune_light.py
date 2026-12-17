#!/usr/bin/env python3
"""裁剪保守 light 版 App（TeX 全移除 + Python A 槽 + Web 编辑器 node_modules + 损坏的 pandoc/dot）。

用法：prune_light.py /path/to/Terminal_Jailed.app
"""
import os
import plistlib
import shutil
import sys

APP = os.path.abspath(sys.argv[1])
if not os.path.isdir(os.path.join(APP, "Frameworks")):
    sys.exit(f"not an assembled app bundle: {APP}")

removed = []


def rm(path, label=None):
    if not os.path.lexists(path):
        return False
    if os.path.isdir(path) and not os.path.islink(path):
        shutil.rmtree(path)
    else:
        os.unlink(path)
    removed.append(label or os.path.relpath(path, APP))
    return True


# ---------------------------------------------------------------- 1. TeX 全移除
tex_keys = set()
tex_frameworks = set()
for name in ("texCommandsDictionary.plist", "luatexCommandsDictionary.plist"):
    p = os.path.join(APP, name)
    if os.path.exists(p):
        with open(p, "rb") as f:
            d = plistlib.load(f)
        for k, v in d.items():
            tex_keys.add(k)
            if isinstance(v, list) and v and isinstance(v[0], str):
                tex_frameworks.add(v[0].split("/")[0])

# TeX 引擎的 A 槽副本与依赖库
for fw in list(tex_frameworks):
    if fw.endswith(".framework"):
        tex_frameworks.add(fw[:-10] + "A.framework")
tex_frameworks.update({
    "kpathsea.framework", "kpathseaA.framework",
    "ptexenc.framework", "ptexencA.framework",
    "texlua53.framework", "texlua53A.framework",
})
for fw in sorted(tex_frameworks):
    rm(os.path.join(APP, "Frameworks", fw))

rm(os.path.join(APP, "PkgSeed", "Library", "texlive"))
rm(os.path.join(APP, "texmf.cnf"))
rm(os.path.join(APP, "texCommandsDictionary.plist"))
rm(os.path.join(APP, "luatexCommandsDictionary.plist"))
for key in sorted(tex_keys):
    p = os.path.join(APP, "bin", key)
    if os.path.isfile(p) and not os.path.islink(p) and os.path.getsize(p) == 0:
        rm(p)
pkg_dir = os.path.join(APP, "PkgSeed", "Documents", ".pkg")
if os.path.isdir(pkg_dir):
    for n in sorted(os.listdir(pkg_dir)):
        if n.startswith("texlive") or n == "mmd6-tex-files":
            rm(os.path.join(pkg_dir, n))

# ---------------------------------------------------------------- 2. Python A 解释器槽
fw_dir = os.path.join(APP, "Frameworks")
for n in sorted(os.listdir(fw_dir)):
    if n.startswith("PythonA") or n == "pythonA.framework":
        rm(os.path.join(fw_dir, n))

# ---------------------------------------------------------------- 3. Web 编辑器/Mermaid node_modules
rm(os.path.join(APP, "PkgSeed", "Library", "node_modules"))

# ---------------------------------------------------------------- 4. 上游已损坏的 WASM 命令
bin_dir = os.path.join(APP, "PkgSeed", "Documents", "bin")
rm(os.path.join(bin_dir, "pandoc"))
rm(os.path.join(bin_dir, "dot"))
if os.path.isdir(pkg_dir):
    rm(os.path.join(pkg_dir, "pandoc"))

print(f"PRUNED_OK {len(removed)} entries")
for x in removed[:12]:
    print("  -", x)
if len(removed) > 12:
    print(f"  ... and {len(removed) - 12} more")
