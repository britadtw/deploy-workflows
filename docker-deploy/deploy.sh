#!/usr/bin/env bash
# britad 家用伺服器的 Docker 部署腳本。由 action.yml 呼叫，也可以在主機上直接跑（測試用）。
# 流程：build → 舊容器改名停止 → 啟動新容器 → 等 healthy
#       → 成功：刪掉舊容器；失敗：刪新容器、舊容器改回原名重新啟動
#       → 清舊 image、清太久沒用的 build cache → Telegram 通知
set -Eeuo pipefail

NAME=${DEPLOY_NAME:?DEPLOY_NAME is required}
APP_PORT=${DEPLOY_APP_PORT:-}
HOST_PORT=${DEPLOY_HOST_PORT:-}
NETWORK=${DEPLOY_NETWORK:-}
ENV_FILE=${DEPLOY_ENV_FILE:-}
ENV_RAW=${DEPLOY_ENV:-}
SECRET_ENV_RAW=${DEPLOY_SECRET_ENV:-}
VOLUMES=${DEPLOY_VOLUMES:-}
RUN_ARGS_RAW=${DEPLOY_RUN_ARGS:-}
BUILD_ARGS_RAW=${DEPLOY_BUILD_ARGS:-}
DOCKERFILE=${DEPLOY_DOCKERFILE:-Dockerfile}
CONTEXT=${DEPLOY_CONTEXT:-.}
RESTART=${DEPLOY_RESTART:-unless-stopped}
HEALTH_TIMEOUT=${DEPLOY_HEALTH_TIMEOUT:-90}
KEEP_IMAGES=${DEPLOY_KEEP_IMAGES:-3}
CACHE_MAX_AGE=${DEPLOY_CACHE_MAX_AGE:-}
TG_TOKEN=${DEPLOY_TELEGRAM_BOT_TOKEN:-}
TG_CHAT=${DEPLOY_TELEGRAM_CHAT_ID:-}
# 沒有 HEALTHCHECK 時，容器要穩定跑多久才算成功
NO_HEALTHCHECK_GRACE=${DEPLOY_NO_HEALTHCHECK_GRACE:-15}

TAG=${DEPLOY_TAG:-${GITHUB_RUN_ID:-manual$(date +%s)}-${GITHUB_RUN_ATTEMPT:-1}}
IMAGE="${NAME}:${TAG}"
PREV="${NAME}__prev"

RESULT=failed       # deployed | rolled_back | failed
DETAIL=''
SWAPPED=0           # 舊容器已經改名停掉，還沒收尾
HAD_PREV=0
PREV_WAS_RUNNING=0
SECRET_FILE=''      # secret_env 寫成的暫存 env 檔，docker run 後立刻刪除

log() { printf '\n==> %s\n' "$*"; }
warn() { echo "::warning::$*"; }
err() { echo "::error::$*"; }

lines() { # 把多行輸入拆成非空白行
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    [ -n "$line" ] && printf '%s\n' "$line"
  done <<<"$1"
}

container_exists() { docker container inspect "$1" >/dev/null 2>&1; }

# ---------- 健康檢查 ----------
wait_healthy() { # $1 容器 $2 秒數；回傳 0 健康、1 失敗
  local c=$1 timeout=$2 i state health has_hc running_since=0 restarts0
  # 舊容器的 RestartCount 可能本來就不是 0，所以看的是「等待期間有沒有增加」
  restarts0=$(docker inspect -f '{{.RestartCount}}' "$c" 2>/dev/null || echo 0)
  has_hc=$(docker inspect -f '{{if .Config.Healthcheck}}{{if .Config.Healthcheck.Test}}yes{{end}}{{end}}' "$c" 2>/dev/null || true)
  if [ "$has_hc" != yes ]; then
    warn "${c} 的 image 沒有 HEALTHCHECK，只檢查容器能穩定跑 ${NO_HEALTHCHECK_GRACE} 秒。建議在 Dockerfile 加 HEALTHCHECK。"
  fi
  for ((i = 1; i <= timeout; i++)); do
    state=$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$c" 2>/dev/null || echo 'missing 0')
    if [ "$state" != "running ${restarts0}" ]; then
      echo "容器狀態異常：${state}（status restartCount，開始時重啟次數 ${restarts0}）"
      return 1
    fi
    if [ "$has_hc" = yes ]; then
      health=$(docker inspect -f '{{.State.Health.Status}}' "$c" 2>/dev/null || true)
      case $health in
        healthy) echo "${c} healthy（${i} 秒）"; return 0 ;;
        unhealthy) echo "${c} unhealthy"; return 1 ;;
      esac
    else
      running_since=$((running_since + 1))
      if ((running_since >= NO_HEALTHCHECK_GRACE)); then echo "${c} 已穩定執行 ${running_since} 秒"; return 0; fi
    fi
    sleep 1
  done
  echo "${timeout} 秒內沒有變成 healthy"
  return 1
}

# ---------- 退回 ----------
rollback() {
  [ "$SWAPPED" = 1 ] || return 0
  SWAPPED=0
  log "退回上一版"
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  if [ "$HAD_PREV" = 1 ]; then
    docker rename "$PREV" "$NAME"
    if [ "$PREV_WAS_RUNNING" = 1 ]; then
      docker start "$NAME" >/dev/null
      if wait_healthy "$NAME" "$HEALTH_TIMEOUT"; then
        RESULT=rolled_back
      else
        DETAIL="${DETAIL} 退回後的舊版也沒有 healthy，請手動檢查。"
      fi
    else
      RESULT=rolled_back
      DETAIL="${DETAIL} 舊容器部署前就是停止狀態，維持停止。"
    fi
  fi
}

# ---------- 通知與摘要 ----------
notify() {
  local icon text repo sha msg url
  case $RESULT in
    deployed) icon='✅'; text='部署成功' ;;
    rolled_back) icon='↩️'; text='部署失敗，已退回上一版' ;;
    *) icon='❌'; text='部署失敗' ;;
  esac
  repo=${GITHUB_REPOSITORY:-local}
  sha=${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || echo '-')}
  msg=$(git log -1 --format=%s 2>/dev/null || true)
  url=''
  [ -n "${GITHUB_RUN_ID:-}" ] && url="${GITHUB_SERVER_URL:-https://github.com}/${repo}/actions/runs/${GITHUB_RUN_ID}"

  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "image=${IMAGE}"; echo "result=${RESULT}"; } >>"$GITHUB_OUTPUT"
  fi
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '### %s %s %s\n\n- image：`%s`\n- commit：`%s` %s\n%s\n' \
      "$icon" "$NAME" "$text" "$IMAGE" "${sha:0:7}" "$msg" "${DETAIL:+- ${DETAIL}}" >>"$GITHUB_STEP_SUMMARY"
  fi

  if [ -n "$TG_TOKEN" ] && [ -n "$TG_CHAT" ]; then
    local body
    body=$(printf '%s %s %s\n%s@%s %s%s%s' "$icon" "$NAME" "$text" "$repo" "${sha:0:7}" "$msg" \
      "${DETAIL:+$'\n'${DETAIL}}" "${url:+$'\n'${url}}")
    curl -fsS -m 15 -o /dev/null "https://api.telegram.org/bot${TG_TOKEN}/sendMessage" \
      --data-urlencode "chat_id=${TG_CHAT}" \
      --data-urlencode "text=${body}" \
      --data-urlencode 'disable_web_page_preview=true' \
      || warn 'Telegram 通知送出失敗'
  fi
}

on_exit() {
  local code=$?
  trap - EXIT INT TERM
  [ -n "$SECRET_FILE" ] && rm -f "$SECRET_FILE"
  if [ "$code" != 0 ] && [ "$SWAPPED" = 1 ]; then rollback || true; fi
  notify || true
  exit "$code"
}
trap on_exit EXIT
trap 'DETAIL="${DETAIL} 部署被中斷。"; exit 130' INT TERM

# ---------- 檢查輸入 ----------
[[ $NAME =~ ^[a-z0-9][a-z0-9_.-]*$ ]] || { err "name 只能用小寫英數、-、_、.：${NAME}"; exit 1; }
[[ $KEEP_IMAGES =~ ^[1-9][0-9]*$ ]] || { err "keep_images 要是正整數"; exit 1; }
[[ $HEALTH_TIMEOUT =~ ^[1-9][0-9]*$ ]] || { err "health_timeout 要是正整數"; exit 1; }
if [ -n "$HOST_PORT" ] && [ -z "$APP_PORT" ]; then err "有 host_port 就要填 app_port"; exit 1; fi

log "檢查環境"
docker info --format 'Docker {{.ServerVersion}}'
if [ -n "$NETWORK" ] && ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
  err "找不到 Docker network：${NETWORK}"; exit 1
fi
if [ -n "$ENV_FILE" ] && [ ! -r "$ENV_FILE" ]; then
  err "讀不到 env 檔：${ENV_FILE}"; exit 1
fi

RUN=(--name "$NAME" --restart "$RESTART"
  --label "deploy.repo=${GITHUB_REPOSITORY:-local}"
  --label "deploy.sha=${GITHUB_SHA:-}"
  --label "deploy.run=${GITHUB_RUN_ID:-}")
[ -n "$NETWORK" ] && RUN+=(--network "$NETWORK")
[ -n "$HOST_PORT" ] && RUN+=(-p "${HOST_PORT}:${APP_PORT}")
[ -n "$ENV_FILE" ] && RUN+=(--env-file "$ENV_FILE")

valid_env_line() { [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; }
n=0
while IFS= read -r e; do
  n=$((n + 1))
  valid_env_line "$e" || { err "env 第 ${n} 行格式要是 KEY=VALUE"; exit 1; }
  RUN+=(-e "$e")
done < <(lines "$ENV_RAW")
if [ -n "$SECRET_ENV_RAW" ]; then
  # 寫成權限 600 的暫存檔再用 --env-file 傳，機密不會出現在 process 參數裡；docker run 後立刻刪除。
  # 放在 env_file 之後，同名的變數以 secret_env 為準。錯誤訊息只講行號，不印內容。
  SECRET_FILE=$(umask 077 && mktemp "${RUNNER_TEMP:-/tmp}/deploy-env.XXXXXX")
  n=0
  while IFS= read -r e; do
    n=$((n + 1))
    valid_env_line "$e" || { err "secret_env 第 ${n} 行格式要是 KEY=VALUE"; exit 1; }
    printf '%s\n' "$e" >>"$SECRET_FILE"
  done < <(lines "$SECRET_ENV_RAW")
  RUN+=(--env-file "$SECRET_FILE")
fi
while IFS= read -r v; do
  src=${v%%:*}
  if [[ $src != /* && $src != .* ]]; then docker volume create "$src" >/dev/null; fi
  RUN+=(-v "$v")
done < <(lines "$VOLUMES")
while IFS= read -r a; do RUN+=("$a"); done < <(lines "$RUN_ARGS_RAW")

BUILD=()
while IFS= read -r a; do BUILD+=(--build-arg "$a"); done < <(lines "$BUILD_ARGS_RAW")

# ---------- Build ----------
log "Build ${IMAGE}"
# 固定用 default builder（docker driver），image 直接進本機。
# britad 使用者的 buildx 預設是 my-network-builder（docker-container driver），不指定會 build 到別處。
docker buildx build --builder default --load \
  -f "$DOCKERFILE" \
  -t "$IMAGE" -t "${NAME}:latest" \
  --label "org.opencontainers.image.source=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-local}" \
  --label "org.opencontainers.image.revision=${GITHUB_SHA:-}" \
  ${BUILD[@]+"${BUILD[@]}"} \
  "$CONTEXT"

# ---------- 替換容器 ----------
log "替換容器 ${NAME}"
if container_exists "$PREV"; then
  warn "發現上次留下的 ${PREV}，先刪掉"
  docker rm -f "$PREV" >/dev/null
fi
if container_exists "$NAME"; then
  HAD_PREV=1
  [ "$(docker inspect -f '{{.State.Running}}' "$NAME")" = true ] && PREV_WAS_RUNNING=1
  echo "舊版：$(docker inspect -f '{{.Config.Image}}' "$NAME")"
fi
SWAPPED=1
if [ "$HAD_PREV" = 1 ]; then
  docker rename "$NAME" "$PREV"
  docker stop -t 30 "$PREV" >/dev/null
fi

run_ok=1
docker run -d "${RUN[@]}" "$IMAGE" >/dev/null || run_ok=0
if [ -n "$SECRET_FILE" ]; then rm -f "$SECRET_FILE"; SECRET_FILE=''; fi
if [ "$run_ok" != 1 ]; then
  DETAIL='docker run 失敗。'
  exit 1
fi

log "等待 healthy（最多 ${HEALTH_TIMEOUT} 秒）"
if ! wait_healthy "$NAME" "$HEALTH_TIMEOUT"; then
  DETAIL='新版沒有通過健康檢查。'
  echo "---- ${NAME} 最後 80 行 log ----"
  docker logs --tail 80 "$NAME" 2>&1 || true
  exit 1
fi

SWAPPED=0
RESULT=deployed
[ "$HAD_PREV" = 1 ] && docker rm "$PREV" >/dev/null

# ---------- 清理 ----------
log "清理舊 image（保留最近 ${KEEP_IMAGES} 個）"
n=0
while IFS= read -r tag; do
  [ "$tag" = latest ] && continue
  [ "$tag" = '<none>' ] && continue
  n=$((n + 1))
  if ((n > KEEP_IMAGES)); then
    docker rmi "${NAME}:${tag}" >/dev/null 2>&1 && echo "刪除 ${NAME}:${tag}" || echo "保留 ${NAME}:${tag}（還有容器在用）"
  fi
done < <(docker images "$NAME" --format '{{.Tag}}')   # docker images 依建立時間新到舊
docker image prune -f >/dev/null || true

if [ -n "$CACHE_MAX_AGE" ]; then
  log "清除 ${CACHE_MAX_AGE} 以上沒用過的 build cache"
  # 依大小上限（--max-used-space / --reserved-space）在 Docker 29 的 default builder 上清不動，
  # 因為大部分 cache 和現有 image 共用；依最後使用時間清才有效。
  docker builder prune --all -f --filter "until=${CACHE_MAX_AGE}" | tail -1 || warn 'build cache 清理失敗'
fi

log "完成：${IMAGE}"
