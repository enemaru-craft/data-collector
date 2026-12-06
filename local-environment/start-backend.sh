#!/usr/bin/env bash
# procon36 起動スクリプト（バックエンド + ダッシュボード。data-collector feat/setup-42 の setup コンテナ方式、macOS 用）
#   ./start-backend.sh          … 起動する（2回目以降。ネット不要）。Ctrl+C で両方停止
#   ./start-backend.sh --build  … setup を作り直して起動する（初回・Lambda のコードを変えたとき。ネット必要）
#   ./start-backend.sh --stop   … 停止する（DB のデータは残す。別のターミナルから止めたいとき用）
set -euo pipefail

ENV_DIR="$(cd "$(dirname "$0")" && pwd)"
# ダッシュボードは procon36/energy-dashboard（data-collector と同じ階層）にある前提
ROOT="$(cd "${ENV_DIR}/../.." && pwd)"
DASHBOARD_DIR="${ROOT}/energy-dashboard"
API_URL="http://localhost:8080"
SETUP_IMAGE="local-environment-setup"

log() { printf '\033[1;32m[backend]\033[0m %s\n' "$*"; }
err() { printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2; }

# ネットなしでも Lambda を作れるよう、LocalStack に起動時フック（localstack-init/）をマウントする。
#   LocalStack は Lambda を作るたびに実行用イメージを docker pull しようとし、
#   オフラインだとそこで止まるため、ローカルにあるときは pull しないようにする。
OVERRIDE_DIR="$(mktemp -d -t procon36)"
OVERRIDE_FILE="${OVERRIDE_DIR}/override.yml"
printf 'services:\n  localstack:\n    volumes:\n      - %s:/etc/localstack/init\n' \
  "${ENV_DIR}/localstack-init" > "$OVERRIDE_FILE"
trap 'rm -rf "$OVERRIDE_DIR"' EXIT
COMPOSE=(docker compose -f docker-compose.yml -f "$OVERRIDE_FILE")

BUILD=0
case "${1:-}" in
  "") ;;
  --build) BUILD=1 ;;
  --stop) ;;
  -h|--help) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) err "不明なオプション: ${1}（使えるのは --build / --stop）"; exit 1 ;;
esac

# ---------- Docker Desktop ----------
if ! docker info >/dev/null 2>&1; then
  log "Docker Desktop を起動します..."
  open -a Docker
  for _ in $(seq 1 60); do
    docker info >/dev/null 2>&1 && break
    sleep 2
  done
  docker info >/dev/null 2>&1 || { err "Docker が起動しませんでした"; exit 1; }
fi

cd "$ENV_DIR"

# ---------- 停止 ----------
stop_dashboard() {
  if [ -n "${DASH_PID:-}" ]; then kill "$DASH_PID" 2>/dev/null || true; fi
  # yarn を止めても next dev が残ることがあるので、このプロジェクトのものだけ止める
  pkill -f "${DASHBOARD_DIR}/node_modules/.bin/next" 2>/dev/null || true
}

if [ "${1:-}" = "--stop" ]; then
  log "ダッシュボードを停止します..."
  stop_dashboard
  log "バックエンドを停止します（DB のデータは残します）..."
  "${COMPOSE[@]}" down
  # LocalStack が Lambda 実行用に作ったコンテナが残っていれば片付ける
  lambda_ctrs="$(docker ps -aq --filter 'name=localstack-lambda' || true)"
  [ -z "$lambda_ctrs" ] || docker rm -f $lambda_ctrs >/dev/null
  log "停止しました"
  exit 0
fi

# ダッシュボードの準備ができているか（起動前に確認しておく）
if [ ! -d "${DASHBOARD_DIR}/node_modules" ]; then
  err "ダッシュボードの依存パッケージがありません。ネットにつながる場所で一度実行してください:"
  err "  cd ${DASHBOARD_DIR} && yarn install"
  exit 1
fi
if pgrep -f "${DASHBOARD_DIR}/node_modules/.bin/next" >/dev/null 2>&1; then
  log "前回のダッシュボードが残っていたので停止します"
  stop_dashboard
fi
if lsof -nP -iTCP:3000 -sTCP:LISTEN >/dev/null 2>&1; then
  err "ポート 3000 が他のアプリに使われています。止めてから再実行してください"
  exit 1
fi

# setup のイメージがまだなければ作る（初回はネットが必要）
if ! docker image inspect "$SETUP_IMAGE" >/dev/null 2>&1; then
  log "setup のイメージがないので作ります（ネットが必要です）"
  BUILD=1
fi

# ---------- 1. コンテナ起動 ----------
log "コンテナを起動します..."
"${COMPOSE[@]}" --parallel 1 up -d

# ---------- 2. DB の準備と Lambda の登録 ----------
log "DB の準備と Lambda の登録をします（setup）..."
if [ "$BUILD" = 1 ]; then
  "${COMPOSE[@]}" run --rm --build setup
else
  "${COMPOSE[@]}" run --rm setup
fi

# ---------- 3. nginx に新しい設定を読み込ませる ----------
log "nginx を再起動します..."
"${COMPOSE[@]}" restart nginx

# ---------- 4. API の確認 ----------
log "API の応答を確認しています..."
code="000"
for _ in $(seq 1 30); do
  code="$(curl -s -m 60 -o /dev/null -w '%{http_code}' "${API_URL}/get-latest-multiple-device-power?session_id=0&device_type=solar" || true)"
  [ "$code" = "200" ] && break
  sleep 2
done
if [ "$code" != "200" ]; then
  err "API（:8080）が正常に応答しません（HTTP ${code}）"
  err "ログ確認: cd ${ENV_DIR} && docker compose logs localstack nginx"
  exit 1
fi

# ---------- 5. ダッシュボード ----------
# Ctrl+C でダッシュボードとバックエンドを両方止める（DB のデータは残る）
CLEANED=0
cleanup() {
  [ "$CLEANED" = 1 ] && return
  CLEANED=1
  echo
  log "停止します..."
  stop_dashboard
  (cd "$ENV_DIR" && "${COMPOSE[@]}" down) || true
  lambda_ctrs="$(docker ps -aq --filter 'name=localstack-lambda' 2>/dev/null || true)"
  [ -z "$lambda_ctrs" ] || docker rm -f $lambda_ctrs >/dev/null 2>&1 || true
  rm -rf "$OVERRIDE_DIR"
  log "停止しました"
}
trap cleanup INT TERM
trap 'rm -rf "$OVERRIDE_DIR"' EXIT

log "ダッシュボード（energy-dashboard）を起動します..."
cd "$DASHBOARD_DIR"
# auto: 開いたアドレスのホスト名で API を呼ぶ（localhost でも PC の IP でも動く）
NEXT_PUBLIC_BASE_URL=auto yarn dev &
DASH_PID=$!
for _ in $(seq 1 60); do
  [ "$(curl -s -o /dev/null -w '%{http_code}' http://localhost:3000/dashboard || true)" = "200" ] && break
  kill -0 "$DASH_PID" 2>/dev/null || { err "ダッシュボードが起動しませんでした"; cleanup; exit 1; }
  sleep 2
done

# ---------- 6. 接続情報 ----------
LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || echo '不明')"
cat <<EOF

==================================================
  起動しました
  ダッシュボード : http://localhost:3000/dashboard
  リザルト       : http://localhost:3000/result
  （同じ LAN の別の端末からは http://${LAN_IP}:3000/dashboard）
  PC の IP       : ${LAN_IP}
  API（この PC） : ${API_URL}
  API（LAN）     : http://${LAN_IP}:8080
  --- M5 の cert.h に書く値 ---
  LOCAL_URL      : http://${LAN_IP}:8080/register-new-power-generation-module
  MQTT_LOCAL_URL : ${LAN_IP}（ポート 1883）
  --- Minecraft Mod（config/enemaru.json）---
  同じ PC なら   : {"backendBaseUrl": "http://localhost:8080"}
  別の PC なら   : {"backendBaseUrl": "http://${LAN_IP}:8080"}
==================================================
  Ctrl+C でダッシュボードとバックエンドを両方停止します
EOF

wait "$DASH_PID" || true
cleanup
