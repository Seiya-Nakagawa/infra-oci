#!/bin/bash
# OS の自動更新・再起動後の確認に関する異常を OCI Notifications へ発行する
# 使い方: os-notify.sh <タイトル> <本文>
# 通知先と OCI CLI は、DB バックアップの失敗通知と同じ設定を使う
set -euo pipefail

TITLE="${1:?タイトルを指定してください}"
BODY="${2:?本文を指定してください}"

source /etc/mysql-backup.env
export OCI_CLI_AUTH=instance_principal

"$OCI_CLI_BIN" ons message publish --topic-id "$BACKUP_TOPIC_ID" \
  --title "[$(hostname)] $TITLE" \
  --body "$BODY" \
  > /dev/null
