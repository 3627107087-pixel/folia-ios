#!/bin/bash
# ============================================================
# Folia iOS 构建脚本
#   - 本地(macOS)  : bash build.sh
#   - GitHub Actions: 由 .github/workflows/ios.yml 调用
# 产物：build/Folia-com.folia.ios-unsigned.ipa（TrollStore 可直接安装）
# ============================================================
set -uo pipefail          # 注意：不用 -e，避免日志管道/警告中断整个构建

SCHEME="Folia"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BUILD_DIR="${ROOT}/build"
ARCHIVE_PATH="${BUILD_DIR}/Folia.xcarchive"
APP_NAME="Folia"
BUNDLE_ID="com.folia.ios"

yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
red()    { printf '\033[31m%s\033[0m\n' "$*"; }
die()    { red "错误：$*"; exit 1; }

# ---------- 环境检查 ----------
[[ "$(uname)" == "Darwin" ]] || die "必须在 macOS 上运行（Xcode 只能在 macOS 编译 iOS 应用）"
command -v xcodebuild >/dev/null 2>&1 || die "未找到 xcodebuild，请安装 Xcode"
command -v zip        >/dev/null 2>&1 || die "未找到 zip"

yellow "==> Xcode: $(xcodebuild -version 2>/dev/null | head -1)"

# ---------- 资源自检 ----------
[[ -f "${ROOT}/Folia/www/index.html" ]]        || die "缺少 Folia/www/index.html"
[[ -f "${ROOT}/Folia/www/ios-folia-shim.js" ]] || die "缺少 iOS 适配层 ios-folia-shim.js（频谱与播放会失效）"
[[ -f "${ROOT}/Folia.xcodeproj/project.pbxproj" ]] || die "缺少 project.pbxproj"
[[ -d "${ROOT}/Assets.xcassets/AppIcon.appiconset" ]] || die "缺少图标资源"
green "==> 资源检查通过"

# ---------- 清理 ----------
yellow "==> 清理旧产物"
rm -rf "${BUILD_DIR}"
mkdir -p "${BUILD_DIR}"

# ---------- 编译 ----------
yellow "==> 归档编译（未签名）"
set -o pipefail
xcodebuild \
  -project "${ROOT}/Folia.xcodeproj" \
  -scheme "${SCHEME}" \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -archivePath "${ARCHIVE_PATH}" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY="" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  DEVELOPMENT_TEAM="" \
  -quiet \
  clean archive > "${BUILD_DIR}/build.log" 2>&1
XC_STATUS=$?
set +o pipefail

if [[ $XC_STATUS -ne 0 ]]; then
  red "==> 编译失败（xcodebuild 退出码 $XC_STATUS），日志末尾："
  tail -60 "${BUILD_DIR}/build.log"
  # Actions 里把错误显式抛给 UI
  [[ -n "${GITHUB_ACTIONS:-}" ]] && echo "::error::xcodebuild failed with code $XC_STATUS"
  exit 1
fi

APP_PATH="${ARCHIVE_PATH}/Products/Applications/${APP_NAME}.app"
[[ -d "${APP_PATH}" ]] || die "编译产物不存在：${APP_PATH}"
green "==> 编译成功"

# ---------- 打包 IPA ----------
yellow "==> 打包未签名 IPA"
EXPORT_DIR="${BUILD_DIR}/export"
mkdir -p "${EXPORT_DIR}/Payload"
cp -R "${APP_PATH}" "${EXPORT_DIR}/Payload/"

# 清掉签名残留，让 TrollStore / 重签工具能干净处理
rm -rf "${EXPORT_DIR}/Payload/${APP_NAME}.app/_CodeSignature"
rm -f  "${EXPORT_DIR}/Payload/${APP_NAME}.app/embedded.mobileprovision"

IPA_NAME="${APP_NAME}-${BUNDLE_ID}-unsigned.ipa"
( cd "${EXPORT_DIR}" && zip -qry "${BUILD_DIR}/${IPA_NAME}" Payload ) || die "zip 打包失败"
[[ -f "${BUILD_DIR}/${IPA_NAME}" ]] || die "IPA 未生成"

# ---------- 校验产物 ----------
yellow "==> 校验 IPA"
unzip -l "${BUILD_DIR}/${IPA_NAME}" | grep -q "Payload/${APP_NAME}.app/${APP_NAME}" \
  || die "IPA 内缺少可执行文件"
unzip -l "${BUILD_DIR}/${IPA_NAME}" | grep -q "Payload/${APP_NAME}.app/www/index.html" \
  || die "IPA 内缺少 www/index.html"
unzip -l "${BUILD_DIR}/${IPA_NAME}" | grep -q "Payload/${APP_NAME}.app/www/ios-folia-shim.js" \
  || die "IPA 内缺少 iOS 适配层"
green "==> IPA 结构校验通过"

# ---------- 可选：本机签名 ----------
if [[ "${1:-}" == "--sign" ]]; then
  if [[ "$(uname)" != "Darwin" ]]; then die "签名需要 macOS"; fi
  yellow "==> 使用本机证书重签"
  IDENTITY="${CODE_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk 'NR==1{print $2}')}"
  if [[ -z "${IDENTITY}" ]]; then
    yellow "未找到可用证书，跳过（TrollStore 不需要签名）"
  else
    APP="${EXPORT_DIR}/Payload/${APP_NAME}.app"
    if [[ -f "${ROOT}/Folia.entitlements" ]]; then
      codesign -f -s "${IDENTITY}" --entitlements "${ROOT}/Folia.entitlements" "${APP}" || die "codesign 失败"
    else
      codesign -f -s "${IDENTITY}" "${APP}" || die "codesign 失败"
    fi
    ( cd "${EXPORT_DIR}" && zip -qry "${BUILD_DIR}/${APP_NAME}-signed.ipa" Payload )
    green "==> 已签名：${BUILD_DIR}/${APP_NAME}-signed.ipa"
  fi
fi

# ---------- 结果 ----------
SIZE=$(du -h "${BUILD_DIR}/${IPA_NAME}" | awk '{print $1}')
echo
green "============================================"
green " 构建完成"
green " IPA     : build/${IPA_NAME}  (${SIZE})"
green " 包名    : ${BUNDLE_ID}"
green " 最低系统: iOS 15.4"
green " 架构    : arm64"
green "============================================"
echo
yellow "安装（TrollStore）：文件 App 点开 IPA → 分享 → TrollStore → Install"
