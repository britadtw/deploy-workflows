#!/usr/bin/env bash
# 在 britad 主機上跑：bash test/e2e.sh
# 用 deploy-e2e-test 這個容器跑過「首次部署、更新、健康檢查失敗退回、啟動就掛退回、保留版本數」。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
NAME=deploy-e2e-test
VOL=deploy-e2e-test-data
TMPD=$(mktemp -d)   # 當作 RUNNER_TEMP，確認 secret_env 的暫存檔有被刪掉
export RUNNER_TEMP=$TMPD
SECRET_ENV_DEFAULT=$'E2E_SECRET=s3cr=t with spaces\nE2E_OVERRIDE=from-secret'
fails=0

cleanup() {
  docker rm -f "$NAME" "${NAME}__prev" >/dev/null 2>&1
  docker images "$NAME" --format '{{.Repository}}:{{.Tag}}' | xargs -r docker rmi -f >/dev/null 2>&1
  docker volume rm "$VOL" >/dev/null 2>&1
  rm -rf "$TMPD"
  true
}
deploy() { # $1 tag $2 VERSION $3 MODE
  DEPLOY_NAME=$NAME DEPLOY_TAG=$1 DEPLOY_CONTEXT=test/fixture DEPLOY_DOCKERFILE=test/fixture/Dockerfile \
  DEPLOY_NETWORK=main_network DEPLOY_VOLUMES="$VOL:/data" \
  DEPLOY_RUN_ARGS=$'--add-host=host.docker.internal:host-gateway\n--env=E2E=1' \
  DEPLOY_BUILD_ARGS=$'VERSION='"$2"$'\nMODE='"$3" \
  DEPLOY_ENV=$'NODE_ENV=production\nE2E_PLAIN=a=b' \
  DEPLOY_SECRET_ENV=${SECRET_ENV-$SECRET_ENV_DEFAULT} \
  DEPLOY_HEALTH_TIMEOUT=30 DEPLOY_KEEP_IMAGES=2 DEPLOY_CACHE_MAX_AGE=100000h \
  bash docker-deploy/deploy.sh >"/tmp/$NAME-$1.log" 2>&1
}
serving() { docker exec "$NAME" wget -qO- http://127.0.0.1:8080/ 2>/dev/null; }
check() { # $1 說明 $2 實際 $3 預期
  if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1：得到 '$2'，預期 '$3'"; fails=$((fails + 1)); fi
}

cleanup
mkdir -p "$TMPD"
echo "1. 首次部署"
deploy t1 v1 ok; check 'exit code' $? 0; check '內容' "$(serving)" v1
check 'volume 已建立' "$(docker volume inspect -f '{{.Name}}' $VOL 2>/dev/null)" $VOL
check 'run_args 的 env' "$(docker exec $NAME printenv E2E)" 1
check 'env' "$(docker exec $NAME printenv E2E_PLAIN)" 'a=b'
check 'secret_env（含 = 和空白）' "$(docker exec $NAME printenv E2E_SECRET)" 's3cr=t with spaces'
check 'secret 暫存檔已刪除' "$(ls -A "$TMPD")" ''
check '接上 main_network' "$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' $NAME)" main_network

echo "2. 更新"
deploy t2 v2 ok; check 'exit code' $? 0; check '內容' "$(serving)" v2
check '沒有留下 __prev' "$(docker ps -a --filter name=${NAME}__prev -q)" ''

echo "3. 健康檢查失敗 → 退回"
deploy t3 v3 unhealthy; check 'exit code' $? 1; check '退回 v2' "$(serving)" v2
check 'image 是 t2' "$(docker inspect -f '{{.Config.Image}}' $NAME)" "$NAME:t2"

echo "4. 啟動就掛 → 退回"
deploy t4 v4 crash; check 'exit code' $? 1; check '退回 v2' "$(serving)" v2
check '容器在跑' "$(docker inspect -f '{{.State.Running}}' $NAME)" true

echo "5. 連續成功後只留 2 個版本"
deploy t5 v5 ok; deploy t6 v6 ok; check 'exit code' $? 0; check '內容' "$(serving)" v6
check '剩下的 tag' "$(docker images $NAME --format '{{.Tag}}' | grep -v latest | sort | tr '\n' ' ')" 't5 t6 '

echo "6. 舊容器原本是停止的 → 失敗後維持停止"
docker stop $NAME >/dev/null
deploy t7 v7 unhealthy; check 'exit code' $? 1
check '還是 t6 且停止' "$(docker inspect -f '{{.Config.Image}} {{.State.Running}}' $NAME)" "$NAME:t6 false"

echo "7. secret_env 格式錯誤 → 不動到舊容器、不印出內容"
docker start $NAME >/dev/null
SECRET_ENV=$'GOOD=1\nnot a valid line hunter2' deploy t8 v8 ok; check 'exit code' $? 1
check '還是 t6' "$(docker inspect -f '{{.Config.Image}}' $NAME)" "$NAME:t6"
check 'log 沒有機密內容' "$(grep -c hunter2 /tmp/$NAME-t8.log)" 0
check 'secret 暫存檔已刪除' "$(ls -A "$TMPD")" ''

cleanup
echo
if [ "$fails" = 0 ]; then echo "全部通過"; else echo "${fails} 項失敗，log 在 /tmp/${NAME}-*.log"; exit 1; fi
