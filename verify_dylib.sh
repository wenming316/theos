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

# --- 6. 代码签名逐页哈希校验（Python 内核，最权威）---
echo "[6] 代码签名逐页哈希校验"
if command -v python3 >/dev/null 2>&1; then
  python3 - "$D" <<'PYEOF'
import struct, hashlib, sys
p = sys.argv[1]
data = open(p, 'rb').read()
if struct.unpack('<I', data[:4])[0] != 0xfeedfacf:
    print("    [失败] 不是 64 位 Mach-O"); sys.exit(1)
ncmds = struct.unpack('<I', data[16:20])[0]
off = 32; sig_off = sig_sz = None
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack('<II', data[off:off+8])
    if cmd == 0x1d:  # LC_CODE_SIGNATURE
        sig_off, sig_sz = struct.unpack('<II', data[off+8:off+16])
    off += cmdsize
if sig_off is None:
    print("    [失败] 无 LC_CODE_SIGNATURE"); sys.exit(1)
blob = data[sig_off:sig_off+sig_sz]
cd_off = None
for i in range(len(blob)-4):
    if blob[i:i+4] == b'\xfa\xde\x0c\x02':
        cd_off = i; break
if cd_off is None:
    print("    [失败] 无 CodeDirectory"); sys.exit(1)
cd = blob[cd_off:]
f = struct.unpack('>IIIIIIIII', cd[:36])
hashOffset, identOffset, nCodeSlots, codeLimit = f[4], f[5], f[7], f[8]
hashSize, hashType, pageLog2 = cd[36], cd[37], cd[39]
pageSize = 1 << pageLog2
ident = cd[identOffset:identOffset+64].split(b'\0')[0].decode(errors='replace')
H = (lambda b: hashlib.sha256(b).digest()) if hashType == 2 else (lambda b: hashlib.sha1(b).digest())
bad = []
for i in range(nCodeSlots):
    s = i*pageSize; e = min(s+pageSize, codeLimit)
    if H(data[s:e]) != cd[hashOffset+i*hashSize:hashOffset+(i+1)*hashSize]:
        bad.append(i)
print(f"    ident={ident}  算法={'SHA256' if hashType==2 else 'SHA1'}  页大小={pageSize}")
print(f"    共 {nCodeSlots} 页，代码长度 {codeLimit} 字节")
if bad:
    print(f"    [失败] 第 {bad} 页哈希不匹配")
    sys.exit(1)
print(f"    [OK] {nCodeSlots}/{nCodeSlots} 页哈希全部匹配")
PYEOF
  if [ $? -ne 0 ]; then FAIL=1; fi
else
  echo "    (跳过：系统无 python3)"
fi
echo

if [ "$FAIL" -eq 0 ]; then
  echo ">>> 自检通过：可导入 TrollFools 注入微信"
else
  echo ">>> 自检未通过，请勿注入"
fi
exit $FAIL
