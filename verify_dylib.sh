#!/usr/bin/env bash
# ============================================================
# WeChatMerged.dylib 产物自检脚本
#
# 用途：在导入 TrollFools 之前，验证 dylib 是否：
#   1. 架构正确（arm64）
#   2. 零 Substrate 依赖（TrollFools 下闪退的头号原因）
#   3. 带有有效代码签名（TrollFools 注入要求）
#   4. 含构造函数（否则功能不会执行）
#
# 用法：./verify_dylib.sh [dylib路径]
# ============================================================
set -uo pipefail

D="${1:-$(dirname "${BASH_SOURCE[0]}")/WeChatMerged.dylib}"
if [ ! -f "$D" ]; then
  echo "找不到文件: $D" >&2
  exit 1
fi

find_tool() {
  local base="$1"
  if command -v "$base" >/dev/null 2>&1; then echo "$base"; return 0; fi
  local c; c="$(ls -1 /usr/bin/"${base}"-* 2>/dev/null | sort -V | tail -1 || true)"
  [ -n "$c" ] && echo "$c" && return 0
  return 1
}
NM="$(find_tool llvm-nm || find_tool nm)"
OBJDUMP="$(find_tool llvm-objdump || find_tool objdump)"

echo "=========================================="
echo " 文件: $D"
echo " 大小: $(stat -c%s "$D" 2>/dev/null || stat -f%z "$D") 字节"
echo "=========================================="
echo

FAIL=0

# --- 1. 架构 ---
echo "[1] 架构检查"
if command -v file >/dev/null 2>&1; then
  file "$D" | sed 's/^/    /'
fi
if command -v lipo >/dev/null 2>&1; then
  lipo -info "$D" | sed 's/^/    /'
else
  # 注意：不能直接用 `... | grep -q`，pipefail 下 grep -q 提前退出会让
  # 上游收到 SIGPIPE，整个管道被判为失败。改为先捕获再匹配。
  HDR="$("$OBJDUMP" --macho --private-headers "$D" 2>/dev/null)"
  if printf '%s' "$HDR" | grep -i "ARM64" >/dev/null; then
    echo "    架构: arm64  [OK]"
  else
    echo "    架构: 非 arm64  [失败]"; FAIL=1
  fi
fi
echo

# --- 2. Substrate 依赖（关键）---
echo "[2] Substrate 依赖检查（TrollFools 闪退根因）"
UNDEF="$("$NM" -u "$D" 2>/dev/null)"
if echo "$UNDEF" | grep -iE "MSHook|substrate|ellekit" ; then
  echo "    >>> [失败] 检测到 Substrate 依赖，TrollFools 下必闪退"; FAIL=1
else
  echo "    [OK] 零 Substrate 依赖（纯 ObjC runtime hook）"
fi
echo "    依赖的外部符号共 $(echo "$UNDEF" | grep -c .) 个："
echo "$UNDEF" | grep . | sed 's/^/      /'
echo

# --- 3. 签名 ---
echo "[3] 代码签名"
SIG="$("$OBJDUMP" --macho --private-headers "$D" 2>/dev/null | grep -A3 "LC_CODE_SIGNATURE")"
if printf '%s' "$SIG" | grep "dataoff" >/dev/null; then
  echo "    [OK] 存在 LC_CODE_SIGNATURE"
  printf '%s\n' "$SIG" | sed 's/^/    /'
else
  echo "    [失败] 缺少代码签名，TrollFools 可能拒绝注入"; FAIL=1
fi
echo

# --- 4. 构造函数 ---
echo "[4] 构造函数（__mod_init_func）"
INIT="$("$OBJDUMP" --macho --section=__DATA,__mod_init_func "$D" 2>/dev/null | tail -3)"
echo "$INIT" | sed 's/^/    /'
if echo "$INIT" | grep -q "WMLoader"; then
  echo "    [OK] 构造函数 WMLoader 已注册"
else
  echo "    [警告] 未找到 WMLoader，功能可能不会执行"; FAIL=1
fi
echo

# --- 5. 部署版本 ---
echo "[5] 部署目标"
"$OBJDUMP" -p "$D" 2>/dev/null | grep -E "minos|sdk" | sed 's/^/    /'
echo

if [ "$FAIL" -eq 0 ]; then
  echo ">>> 自检通过：可导入 TrollFools 注入微信"
else
  echo ">>> 自检未通过，请勿注入"
fi
exit $FAIL
