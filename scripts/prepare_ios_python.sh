#!/usr/bin/env bash
# 准备 iOS 嵌入式 CPython 运行时（BeeWare Python-Apple-support Python.xcframework
# + 纯 Python 站点依赖 + py_spider_host.py + ios_py_shims.py）。
#
# 产物：
#   ios/Frameworks/iphoneos/Python.framework (+ 若有附属 .framework)
#   ios/Runner/PythonRuntime/host/{py_spider_host.py,ios_py_shims.py}
#   ios/Runner/PythonRuntime/site-packages/...
#   （若 stdlib 不在 Python.framework 内，另落 ios/Runner/PythonRuntime/python/lib/python3.x）
#
# 随后由 CI / 打包脚本复制进 Runner.app/Frameworks 与 Runner.app/PythonRuntime。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(dirname "$SCRIPT_DIR")"
PY_MINOR="${IOS_PYTHON_MINOR:-3.13}"
PY_SUPPORT_TAG="${IOS_PYTHON_SUPPORT_TAG:-}"

OUT_FW_DIR="$APP_DIR/ios/Frameworks/iphoneos"
OUT_RT_DIR="$APP_DIR/ios/Runner/PythonRuntime"
CACHE_DIR="${RUNNER_TEMP:-/tmp}/ios-python-cache"
mkdir -p "$CACHE_DIR" "$OUT_FW_DIR"

echo "==> Resolving BeeWare Python-Apple-support release for Python ${PY_MINOR}"
TARBALL_URL=""
if [ -n "$PY_SUPPORT_TAG" ]; then
  BUILD_NUM="${PY_SUPPORT_TAG##*-}"
  TARBALL_URL="https://github.com/beeware/Python-Apple-support/releases/download/${PY_SUPPORT_TAG}/Python-${PY_MINOR}-iOS-support.${BUILD_NUM}.tar.gz"
else
  # 动态查询 GitHub Releases，优先找指定小版本的最新 iOS support 包。
  TARBALL_URL="$(python3 - "$PY_MINOR" <<'PY'
import json, sys, urllib.request
minor = sys.argv[1]
prefix = f"Python-{minor}-iOS-support."
req = urllib.request.Request(
    "https://api.github.com/repos/beeware/Python-Apple-support/releases?per_page=40",
    headers={"User-Agent": "fqapp-ios-ci", "Accept": "application/vnd.github+json"},
)
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        releases = json.loads(resp.read().decode("utf-8"))
    for rel in releases:
        for asset in rel.get("assets", []):
            name = asset.get("name", "")
            if name.startswith(prefix) and name.endswith(".tar.gz"):
                print(asset["browser_download_url"])
                sys.exit(0)
except Exception as e:
    sys.stderr.write(f"GitHub API lookup warning: {e}\n")
PY
)"
fi

if [ -z "$TARBALL_URL" ]; then
  # 兜底固定版本（3.13-b11）。
  TARBALL_URL="https://github.com/beeware/Python-Apple-support/releases/download/3.13-b11/Python-3.13-iOS-support.b11.tar.gz"
fi

echo "==> Downloading: $TARBALL_URL"
TARBALL="$CACHE_DIR/$(basename "$TARBALL_URL")"
if [ ! -s "$TARBALL" ]; then
  curl -fSL --retry 3 --retry-delay 2 "$TARBALL_URL" -o "$TARBALL"
fi

EXTRACT_DIR="$(mktemp -d)"
trap 'rm -rf "$EXTRACT_DIR"' EXIT
tar -xzf "$TARBALL" -C "$EXTRACT_DIR"

echo "==> Extracted support package layout:"
find "$EXTRACT_DIR" -maxdepth 3 | sort

# 定位 ios-arm64 切片里的 Python.framework
PY_FW_SRC="$(find "$EXTRACT_DIR" -type d -path "*/ios-arm64/Python.framework" | head -n 1 || true)"
if [ -z "$PY_FW_SRC" ]; then
  PY_FW_SRC="$(find "$EXTRACT_DIR" -type d -name "Python.framework" | grep -v simulator | head -n 1 || true)"
fi
if [ -z "$PY_FW_SRC" ] || [ ! -f "$PY_FW_SRC/Python" ]; then
  echo "错误：未在压缩包内找到 arm64 的 Python.framework" >&2
  exit 1
fi

rm -rf "$OUT_FW_DIR/Python.framework"
cp -R "$PY_FW_SRC" "$OUT_FW_DIR/Python.framework"
echo "==> Copied Python.framework -> $OUT_FW_DIR/Python.framework"
lipo -info "$OUT_FW_DIR/Python.framework/Python"

# 复制同切片下的附属 .framework（若 PEP 730 切片附带额外 framework）
SLICE_DIR="$(dirname "$PY_FW_SRC")"
for extra_fw in "$SLICE_DIR"/*.framework; do
  [ -d "$extra_fw" ] || continue
  fw_name="$(basename "$extra_fw")"
  [ "$fw_name" = "Python.framework" ] && continue
  rm -rf "$OUT_FW_DIR/$fw_name"
  cp -R "$extra_fw" "$OUT_FW_DIR/$fw_name"
  echo "==> Copied extra framework: $fw_name"
done

# 准备 PythonRuntime 目录（host + site-packages + 若需外置 stdlib）
rm -rf "$OUT_RT_DIR"
mkdir -p "$OUT_RT_DIR/host" "$OUT_RT_DIR/site-packages"

# 检查 Python.framework 内是否已带 lib/python3.x；若不在里面则从压缩包复制。
if ! find "$OUT_FW_DIR/Python.framework/lib" -maxdepth 1 -type d -name "python3.*" 2>/dev/null | grep -q .; then
  STDLIB_SRC="$(find "$EXTRACT_DIR" -type d \( -name "python-stdlib" -o -name "python3.*" \) | grep -v simulator | head -n 1 || true)"
  if [ -z "$STDLIB_SRC" ]; then
    echo "错误：未找到 Python 标准库目录" >&2
    exit 1
  fi
  mkdir -p "$OUT_RT_DIR/python/lib"
  cp -R "$STDLIB_SRC" "$OUT_RT_DIR/python/lib/python${PY_MINOR}"
  echo "==> Copied external stdlib -> $OUT_RT_DIR/python/lib/python${PY_MINOR}"
fi

# 裁剪 stdlib 里体积大且移动端无用的测试/GUI 目录，显著缩小 IPA 体积。
for std_candidate in "$OUT_FW_DIR/Python.framework/lib"/python3.* "$OUT_RT_DIR/python/lib"/python3.*; do
  [ -d "$std_candidate" ] || continue
  rm -rf "$std_candidate/test" "$std_candidate/tests" "$std_candidate/idlelib" \
         "$std_candidate/tkinter" "$std_candidate/turtledemo" "$std_candidate/ensurepip" \
         "$std_candidate/lib2to3" "$std_candidate/pydoc_data"
  find "$std_candidate" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
done

# 若 lib-dynload 内仍是散装 .so，按 CPython 3.13 PEP 730 AppleFrameworkLoader 规约
# 转成 Frameworks/<name>.framework/<name> + .fwork 指针，满足 iOS 27 签名与加载要求。
python3 - "$OUT_FW_DIR" "$OUT_RT_DIR" <<'PY'
import glob, os, plistlib, shutil, subprocess, sys

fw_dir, rt_dir = sys.argv[1], sys.argv[2]
candidates = (
    glob.glob(os.path.join(fw_dir, "Python.framework", "lib", "python3.*", "lib-dynload"))
    + glob.glob(os.path.join(rt_dir, "python", "lib", "python3.*", "lib-dynload"))
)
converted = 0
for dynload in candidates:
    if not os.path.isdir(dynload):
        continue
    for entry in sorted(os.listdir(dynload)):
        if not entry.endswith(".so"):
            continue
        so_path = os.path.join(dynload, entry)
        mod_stem = entry.split(".", 1)[0]
        fw_name = f"python-dynload-{mod_stem}".replace("_", "-")
        fw_bundle = os.path.join(fw_dir, f"{fw_name}.framework")
        fw_bin = os.path.join(fw_bundle, fw_name)
        os.makedirs(fw_bundle, exist_ok=True)
        shutil.copy2(so_path, fw_bin)
        subprocess.run(
            ["install_name_tool", "-id", f"@rpath/{fw_name}.framework/{fw_name}", fw_bin],
            check=False,
        )
        plist_data = {
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": fw_name,
            "CFBundleIdentifier": f"org.python.dynload.{fw_name}",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": fw_name,
            "CFBundlePackageType": "FMWK",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "MinimumOSVersion": "15.0",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
        }
        with open(os.path.join(fw_bundle, "Info.plist"), "wb") as fp:
            plistlib.dump(plist_data, fp)
        fwork_name = entry[:-3] + ".fwork"
        fwork_path = os.path.join(dynload, fwork_name)
        rel_bin = f"Frameworks/{fw_name}.framework/{fw_name}"
        with open(fwork_path, "w", encoding="utf-8") as fp:
            fp.write(rel_bin + "\n")
        os.remove(so_path)
        converted += 1

print(f"==> Converted {converted} lib-dynload .so modules into .framework + .fwork")
PY

# 拷贝蜘蛛宿主与 iOS 兼容垫片
cp -f "$APP_DIR/android/app/src/main/python/py_spider_host.py" "$OUT_RT_DIR/host/py_spider_host.py"
cp -f "$APP_DIR/scripts/ios_py_shims.py" "$OUT_RT_DIR/host/ios_py_shims.py"

# 安装纯 Python 依赖包（不含 macOS 原生 .so/.dylib，确保 iOS 代码签名与加载干净）
echo "==> Installing pure-Python spider packages into site-packages"
PURE_PKGS=(
  requests
  urllib3
  charset-normalizer
  idna
  certifi
  beautifulsoup4
  soupsieve
  cloudscraper
  websocket-client
  httpx
  httpcore
  h11
  anyio
  sniffio
  pyyaml
  tldextract
  w3lib
  parsel
  cssselect
  fake-useragent
  rsa
  pyasn1
  pyparsing
  requests-toolbelt
  requests-file
  filelock
  typing-extensions
)

python3 -m pip install \
  --quiet \
  --no-compile \
  --no-deps \
  --target "$OUT_RT_DIR/site-packages" \
  "${PURE_PKGS[@]}" || {
    echo "警告：批量 --no-deps 安装部分失败，逐包安装纯 Python 依赖…" >&2
    for pkg in "${PURE_PKGS[@]}"; do
      python3 -m pip install --quiet --no-compile --no-deps \
        --target "$OUT_RT_DIR/site-packages" "$pkg" || \
        echo "  跳过无法安装纯 Python 版本的包：$pkg" >&2
    done
  }

# 彻底移除任何宿主机架构的二进制扩展（macOS .so/.dylib）与元数据，
# 防止 iOS 打包/签名报错或运行时尝试加载 macOS 切片。
find "$OUT_RT_DIR/site-packages" -type f \( -name "*.so" -o -name "*.dylib" -o -name "*.pyd" \) -delete
find "$OUT_RT_DIR/site-packages" -type d \( -name "*.dist-info" -o -name "__pycache__" -o -name "tests" -o -name "test" \) -exec rm -rf {} + 2>/dev/null || true

echo "==> iOS Python runtime prepared:"
du -sh "$OUT_FW_DIR/Python.framework" "$OUT_RT_DIR"
