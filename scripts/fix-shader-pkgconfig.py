import re
import sys
from pathlib import Path

sdk = Path(sys.argv[1])
runtime = ["-lc++"] if sys.platform == "darwin" else ["-lstdc++", "-lm"]
cross = ["-lspirv-cross-" + name for name in ("cpp", "hlsl", "msl", "reflect", "glsl", "core")]
links = {"SPIRV-Tools": runtime, "spirv-cross-c": cross + runtime}

for pc in sdk.glob("*/pkgconfig/*.pc"):
    if pc.stem not in (*links, "SPIRV-Tools-shared", "SPIRV-Headers"):
        continue
    text = pc.read_text()
    if pc.stem == "SPIRV-Headers":
        text = re.sub(r"^includedir=.*$", "includedir=${pcfiledir}/../../include", text, flags=re.M)
    else:
        text = re.sub(r"^prefix=.*$", "prefix=${pcfiledir}/../..", text, flags=re.M)
    if pc.stem in links:
        libs = re.search(r"^Libs:.*$", text, re.M)
        if not libs:
            raise SystemExit(f"No Libs field in {pc}")
        extra = [flag for flag in links[pc.stem] if flag not in libs[0].split()]
        text = text[:libs.end()] + "".join(" " + flag for flag in extra) + text[libs.end():]
    pc.write_text(text)
