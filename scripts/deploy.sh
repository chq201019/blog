#!/usr/bin/env bash
# 本地一键构建并部署到 Cloudflare Workers Static Assets
# 用法：
#   export CLOUDFLARE_API_TOKEN="..."      # 或放在 /root/.secrets/cloudflare-api-token
#   export CLOUDFLARE_ACCOUNT_ID="..."
#   ./scripts/deploy.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

WRANGLER_BIN="${WRANGLER_BIN:-}"
if [ -z "$WRANGLER_BIN" ]; then
  if command -v wrangler >/dev/null 2>&1; then
    WRANGLER_BIN="$(command -v wrangler)"
  elif [ -x "/root/.cache/edge-migrate/node_modules/.bin/wrangler" ]; then
    WRANGLER_BIN="/root/.cache/edge-migrate/node_modules/.bin/wrangler"
  else
    echo "未找到 wrangler，请安装 wrangler@4.177.0 或设置 WRANGLER_BIN" >&2
    exit 1
  fi
fi

if ! command -v hugo >/dev/null 2>&1; then
  echo "未找到 hugo，请先安装 Hugo 0.172.2" >&2
  exit 1
fi

# 凭据只从环境变量或受限文件读取，不打印
if [ -z "${CLOUDFLARE_API_TOKEN:-}" ] && [ -f /root/.secrets/cloudflare-api-token ]; then
  CLOUDFLARE_API_TOKEN="$(cat /root/.secrets/cloudflare-api-token)"
  export CLOUDFLARE_API_TOKEN
fi
if [ -z "${CLOUDFLARE_API_TOKEN:-}" ]; then
  echo "缺少 CLOUDFLARE_API_TOKEN" >&2
  exit 1
fi
if [ -z "${CLOUDFLARE_ACCOUNT_ID:-}" ]; then
  echo "缺少 CLOUDFLARE_ACCOUNT_ID" >&2
  exit 1
fi

echo "[1/3] Hugo 版本: $(hugo version)"
echo "[2/3] 构建站点到 public/ ..."
hugo --gc --minify --cleanDestinationDir
test -f public/index.html
test -f public/404.html
test -f public/index.xml
test -f public/sitemap.xml

echo "[3/3] 部署到 Cloudflare Workers Static Assets ..."
"$WRANGLER_BIN" deploy

echo "部署完成。线上地址: https://blog.chennet.dpdns.org/"
