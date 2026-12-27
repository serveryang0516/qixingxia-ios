#!/usr/bin/env bash
# 打包前静态校验：可在 Linux / macOS 直接运行，不依赖 Xcode。
# 检查 XcodeGen 工程引用、Info.plist 必备键、高德静态库切片、Swift 语法与核心测试。
set -uo pipefail
cd "$(dirname "$0")/.."

fail=0
ok()   { printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$1"; fail=1; }

echo "== 1. project.yml 引用路径"
while IFS= read -r p; do
  [ -z "$p" ] && continue
  if [ -e "$p" ]; then ok "$p"; else bad "缺失 $p"; fi
done < <(grep -E '^[[:space:]]+(- path:|framework:)' project.yml | sed -E 's/^[[:space:]]*(- path:|framework:)[[:space:]]*//' | sed -E 's/[[:space:]]*$//' | sort -u)

echo "== 2. Info.plist 必备键"
missing=$(python3 - <<'PY'
import plistlib
need = ["CFBundleExecutable","CFBundleIdentifier","CFBundleShortVersionString","CFBundleVersion",
        "CFBundlePackageType","LSRequiresIPhoneOS",
        "NSCameraUsageDescription","NSPhotoLibraryAddUsageDescription","NSPhotoLibraryUsageDescription",
        "NSLocationWhenInUseUsageDescription","NSBluetoothAlwaysUsageDescription","AMapApiKey",
        "UIRequiredDeviceCapabilities","UISupportedInterfaceOrientations"]
d = plistlib.load(open("iOS/QiXingXia-Info.plist","rb"))
print("\n".join(k for k in need if k not in d))
PY
)
if [ -z "$missing" ]; then ok "全部必需键存在（含 AMapApiKey）"; else bad "缺少键: $(echo "$missing" | tr '\n' ' ')"; fi

echo "== 3. 高德静态库 arm64 切片"
for fw in MAMapKit AMapFoundationKit; do
  bin="iOS/Vendor/AMap/$fw.framework/$fw"
  if [ ! -f "$bin" ]; then bad "缺失 $bin"; continue; fi
  if file "$bin" | grep -q arm64; then ok "$fw 含 arm64"; else bad "$fw 无 arm64 切片"; fi
done
[ -d iOS/Vendor/AMap/AMap.bundle ] && ok "AMap.bundle 资源存在" || bad "缺少 AMap.bundle"

echo "== 4. Swift 语法解析"
tmp=$(mktemp)
find Sources iOS/QXApp -name '*.swift' -print0 | xargs -0 swiftc -parse >"$tmp" 2>&1
if [ -s "$tmp" ]; then bad "语法错误："; sed -n '1,20p' "$tmp"; else ok "全部 Swift 文件解析通过"; fi
rm -f "$tmp"

echo "== 5. 核心层单元测试"
if swift test >/tmp/qx-test.log 2>&1; then
  ok "$(grep -E 'Executed [0-9]+ tests' /tmp/qx-test.log | tail -1)"
else
  bad "测试失败，末尾日志："; tail -20 /tmp/qx-test.log
fi

echo
if [ "$fail" -eq 0 ]; then echo "校验通过：工程可交给 macOS 打包（scripts/build-ipa.sh）"; else echo "校验未通过，请先修复上面的问题"; fi
exit "$fail"
