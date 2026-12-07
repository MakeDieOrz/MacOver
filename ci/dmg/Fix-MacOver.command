#!/bin/bash
set -euo pipefail

APP_PATH=""
if [ -d "/Applications/MacOver.app" ]; then
  APP_PATH="/Applications/MacOver.app"
elif [ -d "${HOME}/Applications/MacOver.app" ]; then
  APP_PATH="${HOME}/Applications/MacOver.app"
fi

if [ -z "${APP_PATH}" ]; then
  echo "MacOver.app not found in /Applications or ~/Applications."
  echo "请先将 MacOver.app 拖入「应用程序（/Applications）」文件夹后再运行此脚本。"
  exit 1
fi

echo "Clearing quarantine attributes on ${APP_PATH}..."
echo "正在清除 ${APP_PATH} 的隔离属性..."
if ! xattr -cr "${APP_PATH}" 2>/dev/null; then
  echo "Administrator password may be required to update ${APP_PATH}:"
  sudo xattr -cr "${APP_PATH}"
fi

echo "Done! Launching MacOver..."
echo "处理完成，正在启动 MacOver..."
open -a "${APP_PATH}"
