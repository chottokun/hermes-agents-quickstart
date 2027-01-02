#!/bin/bash
set -e

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$DIR"

# ヘルプメッセージ
show_help() {
    cat << 'HELP_EOF'
hermes-agents-quickstart 統合管理スクリプト

使用方法:
  ./manage.sh [サービス/プロファイル] [コマンド]

クイック起動・再開:
  run (または up) 前回起動した構成で即座に再開 (初回は推奨構成 search up を起動)

目的別起動 (Compose Profiles):
  bot           【ボット常駐・軽量】Discord等ボット + SearXNG (WebUIなし・メモリ約100MB節約)
  search        【推奨・軽量】WebUI + SearXNG (Web検索対応)
  gateway       WebUI 最小構成 (メタ検索・Web抽出なし)
  full          全部入り完全構成 (WebUI + SearXNG + Firecrawl)
  all           full と同等 (全サービス一括起動)

対話・セットアップ:
  cli           対話型 CLI (TUI) セッションを起動
  cli search    SearXNG (Web検索) と連動して CLI を起動 (または ./manage.sh search cli)
  setup         Hermes Agent の初期セットアップ (TUI)

ビルド・更新:
  build         (開発用) hermes-agent サブモジュールを取得してローカルビルド
  update        公式Dockerイメージを更新 (例: ./manage.sh update [gateway|all] [--apply] [--prune])

個別サービス管理 (後方互換):
  hermes        Hermes Agent 単体操作
  searxng       SearXNG 単体操作
  firecrawl     Firecrawl 単体操作

システム全体操作:
  down          稼働中の全サービスを一括停止
  status        コンテナの稼働状況を表示

コマンド例:
  ./manage.sh run                           前回の起動構成を再開 (ワンコマンド起動)
  ./manage.sh bot up                        Discord等ボット常駐 (WebUI無効・メモリ節約)
  ./manage.sh search up                     WebUI + SearXNG を起動 (推奨)
  ./manage.sh gateway up                    WebUI のみ起動
  ./manage.sh full up                       全機能 (Firecrawl含む) を起動
  ./manage.sh update gateway --apply --prune Hermes本体のみ安全更新・再作成・旧イメージ削除
  ./manage.sh down                          全サービスを一括停止
  ./manage.sh status                        全サービスの稼働状況を表示
HELP_EOF
}

# 設定ファイル (data/config.yaml) の自動初期化
ensure_config() {
    if [ ! -f "$DIR/data/config.yaml" ] && [ -f "$DIR/config.yaml.example" ]; then
        mkdir -p "$DIR/data"
        cp "$DIR/config.yaml.example" "$DIR/data/config.yaml"
        echo "設定ファイルを自動配置しました: data/config.yaml"
    fi
}

# 非ブロッキングのセキュリティ警告（デフォルト値の検出）
check_env_warnings() {
    local dashboard_enabled="${1:-1}"
    if [ ! -f "$DIR/.env" ]; then
        return 0
    fi

    if ! grep -q "^SEARXNG_SECRET=" "$DIR/.env" 2>/dev/null; then
        echo "警告: .env に SEARXNG_SECRET が未設定です（デフォルト値を使用中）。本番では 'openssl rand -hex 32' 等での設定を推奨します。" >&2
    fi

    if [ "$dashboard_enabled" = "1" ]; then
        local dash_pass
        dash_pass=$(grep "^HERMES_DASHBOARD_BASIC_AUTH_PASSWORD=" "$DIR/.env" 2>/dev/null | cut -d= -f2- || true)
        if [ "$dash_pass" = "hermes_secure_pass" ] || [ "$dash_pass" = "change_me_to_strong_random_password" ]; then
            echo "警告: .env の HERMES_DASHBOARD_BASIC_AUTH_PASSWORD がサンプル値のままです。変更を推奨します。" >&2
        fi
    fi
}

# 起動構成の永続化
save_last_run() {
    mkdir -p "$DIR/data"
    echo "$*" > "$DIR/data/.last_run"
}

# ホスト固有の起動後フック (.gitignore 対象)
# ホスト固有の常駐プロセス起動や疎通確認は hooks/post-up.sh に外出しする。
run_post_up_hook() {
    local hook="$DIR/hooks/post-up.sh"
    if [ -x "$hook" ]; then
        echo "post-up フックを実行しています: hooks/post-up.sh"
        "$hook" || echo "警告: hooks/post-up.sh が異常終了しました (処理は継続します)" >&2
    fi
}

# 現在の Hermes Agent バージョン取得（稼働中コンテナがある場合のみ）
get_hermes_version() {
    docker compose exec -T gateway hermes --version 2>/dev/null | head -n 1 || echo "(未起動)"
}

# イメージ更新・適用・整理処理
handle_update() {
    local scope="all"
    local do_apply=0
    local do_prune=0
    local arg

    for arg in "$@"; do
        case "$arg" in
            gateway|hermes)
                scope="gateway"
                ;;
            all)
                scope="all"
                ;;
            --apply)
                do_apply=1
                ;;
            --prune)
                do_prune=1
                ;;
            *)
                echo "不明なオプションです: $arg (gateway, all, --apply, --prune)"
                exit 1
                ;;
        esac
    done

    local before_ver
    before_ver=$(get_hermes_version)
    echo "更新前バージョン: $before_ver"

    if [ "$scope" = "gateway" ]; then
        echo "Hermes Gateway イメージを最新に更新しています..."
        docker compose pull gateway
    else
        echo "公式イメージ（--profile search 含む）を最新に更新しています..."
        docker compose --profile search pull
    fi
    echo "イメージの更新が完了しました。"

    if [ "$do_apply" -eq 1 ]; then
        local last_file="$DIR/data/.last_run"
        local last_run="search up"
        if [ -f "$last_file" ]; then
            local saved_run
            saved_run=$(head -n 1 "$last_file" | tr -d '\r')
            if [ -n "$saved_run" ]; then
                last_run="$saved_run"
            fi
        fi

        local dash_val="1"
        local mode="search"
        local -a compose_profile_args=(--profile search)
        case "$last_run" in
            "bot up"*)
                dash_val="0"
                mode="bot"
                compose_profile_args=(--profile search)
                ;;
            "search up"*)
                dash_val="1"
                mode="search"
                compose_profile_args=(--profile search)
                ;;
            "gateway up"*|"hermes up"*)
                dash_val="1"
                mode="gateway"
                compose_profile_args=()
                ;;
            "full up"*|"all up"*)
                dash_val="1"
                mode="full"
                compose_profile_args=(--profile search)
                ;;
            *)
                dash_val="1"
                mode="search"
                compose_profile_args=(--profile search)
                ;;
        esac

        if [ "$scope" = "gateway" ]; then
            echo "Hermes Gateway コンテナのみを再作成しています (mode=$mode, --no-deps, HERMES_DASHBOARD=$dash_val)..."
            HERMES_DASHBOARD="$dash_val" docker compose "${compose_profile_args[@]}" up -d --no-deps gateway
        else
            echo "構成を再適用しています (last_run='$last_run', mode=$mode, HERMES_DASHBOARD=$dash_val)..."
            if [ "$mode" = "gateway" ]; then
                HERMES_DASHBOARD="$dash_val" docker compose up -d gateway
            else
                HERMES_DASHBOARD="$dash_val" docker compose --profile search up -d
            fi
            if [ "$mode" = "full" ] && [ -d "$DIR/services/firecrawl/src" ]; then
                "$DIR/services/firecrawl/run.sh" up
            fi
        fi
        run_post_up_hook
        if [ "$scope" = "gateway" ] || [ "$mode" = "gateway" ]; then
            echo "=== コンテナ稼働状況 (gateway) ==="
            docker compose ps gateway
        else
            echo "=== コンテナ稼働状況 ==="
            docker compose --profile search ps
            if [ "$mode" = "full" ] && [ -d "$DIR/services/firecrawl/src" ]; then
                "$DIR/services/firecrawl/run.sh" status || true
            fi
        fi
        local after_ver
        after_ver=$(get_hermes_version)
        echo "更新後バージョン: $after_ver"
        echo "ヒント: 設定スキーマが自動移行された場合、バックアップは data/backups/config/ に保存されます。"
    fi

    if [ "$do_prune" -eq 1 ]; then
        echo "不要な旧 Docker イメージを削除しています..."
        docker image prune -f
    fi
}

# 前回起動構成の再実行
handle_run() {
    local last_file="$DIR/data/.last_run"
    if [ -f "$last_file" ]; then
        local last_cmd
        last_cmd=$(head -n 1 "$last_file" | tr -d '\r')
        if [ -n "$last_cmd" ]; then
            echo "前回の起動構成を再実行します: ./manage.sh $last_cmd"
            # shellcheck disable=SC2086
            "$DIR/manage.sh" $last_cmd
            return $?
        fi
    fi
    echo "初回起動のため、推奨構成 (WebUI + SearXNG) で起動します: ./manage.sh search up"
    "$DIR/manage.sh" search up
}

# SearXNG 検索連動 CLI 起動
run_cli_search() {
    ensure_config
    check_env_warnings "0"
    save_last_run "cli" "search"
    echo "SearXNG を内部ネットワークで起動しています..."
    docker compose --profile search up -d searxng
    echo "Hermes CLI セッション (SearXNG Web検索連動) を開始します..."
    docker compose run --rm cli
    echo ""
    echo "CLI セッションを終了しました。"
    echo "※ SearXNG はバックグラウンドで稼働中です。停止する場合は './manage.sh search down' を実行してください。"
}

# ローカルビルド処理
handle_build() {
    echo "=== Hermes Agent ローカルビルド ==="
    if [ ! -f "$DIR/hermes-agent/Dockerfile" ]; then
        echo "サブモジュール hermes-agent が見つかりません。Git サブモジュールを取得します..."
        git submodule update --init --recursive
    fi
    echo "ローカルイメージ (hermes-agent:local) をビルドしています..."
    docker compose -f docker-compose.yml -f docker-compose.build.yml build "$@"
    echo "ビルドが完了しました！"
    echo ""
    echo "ローカルビルドイメージを使用するには、.env に以下を設定してください:"
    echo "  HERMES_IMAGE=hermes-agent:local"
    echo ""
    read -r -p ".env の HERMES_IMAGE を hermes-agent:local に設定しますか？ [Y/n]: " ans || ans="y"
    case "$ans" in
        [nN]*)
            echo "設定をスキップしました。"
            ;;
        *)
            if grep -q "^HERMES_IMAGE=" .env 2>/dev/null; then
                sed -i 's/^HERMES_IMAGE=.*/HERMES_IMAGE=hermes-agent:local/' .env
            else
                echo "HERMES_IMAGE=hermes-agent:local" >> .env
            fi
            echo ".env を更新しました: HERMES_IMAGE=hermes-agent:local"
            ;;
    esac
}

TARGET="${1:-status}"
ACTION="${2:-status}"

case "$TARGET" in
    # --------------------------------------------------
    # ワンコマンド起動・再開
    # --------------------------------------------------
    run|up)
        handle_run
        ;;
    # --------------------------------------------------
    # 目的別起動オプション (Profiles)
    # --------------------------------------------------
    bot)
        case "$ACTION" in
            up)
                ensure_config
                check_env_warnings "0"
                save_last_run "bot" "up"
                echo "Hermes Bot + SearXNG (WebUIなし・メモリ節約構成) を起動しています..."
                HERMES_DASHBOARD=0 docker compose --profile search up -d
                run_post_up_hook
                echo "起動完了: Discord等のボットがバックグラウンド常駐しました (WebUI: 無効 / SearXNG: 内部DNS: searxng:8080)"
                ;;
            down)
                echo "Hermes Bot + SearXNG を停止しています..."
                docker compose --profile search down
                ;;
            logs)
                docker compose --profile search logs -f gateway
                ;;
            status)
                docker compose --profile search ps
                ;;
            *)
                echo "不明なコマンドです: $ACTION (up, down, logs, status)"
                exit 1
                ;;
        esac
        ;;

    search)
        case "$ACTION" in
            up)
                ensure_config
                check_env_warnings "1"
                save_last_run "search" "up"
                echo "WebUI + SearXNG (推奨軽量構成) を起動しています..."
                docker compose --profile search up -d
                run_post_up_hook
                echo "起動完了: WebUI (http://127.0.0.1:9119) / SearXNG (内部DNS: searxng:8080)"
                ;;
            down)
                echo "WebUI + SearXNG を停止しています..."
                docker compose --profile search down
                ;;
            logs)
                docker compose --profile search logs -f
                ;;
            status)
                docker compose --profile search ps
                ;;
            cli)
                run_cli_search
                ;;
            *)
                echo "不明なコマンドです: $ACTION (up, down, logs, status, cli)"
                exit 1
                ;;
        esac
        ;;

    gateway|hermes)
        case "$ACTION" in
            up)
                ensure_config
                check_env_warnings "1"
                save_last_run "gateway" "up"
                echo "Hermes Gateway (WebUI 最小構成) を起動しています..."
                docker compose up -d gateway
                run_post_up_hook
                echo "起動完了: WebUI (http://127.0.0.1:9119)"
                ;;
            down)
                echo "Hermes Gateway を停止しています..."
                docker compose stop gateway
                ;;
            logs)
                docker compose logs -f gateway
                ;;
            cli)
                ensure_config
                docker compose run --rm cli
                ;;
            setup)
                ensure_config
                docker compose run --rm cli setup
                ;;
            status)
                docker compose ps gateway
                ;;
            *)
                echo "不明なコマンドです: $ACTION (up, down, logs, cli, setup, status)"
                exit 1
                ;;
        esac
        ;;

    searxng)
        case "$ACTION" in
            up)
                check_env_warnings "0"
                echo "SearXNG を起動しています..."
                docker compose --profile search up -d searxng
                echo "SearXNG が内部ネットワークで起動しました (searxng:8080)。"
                ;;
            down)
                echo "SearXNG を停止しています..."
                docker compose stop searxng
                ;;
            logs)
                docker compose logs -f searxng
                ;;
            status)
                docker compose ps searxng
                ;;
            *)
                echo "不明なコマンドです: $ACTION (up, down, logs, status)"
                exit 1
                ;;
        esac
        ;;

    firecrawl)
        case "$ACTION" in
            setup)
                "$DIR/services/firecrawl/setup.sh"
                ;;
            up|down|logs|status)
                "$DIR/services/firecrawl/run.sh" "$ACTION"
                ;;
            *)
                echo "不明なコマンドです: $ACTION (setup, up, down, logs, status)"
                exit 1
                ;;
        esac
        ;;

    full|all)
        case "$ACTION" in
            up)
                ensure_config
                check_env_warnings "1"
                save_last_run "full" "up"
                echo "=== 1. WebUI + SearXNG を起動 ==="
                docker compose --profile search up -d
                echo "=== 2. Firecrawl を起動 ==="
                "$DIR/services/firecrawl/run.sh" up
                run_post_up_hook
                echo "全サービスが内部ネットワーク上で起動しました。"
                echo "WebUI: http://127.0.0.1:9119"
                echo 'ヒント: Firecrawl による本文抽出を有効にするには、data/config.yaml の extract_backend を "firecrawl" に設定してください。'
                ;;
            down)
                echo "全サービスを停止しています..."
                "$DIR/services/firecrawl/run.sh" down || true
                docker compose --profile search down || true
                echo "全サービスが停止しました。"
                ;;
            status)
                docker compose --profile search ps
                "$DIR/services/firecrawl/run.sh" status || true
                ;;
            *)
                echo "不明なコマンドです: $ACTION (up, down, status)"
                exit 1
                ;;
        esac
        ;;

    # --------------------------------------------------
    # 対話 / セットアップ / ビルド / 更新
    # --------------------------------------------------
    cli)
        if [ "$ACTION" = "search" ]; then
            run_cli_search
        else
            ensure_config
            save_last_run "cli"
            docker compose run --rm cli
        fi
        ;;

    cli-search)
        run_cli_search
        ;;

    setup)
        ensure_config
        docker compose run --rm cli setup
        ;;

    build)
        shift
        handle_build "$@"
        ;;

    update|pull)
        shift
        handle_update "$@"
        ;;

    down)
        echo "稼働中の全サービスを停止しています..."
        if [ -d "$DIR/services/firecrawl/src" ]; then
            "$DIR/services/firecrawl/run.sh" down || true
        fi
        docker compose --profile search down || true
        docker compose down || true
        echo "停止が完了しました。"
        ;;

    status)
        echo "=== コンテナ稼働状況 ==="
        docker compose --profile search ps
        if [ -d "$DIR/services/firecrawl/src" ]; then
            echo ""
            echo "--- Firecrawl ---"
            "$DIR/services/firecrawl/run.sh" status || true
        fi
        ;;

    help|-h|--help)
        show_help
        ;;

    *)
        show_help
        exit 1
        ;;
esac
