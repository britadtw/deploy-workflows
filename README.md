# deploy-workflows

britad 家用伺服器（`10.168.10.20`）共用的部署 action。在 self-hosted runner 上：

1. 用 `default` builder build image，tag 是 `<name>:<run_id>-<attempt>` 和 `<name>:latest`
2. 舊容器改名成 `<name>__prev` 並停止，啟動新容器（`main_network`、`--restart unless-stopped`）
3. 等 Docker HEALTHCHECK 變成 `healthy`（沒有 HEALTHCHECK 就要求穩定跑 15 秒）
4. **成功**：刪掉舊容器；**失敗或被中斷**：刪掉新容器，舊容器改回原名重新啟動
5. 只保留最近 `keep_images` 個版本的 image，清掉超過 `cache_max_age` 沒用過的 build cache
6. 發 Telegram 通知（✅ 成功／↩️ 已退回／❌ 失敗），並寫進 Actions 的 job summary

## 用法

範本：[examples/deploy.yml](examples/deploy.yml)。分成兩段：

- **`verify`**（`ubuntu-latest`，push 和 PR 都跑）：只跑測試和 lint。**不用在這裡 `docker build`**：主機上 build 失敗時舊容器完全不受影響，新版不健康也會自動退回。測試放在雲端，是為了不讓套件的 install script 和測試程式碼在家用主機上執行。repo 沒有任何測試的話，整段 `verify` 可以刪掉。
- **`deploy`**（`self-hosted`）：只在 `main` 的 push 或手動觸發時跑，**絕對不能讓 PR 觸發**。

`deploy` job 只要：

```yaml
  deploy:
    needs: verify
    if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
    runs-on: self-hosted
    concurrency: { group: deploy-foo, cancel-in-progress: false }
    steps:
      - uses: actions/checkout@v5
      - uses: britadtw/deploy-workflows/docker-deploy@v1
        with:
          name: foo
          host_port: '3513'
          app_port: '3000'
          telegram_bot_token: ${{ secrets.TELEGRAM_BOT_TOKEN }}
          telegram_chat_id: ${{ secrets.TELEGRAM_CHAT_ID }}
```

## 參數

| 參數 | 預設 | 說明 |
|---|---|---|
| `name` | （必填） | 容器名稱 = image 名稱 = 子網域 |
| `app_port` | | 容器內 port |
| `host_port` | | 主機 port（`3513` 或 `127.0.0.1:3513`），留空不開 |
| `network` | `main_network` | 留空不接 |
| `env` | | 不是機密的環境變數，一行一個 `KEY=VALUE` |
| `secret_env` | | 機密環境變數，一行一個 `KEY=${{ secrets.X }}`；寫成 600 暫存檔，`docker run` 後立刻刪除 |
| `env_file` | | 主機上的 env 檔；有填但讀不到會失敗。只用在不想放 GitHub 的機密 |
| `volumes` | | 一行一個 `名稱:/路徑[:ro]`，named volume 自動建立 |
| `run_args` | | 其他 `docker run` 參數，一行一個，例如 `--add-host=host.docker.internal:host-gateway` |
| `build_args` | | 一行一個 `KEY=VALUE`，**不要放機密** |
| `dockerfile` / `context` | `Dockerfile` / `.` | |
| `restart` | `unless-stopped` | |
| `health_timeout` | `90` | 秒 |
| `keep_images` | `3` | 主機上保留的版本數 |
| `cache_max_age` | `720h` | 清掉多久沒用過的 build cache，留空不清（依大小上限在主機的 Docker 29 上清不動，所以改用時間） |
| `telegram_bot_token` / `telegram_chat_id` | | 留空不通知 |

輸出：`image`、`result`（`deployed` / `rolled_back` / `failed`）。

## 注意

- **Dockerfile 要有 `HEALTHCHECK`**，退回機制和主機的 host-health 監控都靠它
- `deploy` job 一定要設 `concurrency` 且 `cancel-in-progress: false`，避免部署到一半被取消
- **環境變數放哪裡**：
  - 一般機密（`DATABASE_URL`、`NEXTAUTH_SECRET`、OAuth key…）→ GitHub repo secrets，用 `secret_env` 傳
  - 多個服務共用的機密（Telegram）→ org secrets
  - 不是機密的設定（`NODE_ENV`、公開網址）→ 直接寫在 `env`
  - 外流代價特別高、不想放 GitHub 的（例如券商帳號）→ 主機上的 `env_file`
  - **不要用 `build_args` 傳機密**，會留在 image 裡
- `secret_env` 的值不能跨行（docker env 檔的限制），也不能有前後空白
- Telegram secret：`britadtw` org 設成 org secret；個人帳號的 repo 要在 repo 自己設
- 這個 repo 是 public，裡面不能有任何機密
- 改 `deploy.sh` 後先在主機上跑 `bash test/e2e.sh`，再發新版

## 發版

使用端鎖 `@v1`。相容的修改：

```bash
git tag -f v1 && git push -f origin v1
```

不相容的修改（改參數名稱、改預設行為）發 `v2`。
