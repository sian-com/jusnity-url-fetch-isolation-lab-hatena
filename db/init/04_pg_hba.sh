#!/bin/sh
# 検索用ロールは、内部ネットワークのどこからでもパスワードなしで接続できるようにしている
set -eu
sed -i '1i host lab_press lab_search all trust' "$PGDATA/pg_hba.conf"
