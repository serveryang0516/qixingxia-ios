#!/usr/bin/env bash
# 产出未签名 IPA：必须在 macOS + Xcode + XcodeGen 上运行。
# Linux 上的 Swift 工具链无法生成 iOS 的 arm64 Mach-O，也不能链接 UIKit / 高德静态库。
#
# 用法： scripts/build-ipa.sh
# 产物： dist/QiXingXia-<版本>-<构建号>-unsigned.ipa
# 安装： 未签名包需自行重签（Sideloadly / TrollStore / AltStore），或改用签名证书导出。
set -euo pipefail
cd "$(dirname "$0")/.."

command -v xcodebuild >/dev/null 2>&1 || {
  echo "缺少 xcodebuild：iOS 安装包只能在 macOS + Xcode 上编译，当前系统为 $(uname -s)。" >&2
  exit 1
}
command -v xcodegen >/dev/null 2>&1 || {
  echo "缺少 xcodegen：先执行 brew install xcodegen" >&2
  exit 1
}

PLIST=iOS/QiXingXia-Info.plist
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")
IPA="QiXingXia-${VERSION}-${BUILD}-unsigned.ipa"

echo "== 0. 打包前校验"
bash scripts/verify-project.sh

echo "== 1. 生成 Xcode 工程"
xcodegen generate --spec project.yml

echo "== 2. 编译 Release（arm64，关闭签名）"
rm -rf build
xcodebuild -project QiXingXia.xcodeproj -scheme QiXingXia -configuration Release \
  -sdk iphoneos -derivedDataPath build \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" CODE_SIGN_ENTITLEMENTS="" \
  build

APP=build/Build/Products/Release-iphoneos/QiXingXia.app
[ -d "$APP" ] || { echo "未找到 $APP" >&2; exit 1; }

echo "== 3. 产物自检"
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$APP/Info.plist")
ARCHS=$(lipo -archs "$APP/QiXingXia")
[ "$BUNDLE_ID" = "com.meituan.biketool" ] || { echo "Bundle ID 异常：$BUNDLE_ID" >&2; exit 1; }
case "$ARCHS" in *arm64*) ;; *) echo "缺 arm64 切片：$ARCHS" >&2; exit 1 ;; esac
[ -d "$APP/map" ] || { echo "缺少 map 资源目录" >&2; exit 1; }
[ -d "$APP/AMap.bundle" ] || echo "警告：未发现 AMap.bundle，地图可能无法加载资源"
echo "  Bundle ID: $BUNDLE_ID / 架构: $ARCHS"

echo "== 4. 组装未签名 IPA"
rm -rf dist && mkdir -p dist/Payload
cp -R "$APP" dist/Payload/
(cd dist && zip -qry "$IPA" Payload && rm -rf Payload)

echo
echo "完成： dist/$IPA"
echo "校验： unzip -l dist/$IPA | head"
