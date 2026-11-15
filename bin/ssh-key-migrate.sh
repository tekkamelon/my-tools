#!/bin/sh
#
# ssh-key-migrate.sh
#   作業用マシン側で実行する SSH 公開鍵認証への移行補助スクリプト
#   - クライアント鍵ペアの生成（既定: ed25519）
#   - サーバーの authorized_keys への登録（登録済みならスキップ）
#   - パスワード認証を禁止した状態での鍵認証疎通検証
#   - ~/.ssh/config の鍵指定の確認（パスワードフォールバックの検出）
#   - サーバー側のパスワード認証無効化手順の表示（実行はしない）
#
set -eu

# ====== 変数の宣言 ======
script_name="$(basename "$0")"
ssh_dir="${HOME}/.ssh"
remote_host=""
remote_user="$(id -un)"
remote_port="22"
key_path=""
key_type="ed25519"
key_bits=""
key_comment=""
generate_key=1
auto_yes=0
connect_timeout="10"
control_dir=""
control_path=""
passphrase_state=""
agent_state="未登録"
# ====== 変数の宣言ここまで


# ====== 関数の宣言 ======
# 使い方の表示
print_usage() {
    cat <<USAGE_EOF
Usage: ${script_name} -H HOST [-u USER] [-p PORT] [-i KEY] [-t TYPE] [-b BITS]
                 [-C COMMENT] [-n] [-y] [-h]

Options:
  -H HOST     接続先ホスト（必須。~/.ssh/config の Host 別名を推奨）
  -u USER     接続ユーザー（既定: 実行ユーザー名）
  -p PORT     SSH ポート（既定: 22）
  -i KEY      秘密鍵のパス（既定: ~/.ssh/HOST）
  -t TYPE     鍵種別 ed25519|rsa|ecdsa（既定: ed25519）
  -b BITS     鍵長（既定: rsa=4096, ecdsa=521）
  -C COMMENT  公開鍵のコメント（既定: USER@HOST）
  -n          鍵生成を行わない（既存鍵の登録・検証のみ）
  -y          確認プロンプトを省略
  -h          ヘルプの表示

Examples:
  ${script_name} -H rei
  ${script_name} -H 192.168.1.145 -u tekkamelon -i ~/.ssh/rei
  ${script_name} -H legacy-host -t rsa -b 4096

Note:
  サーバー側の設定（sshd_config / dropbear）は変更しない。
  無効化手順は最後に表示するので、内容を確認して手動で実行する。
  パスワード入力は多重化（ControlMaster）で1回にまとめる。
  パスフレーズ付き鍵で ssh-agent 未登録の場合のみ、
  検証時にパスフレーズの入力を1回求める。
USAGE_EOF
}

# エラーメッセージの出力
print_error() {
    printf 'ERROR: %s\n' "$1" >&2
}

# 警告メッセージの出力
print_warn() {
    printf 'WARN: %s\n' "$1" >&2
}

# 処理段階の見出し出力
print_step() {
    printf '\n== %s\n' "$1"
}

# 多重化ソケットの後始末
cleanup() {
    if [ -n "${control_dir}" ] && [ -d "${control_dir}" ]; then

        rm -f "${control_dir}/cm"
        rmdir "${control_dir}" 2>/dev/null || :

    fi
}

# 確認プロンプト
confirm() {
    if [ "${auto_yes}" -eq 1 ]; then
        return 0
    fi

    printf '%s [y/N]: ' "$1" >&2

    answer=""
    read -r answer || answer=""

    case "${answer}" in
        y|Y|yes|YES)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

# 対話ログインの SSH 実行（多重化のマスター接続を作る）
ssh_interactive() {
    ssh \
        -o "ConnectTimeout=${connect_timeout}" \
        -o "NumberOfPasswordPrompts=3" \
        -o "ControlMaster=auto" \
        -o "ControlPath=${control_path}" \
        -o "ControlPersist=60" \
        -p "${remote_port}" \
        "${remote_user}@${remote_host}" "$@"
}

# パスワード認証を禁止した鍵認証のみの接続（非対話・パスフレーズ不要時）
ssh_pubkey_only_batch() {
    ssh \
        -o "BatchMode=yes" \
        -o "PasswordAuthentication=no" \
        -o "KbdInteractiveAuthentication=no" \
        -o "PubkeyAuthentication=yes" \
        -o "IdentitiesOnly=yes" \
        -o "ControlPath=none" \
        -o "StrictHostKeyChecking=accept-new" \
        -o "ConnectTimeout=${connect_timeout}" \
        -i "${key_path}" \
        -p "${remote_port}" \
        "${remote_user}@${remote_host}" "$@"
}

# パスワード認証を禁止した鍵認証のみの接続（パスフレーズ入力あり）
# 注意: NumberOfPasswordPrompts=0 を付けるとパスフレーズ入力まで抑止され、
#       暗号化鍵を復号できず "Permission denied (publickey)" になる。
#       パスワード認証は PasswordAuthentication=no と
#       KbdInteractiveAuthentication=no で塞いでいるため、この指定は不要。
ssh_pubkey_only_tty() {
    ssh \
        -o "BatchMode=no" \
        -o "PasswordAuthentication=no" \
        -o "KbdInteractiveAuthentication=no" \
        -o "PubkeyAuthentication=yes" \
        -o "IdentitiesOnly=yes" \
        -o "ControlPath=none" \
        -o "StrictHostKeyChecking=accept-new" \
        -o "ConnectTimeout=${connect_timeout}" \
        -i "${key_path}" \
        -p "${remote_port}" \
        "${remote_user}@${remote_host}" "$@"
}

# 権限の検査と是正コマンドの表示
check_permissions() {
    line="$1"
    mode="${line%%:*}"
    path="${line#*:}"

    # 下3桁のみで判定（setgid/setuid/sticky は無視）
    perms="$(printf '%s' "${mode}" | sed 's/^.*\([0-7][0-7][0-7]\)$/\1/')"
    group_digit="${perms#?}"
    group_digit="${group_digit%?}"
    other_digit="${perms#??}"

    case "${path}" in
        */.ssh/authorized_keys)
            case "${group_digit}${other_digit}" in
                *[2367]*)
                    print_warn "authorized_keys に group/other 書き込み権（${mode}）"
                    printf '      chmod 600 ~/.ssh/authorized_keys\n' >&2
                    ;;
            esac
            case "${other_digit}" in
                [4567])
                    print_warn "authorized_keys が他者読み取り可（${mode}）。登録鍵の一覧が漏れる"
                    printf '      chmod 600 ~/.ssh/authorized_keys\n' >&2
                    ;;
            esac
            ;;
        */.ssh)
            case "${group_digit}${other_digit}" in
                *[2367]*)
                    print_warn ".ssh に group/other 書き込み権（${mode}）"
                    printf '      chmod 700 ~/.ssh\n' >&2
                    ;;
            esac
            ;;
        *)
            case "${group_digit}${other_digit}" in
                *[2367]*)
                    print_warn "ホームディレクトリに group/other 書き込み権（${mode}）。StrictModes で鍵認証が拒否される"
                    printf '      chmod go-w ~\n' >&2
                    ;;
            esac
            ;;
    esac
}
# ====== 関数の宣言ここまで


# ====== 引数の解析 ======
while [ "${#}" -gt 0 ]; do
    case "${1}" in
        -H)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            remote_host="${2}"
            shift 2
            ;;
        -u)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            remote_user="${2}"
            shift 2
            ;;
        -p)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            remote_port="${2}"
            shift 2
            ;;
        -i)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            key_path="${2}"
            shift 2
            ;;
        -t)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            key_type="${2}"
            shift 2
            ;;
        -b)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            key_bits="${2}"
            shift 2
            ;;
        -C)
            if [ "${#}" -lt 2 ]; then

                print_error "引数値の不足"
                print_usage
                exit 1

            fi
            key_comment="${2}"
            shift 2
            ;;
        -n)
            generate_key=0
            shift
            ;;
        -y)
            auto_yes=1
            shift
            ;;
        -h|--help)
            print_usage
            exit 0
            ;;
        *)
            print_error "未知の引数: ${1}"
            print_usage
            exit 1
            ;;
    esac
done
# ====== 引数の解析ここまで


# 必須引数の検証
if [ -z "${remote_host}" ]; then

    print_error "接続先ホストの未指定"
    print_usage
    exit 1

fi

# 鍵種別の検証
case "${key_type}" in
    ed25519)
        key_bits=""
        ;;
    rsa)
        if [ -z "${key_bits}" ]; then

            key_bits="4096"

        fi
        ;;
    ecdsa)
        if [ -z "${key_bits}" ]; then

            key_bits="521"

        fi
        ;;
    *)
        print_error "未対応の鍵種別: ${key_type}"
        exit 1
        ;;
esac

# 鍵パスの既定値
if [ -z "${key_path}" ]; then

    key_path="${ssh_dir}/${remote_host}"

fi

case "${key_path}" in
    \~/*)
        key_path="${HOME}/${key_path#\~/}"
        ;;
esac

# 鍵コメントの既定値
if [ -z "${key_comment}" ]; then

    key_comment="${remote_user}@${remote_host}"

fi

# 多重化ソケットの準備
control_dir="$(mktemp -d "${TMPDIR:-/tmp}/ssh-key-migrate.XXXXXX")"
control_path="${control_dir}/cm"
trap cleanup EXIT
trap 'exit 1' INT TERM

printf '接続先        : %s@%s (port %s)\n' "${remote_user}" "${remote_host}" "${remote_port}"
printf '秘密鍵        : %s\n' "${key_path}"
printf '鍵種別        : %s\n' "${key_type}"
printf '登録のみ      : %s\n' "$( [ "${generate_key}" -eq 1 ] && printf 'no' || printf 'yes' )"

if ! confirm "この内容で続行する"; then

    printf '中止\n'
    exit 0

fi


# ====== 1. 前提コマンドの確認 ======
print_step "1/7 前提コマンドの確認"

for required_cmd in ssh ssh-keygen; do
    if ! command -v "${required_cmd}" >/dev/null 2>&1; then

        print_error "コマンドが不在: ${required_cmd}"
        exit 1

    fi
    printf 'ok  %s\n' "${required_cmd}"
done

if command -v ssh-copy-id >/dev/null 2>&1; then

    have_copy_id=1
    printf 'ok  ssh-copy-id\n'

else

    have_copy_id=0
    print_warn "ssh-copy-id が不在。公開鍵は ssh + cat で登録する"

fi


# ====== 2. 鍵ペアの準備 ======
print_step "2/7 鍵ペアの準備"

if [ -f "${key_path}" ]; then

    printf '秘密鍵は既存: %s\n' "${key_path}"

    if [ ! -f "${key_path}.pub" ]; then

        printf '公開鍵を再生成: %s.pub\n' "${key_path}"
        ssh-keygen -y -f "${key_path}" > "${key_path}.pub"

    fi

elif [ "${generate_key}" -eq 0 ]; then

    print_error "秘密鍵が不在（-n 指定のため生成しない）: ${key_path}"
    exit 1

else

    if [ ! -d "${ssh_dir}" ]; then

        mkdir -p "${ssh_dir}"
        chmod 700 "${ssh_dir}"

    fi

    if [ -f "${key_path}" ]; then

        print_error "鍵ファイルが既に存在: ${key_path}"
        exit 1

    fi

    printf '鍵ペアを生成: %s\n' "${key_path}"
    printf '（パスフレーズの入力を求められる。空欄は非推奨）\n'

    case "${key_type}" in
        ed25519)
            ssh-keygen -t ed25519 -a 100 -f "${key_path}" -C "${key_comment}"
            ;;
        rsa)
            ssh-keygen -t rsa -b "${key_bits}" -a 100 -f "${key_path}" -C "${key_comment}"
            ;;
        ecdsa)
            ssh-keygen -t ecdsa -b "${key_bits}" -f "${key_path}" -C "${key_comment}"
            ;;
    esac

fi

chmod 600 "${key_path}"
chmod 644 "${key_path}.pub"

if ssh-keygen -y -P '' -f "${key_path}" >/dev/null 2>&1; then

    passphrase_state="なし"

else

    passphrase_state="あり"

fi

# エージェントへの登録状態（パスフレーズ付き鍵の非対話利用可否）
if [ "${passphrase_state}" = "あり" ] && command -v ssh-add >/dev/null 2>&1; then

    if ssh-add -T "${key_path}.pub" >/dev/null 2>&1; then

        agent_state="登録済み"

    fi

fi

printf '指紋          : %s\n' "$(ssh-keygen -lf "${key_path}.pub")"
printf 'パスフレーズ  : %s\n' "${passphrase_state}"

if [ "${passphrase_state}" = "あり" ]; then

    printf 'エージェント  : %s\n' "${agent_state}"

    if [ "${agent_state}" = "未登録" ]; then

        printf '  → 検証時にパスフレーズの入力を1回求める。事前登録も可: ssh-add %s\n' "${key_path}"

    fi

fi


# ====== 3. サーバー到達性の確認 ======
print_step "3/7 サーバー到達性の確認（パスワードログイン）"

if ssh_interactive 'printf "reachable\n"'; then

    printf 'ok  ログイン成功\n'

else

    print_error "SSH ログインに失敗。ホスト名・ユーザー名・ポート・パスワードを確認する"
    exit 1

fi


# ====== 4. 公開鍵の登録 ======
print_step "4/7 公開鍵の登録"

key_blob="$(awk 'NR == 1 { print $2 }' "${key_path}.pub")"

if [ -z "${key_blob}" ]; then

    print_error "公開鍵の読み取りに失敗: ${key_path}.pub"
    exit 1

fi

if ssh_interactive "grep -qF '${key_blob}' \"\$HOME/.ssh/authorized_keys\" 2>/dev/null"; then

    printf '登録済みスキップ: 同一鍵が authorized_keys に存在\n'

else

    if [ "${have_copy_id}" -eq 1 ]; then

        printf 'ssh-copy-id で登録\n'
        ssh-copy-id \
            -i "${key_path}.pub" \
            -p "${remote_port}" \
            -o "ConnectTimeout=${connect_timeout}" \
            -o "ControlMaster=auto" \
            -o "ControlPath=${control_path}" \
            "${remote_user}@${remote_host}"

    else

        printf 'ssh + cat で登録\n'
        # shellcheck disable=SC2016 # リモート側で展開させる
        ssh_interactive 'umask 077; mkdir -p "$HOME/.ssh"; cat >> "$HOME/.ssh/authorized_keys"' \
            < "${key_path}.pub"

    fi

fi

printf 'サーバー側の権限\n'
# shellcheck disable=SC2016 # リモート側で展開させる
perm_report="$(ssh_interactive 'for p in "$HOME" "$HOME/.ssh" "$HOME/.ssh/authorized_keys"; do if [ -e "$p" ]; then printf "%s:%s\n" "$(stat -c %a "$p" 2>/dev/null || printf "?")" "$p"; fi; done')"

printf '%s\n' "${perm_report}" | while IFS= read -r perm_line; do

    if [ -n "${perm_line}" ]; then

        printf '  %s\n' "${perm_line}"
        check_permissions "${perm_line}"

    fi

done


# ====== 5. 鍵認証の検証 ======
print_step "5/7 鍵認証の検証（パスワード認証を禁止して接続）"

verify_ok=0

if [ "${passphrase_state}" = "あり" ] && [ "${agent_state}" = "未登録" ]; then

    printf 'パスフレーズ入力ありで検証する（エージェント未登録。パスワード認証は禁止のまま）\n'

    if ssh_pubkey_only_tty 'printf "key-auth-ok\n"'; then

        verify_ok=1

    fi

else

    printf '非対話で検証する（パスフレーズなし、またはエージェント登録済み）\n'

    if ssh_pubkey_only_batch 'printf "key-auth-ok\n"'; then

        verify_ok=1

    fi

fi

if [ "${verify_ok}" -eq 1 ]; then

    printf 'ok  この鍵だけでログイン可能\n'

else

    print_error "鍵認証でのログインに失敗"
    printf '  確認項目:\n' >&2
    printf '    1) サーバー側 authorized_keys の内容と権限（600 / .ssh は 700）\n' >&2
    printf '    2) ホームディレクトリが group/other 書き込み可になっていないか\n' >&2
    printf '    3) sshd_config の AuthorizedKeysFile / PubkeyAuthentication の設定\n' >&2
    printf '    4) ホスト指定の揺れ（別名と FQDN の取り違え）: 指定値 %s\n' "${remote_host}" >&2
    printf '    5) 鍵のパスフレーズ／エージェント状態: パスフレーズ %s / エージェント %s\n' \
        "${passphrase_state}" "${agent_state}" >&2
    printf '    6) 秘密鍵と公開鍵の不一致（指紋の再確認）: ssh-keygen -lf %s.pub\n' "${key_path}" >&2
    exit 1

fi


# ====== 6. クライアント側の鍵指定の確認 ======
print_step "6/7 ~/.ssh/config の鍵指定の確認"

# 接続はせず実効設定のみを取得（ssh -G）
effective_host="$(ssh -G "${remote_host}" 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')" || effective_host=""
identity_list="$(ssh -G "${remote_host}" 2>/dev/null | awk '$1 == "identityfile" { print $2 }')" || identity_list=""

key_tilde=""
case "${key_path}" in
    "${HOME}/"*)
        key_tilde='~'
        key_tilde="${key_tilde}/${key_path#"${HOME}/"}"
        ;;
esac

config_key_ok=0

while IFS= read -r identity_line; do

    if [ -z "${identity_line}" ]; then

        continue

    fi

    case "${identity_line}" in
        "${key_path}"|"${key_tilde}")
            config_key_ok=1
            ;;
    esac

done <<IDENTITY_EOF
${identity_list}
IDENTITY_EOF

if [ "${config_key_ok}" -eq 1 ]; then

    printf 'ok  ssh %s の IdentityFile に %s が含まれる\n' "${remote_host}" "${key_path}"

else

    print_warn "ssh ${remote_host} にこの鍵が紐付いていない（パスワードへフォールバックする）"
    printf '  現在の IdentityFile:\n' >&2
    printf '%s\n' "${identity_list}" | sed 's/^/    /' >&2
    printf '  ~/.ssh/config へ以下を追記するとパスワード入力が不要になる:\n' >&2
    cat <<CONFIG_EOF
Host ${remote_host}
    HostName ${effective_host:-192.0.2.1}
    User ${remote_user}
    Port ${remote_port}
    IdentityFile ${key_path}
    IdentitiesOnly yes
CONFIG_EOF

fi


# ====== 7. サーバー側の無効化手順の表示 ======
print_step "7/7 パスワード認証の無効化手順（サーバー側で手動実行）"

server_kind="$(ssh_interactive 'if [ -f /etc/openwrt_release ]; then printf "openwrt\n"; elif [ -f /etc/ssh/sshd_config ]; then printf "openssh\n"; elif [ -d /etc/dropbear ]; then printf "dropbear\n"; else printf "unknown\n"; fi' 2>/dev/null || printf 'unknown\n')"

printf '検出した認証デーモン: %s\n' "${server_kind}"

case "${server_kind}" in
    openssh)
        cat <<'GUIDE_EOF'

---- ここから（サーバー上で sudo 可能なユーザーとして実行）----
# 1) 実効値の確認
sudo sshd -T | grep -i '^passwordauthentication'

# 2) Include の有無を確認（Debian/Ubuntu は既定で有効）
sudo grep -F 'sshd_config.d' /etc/ssh/sshd_config

# 3a) Include されている場合：ドロップインで無効化（本体は無変更）
sudo sh -c 'printf "%s\n" "PasswordAuthentication no" "KbdInteractiveAuthentication no" "PubkeyAuthentication yes" > /etc/ssh/sshd_config.d/10-no-password.conf'
sudo chmod 644 /etc/ssh/sshd_config.d/10-no-password.conf

# 3b) Include されていない場合：本体を編集（sshd は最初の値を採用するため末尾追記では効かない）
sudo cp -p /etc/ssh/sshd_config "/etc/ssh/sshd_config.bak.$(date +%Y%m%d%H%M%S)"
sudo sed -i 's/^#\{0,1\}PasswordAuthentication .*/PasswordAuthentication no/' /etc/ssh/sshd_config
sudo grep -n '^PasswordAuthentication' /etc/ssh/sshd_config   # 行が無ければ手動で先頭付近に追記

# 4) 構文検証（NG なら 3) の変更を戻す）
sudo sshd -t && echo 'config OK'

# 5) 反映（既存セッションは切断されない）
sudo systemctl reload ssh 2>/dev/null || sudo systemctl reload sshd

# 6) 実効値の確認（→ no）
sudo sshd -T | grep -i '^passwordauthentication'

# 戻し方
sudo rm -f /etc/ssh/sshd_config.d/10-no-password.conf
sudo sshd -t && sudo systemctl reload ssh
---- ここまで ----
GUIDE_EOF
        ;;
    openwrt)
        cat <<'GUIDE_EOF'

---- ここから（ルーター上で root として実行）----
# 現状確認
uci show dropbear

# パスワード認証の無効化（公開鍵認証のみ許可）
uci set dropbear.@dropbear[0].PasswordAuth='off'
uci set dropbear.@dropbear[0].RootPasswordAuth='off'
uci commit dropbear
/etc/init.d/dropbear restart

# 反映確認（直後に別ターミナルから鍵認証でログインできることを確認する）
logread -e dropbear | tail -n 5

# 戻し方
uci set dropbear.@dropbear[0].PasswordAuth='on'
uci set dropbear.@dropbear[0].RootPasswordAuth='on'
uci commit dropbear
/etc/init.d/dropbear restart
---- ここまで ----
GUIDE_EOF
        ;;
    dropbear)
        cat <<'GUIDE_EOF'

---- ここから（サーバー上で root として実行）----
# dropbear 系は -s（パスワード認証禁止）/ -g（root のパスワード認証禁止）で起動する
# systemd 環境の例（起動オプションに付与）
systemctl cat dropbear | grep -F ExecStart

# 反映
sudo systemctl edit dropbear     # ExecStart を -s -g 付きで再定義
sudo systemctl daemon-reload
sudo systemctl restart dropbear
---- ここまで ----
GUIDE_EOF
        ;;
    *)
        printf '%s\n' "認証デーモンを判定できなかった。sshd_config / dropbear の設定を手動で確認する。" >&2
        ;;
esac

cat <<FINAL_EOF

パスワード認証を無効化する前に必ず確認すること:
  1. 現在のセッションは開いたままにする（閉じるのは検証が済んでから）
  2. 別ターミナルから鍵認証のみでログインできることを確認する
       ssh -o PasswordAuthentication=no -o IdentitiesOnly=yes -i ${key_path} -p ${remote_port} ${remote_user}@${remote_host} true
  3. この鍵を使う端末すべてで authorized_keys への登録が済んでいるか
     （他端末の鍵を消していないか）
  4. コンソール / 物理アクセス手段があるか（締め出し時の復旧手段）
  5. パスフレーズ付き鍵の場合 ssh-agent を併用する（cron 等の非対話実行では特に必須）
       eval "\$(ssh-agent -s)" && ssh-add ${key_path}

疎通確認済み: ${remote_user}@${remote_host} への鍵認証ログイン
FINAL_EOF
