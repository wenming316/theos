#!/usr/bin/env bash
# ============================================================
# WeChatMerged 一键交叉编译脚本（Linux / macOS 通用）
#
# 产出：可直接用于 TrollFools 注入微信的 arm64 dylib
# 特点：
#   1. 纯 ObjC runtime hook（method_setImplementation），零 Substrate 依赖
#      —— TrollFools 注入的微信进程没有 substrate 运行时，引用 MSHook* 会闪退
#   2. lld 支持 -adhoc_codesign（arm64 默认开启），无需额外签名步骤
#   3. 不依赖 macOS / Xcode / Theos，Ubuntu runner 即可完成
#
# 用法：./build_linux.sh [SDK路径]
#   若省略 SDK 路径，则自动从 /tmp/sdks-master 与 ~/sdks 等常见位置查找，
#   找不到时自动从 theos/sdks 下载 iPhoneOS16.5.sdk
# ============================================================
set -euo pipefail

SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SRC_DIR"

MIN_IOS="${MIN_IOS:-12.0}"
SDK_VER="${SDK_VER:-16.5}"
OUT="WeChatMerged.dylib"
INSTALL_NAME="/usr/lib/WeChatMerged.dylib"

log() { echo "==> $*"; }

# ----------------------------------------------------------
# 1. 定位工具链（兼容 llvm-18 / llvm-17 等带版本号的命令名）
# ----------------------------------------------------------
find_tool() {
  local base="$1"
  if command -v "$base" >/dev/null 2>&1; then
    echo "$base"; return 0
  fi
  local cand
  cand="$(ls -1 /usr/bin/"${base}"-* 2>/dev/null | sort -V | tail -1 || true)"
  if [ -n "$cand" ]; then echo "$cand"; return 0; fi
  return 1
}

CLANG="$(find_tool clang)"          || { echo "缺少 clang，请先安装 clang lld llvm"; exit 1; }
LD64="$(find_tool ld64.lld)"        || LD64="$(find_tool ld.lld)" || { echo "缺少 lld（ld64.lld）"; exit 1; }
LLVM_NM="$(find_tool llvm-nm)"      || { echo "缺少 llvm-nm"; exit 1; }
LLVM_OBJDUMP="$(find_tool llvm-objdump)" || { echo "缺少 llvm-objdump"; exit 1; }
log "clang       = $CLANG ($($CLANG --version | head -1))"
log "ld64.lld    = $LD64"
log "llvm-nm     = $LLVM_NM"
log "llvm-objdump= $LLVM_OBJDUMP"

# ----------------------------------------------------------
# 2. 定位 iOS SDK
# ----------------------------------------------------------
SDK="${1:-}"
if [ -z "$SDK" ]; then
  for c in "$SRC_DIR/sdks/iPhoneOS${SDK_VER}.sdk" \
           "/tmp/sdks-master/iPhoneOS${SDK_VER}.sdk" \
           "$HOME/sdks/iPhoneOS${SDK_VER}.sdk" \
           "/ags/workbuddy-data/overlay-upper/tmp/sdks-master/iPhoneOS${SDK_VER}.sdk"; do
    if [ -d "$c" ]; then SDK="$c"; break; fi
  done
fi

if [ -z "$SDK" ] || [ ! -d "$SDK" ]; then
  log "未找到 iPhoneOS${SDK_VER}.sdk，开始从 theos/sdks 下载 ..."
  mkdir -p "$SRC_DIR/sdks"
  cd "$SRC_DIR/sdks"
  curl -sL "https://github.com/theos/sdks/archive/refs/heads/master.tar.gz" -o sdk.tar.gz
  tar -xzf sdk.tar.gz
  rm -rf "iPhoneOS${SDK_VER}.sdk"
  mv "sdks-master/iPhoneOS${SDK_VER}.sdk" "./"
  cd "$SRC_DIR"
  SDK="$SRC_DIR/sdks/iPhoneOS${SDK_VER}.sdk"
fi
log "SDK         = $SDK"

# ----------------------------------------------------------
# 3. 编译（严格警告，与云端 CI 保持一致）
# ----------------------------------------------------------
log "编译 Tweak.m ..."
"$CLANG" -x objective-c -isysroot "$SDK" -target "arm64-apple-ios${MIN_IOS}" \
  -fobjc-arc -fobjc-runtime=ios-12.0 \
  -Wall -Wextra -Werror \
  -Wno-unused-parameter -Wno-deprecated-declarations \
  -Wno-objc-missing-property-synthesis -Wno-nullability-completeness \
  -c -o Tweak.o Tweak.m

# __isPlatformVersionAtLeast 桩（Xcode 由 libcompiler_rt 提供，Linux 需自建）
if [ ! -f avail_stub.c ]; then
  cat > avail_stub.c <<'EOF'
int __isPlatformVersionAtLeast(int a, int b, int c) { return 1; }
EOF
fi
"$CLANG" -target "arm64-apple-ios${MIN_IOS}" -isysroot "$SDK" -c -o avail_stub.o avail_stub.c

# ----------------------------------------------------------
# 4. 链接 + ad-hoc 签名
# ----------------------------------------------------------
log "链接并 ad-hoc 签名 ..."
"$LD64" -dylib -arch arm64 -platform_version ios "$MIN_IOS" "$SDK_VER" \
  -adhoc_codesign -install_name "$INSTALL_NAME" \
  -o "$OUT" Tweak.o avail_stub.o \
  -L"$SDK/usr/lib" -lSystem -lobjc \
  -framework UIKit -framework Foundation -framework AdSupport \
  -F"$SDK/System/Library/Frameworks"

# ----------------------------------------------------------
# 5. 校验（关键：绝不能出现 Substrate 依赖）
# ----------------------------------------------------------
log "校验产物 ..."
if "$LLVM_NM" -u "$OUT" | grep -iE "MSHook|substrate|ellekit"; then
  echo "!!! 致命错误：产物依赖 Substrate，TrollFools 下会闪退" >&2
  exit 1
fi
echo "  [OK] 零 Substrate 依赖"
echo "  [OK] 未定义符号：$("$LLVM_NM" -u "$OUT" | tr '\n' ' ')"
echo "  [OK] minos/sdk：$("$LLVM_OBJDUMP" -p "$OUT" | grep -E 'minos|sdk' | tr '\n' ' ')"
echo "  [OK] 构造函数：$("$LLVM_OBJDUMP" --macho --section=__DATA,__mod_init_func "$OUT" | tail -1)"
ls -la "$OUT"
log "完成：$SRC_DIR/$OUT"
