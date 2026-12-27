#!/bin/sh
set -eu
IFS=$(printf '\n\t')
export POSIXLY_CORRECT=1

# ====== 変数の宣言 ======
target_version="${DSH_TARGET_VERSION:-0.4.0-rc.1}"
dsh_home="${DSH_HOME:-${HOME}/.dsh}"
profiles_dir="${dsh_home}/profiles"
work_dir=""
runtime_tmp=""
# ====== 変数の宣言ここまで ======

# ====== 関数の宣言 ======
log() {

	printf '[upgrade-dsh] %s\n' "${*}" >&2

}

die() {

	printf '[upgrade-dsh] エラー: %s\n' "${*}" >&2
	exit 1

}

usage() {

	cat <<EOF
Usage: $(basename "${0}") [-v VERSION] [-h]

dsh を指定バージョンへ更新し、追従できないプラグインを削除します。

Options:
  -v VERSION  dsh のインストール先バージョン (既定: ${target_version})
  -h, --help  このヘルプを表示

Environment:
  DSH_TARGET_VERSION  -v 未指定時のバージョン
  DSH_HOME            dsh の設定ディレクトリ (既定: \${HOME}/.dsh)
EOF

}

cleanup() {

	if [ -n "${work_dir}" ]; then
		rm -rf "${work_dir}"
	fi
	if [ -n "${runtime_tmp}" ]; then
		rm -rf "${runtime_tmp}"
	fi

}

list_third_party_plugins() {

	list_profile_dir="${1}"
	node - "${list_profile_dir}" <<'NODE'
const fs = require('node:fs')
const path = require('node:path')

const [profileDir] = process.argv.slice(2)
const manifest = JSON.parse(fs.readFileSync(path.join(profileDir, 'package.json'), 'utf8'))
for (const name of Object.keys(manifest.dependencies ?? {})) {
	if (!name.startsWith('@deepseek-ai/')) console.log(name)
}
NODE

}

cleanup_patch_entries() {

	patch_profile_dir="${1}"
	patch_removed_file="${2}"
	node - "${patch_profile_dir}/cordis.patch.yml" "${dsh_home}/cordis.patch.yml" "${patch_removed_file}" <<'NODE'
const fs = require('node:fs')

const args = process.argv.slice(2)
const removedFile = args.pop()
const patchFiles = args
const removed = new Set(fs.readFileSync(removedFile, 'utf8').split(/\r?\n/).filter(Boolean))

for (const file of patchFiles) {
	if (!fs.existsSync(file)) continue

	const raw = fs.readFileSync(file, 'utf8')
	const eol = raw.includes('\r\n') ? '\r\n' : '\n'
	const hadTrailingNewline = raw.endsWith('\n')
	const lines = raw.split(/\r?\n/)
	if (hadTrailingNewline) lines.pop()

	const blocks = []
	let current = null
	for (const line of lines) {
		if (/^-[ \t]/.test(line) || line === '-') {
			if (current !== null) blocks.push(current)
			current = [line]
		} else if (current === null) {
			blocks.push([line])
		} else {
			current.push(line)
		}
	}
	if (current !== null) blocks.push(current)

	const kept = []
	blocks.forEach(block => {
		let entryName = null
		for (const line of block) {
			const match = line.match(/^(?:-[ \t]+|[ \t]{1,2})name:[ \t]*(?:"([^"]+)"|'([^']+)'|([^\s#]+))/)
			if (match) {
				entryName = match[1] ?? match[2] ?? match[3]
				break
			}
		}
		if (entryName !== null && removed.has(entryName)) return
		kept.push(...block)
	})

	const output = kept.join(eol) + (hadTrailingNewline ? eol : '')
	if (output === raw) continue

	const tmpFile = `${file}.tmp-${process.pid}`
	const mode = fs.statSync(file).mode
	fs.writeFileSync(tmpFile, output)
	fs.chmodSync(tmpFile, mode)
	fs.renameSync(tmpFile, file)
	console.log(`patch 項目を除去: ${file}`)
}
NODE

}
# ====== 関数の宣言ここまで ======

# ====== 引数の解析 ======
while [ "${#}" -gt 0 ]; do

	case "${1}" in
		-v)
			if [ "${#}" -lt 2 ]; then
				die "-v にはバージョンが必要です"
			fi
			target_version="${2}"
			shift 2
			;;
		-v=*)
			target_version="${1#-v=}"
			if [ -z "${target_version}" ]; then
				die "-v にはバージョンが必要です"
			fi
			shift
			;;
		-h|--help)
			usage
			exit 0
			;;
		*)
			die "未知の引数: ${1}"
			;;
	esac

done
# ====== 引数の解析ここまで ======

# ====== 一時領域と環境の準備 ======
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/upgrade-dsh.XXXXXX")
trap cleanup EXIT HUP INT TERM

if [ -z "${XDG_RUNTIME_DIR:-}" ] || [ ! -w "${XDG_RUNTIME_DIR}" ]; then
	runtime_tmp=$(mktemp -d "${TMPDIR:-/tmp}/dsh-pnpm-runtime.XXXXXX")
	chmod 700 "${runtime_tmp}"
	XDG_RUNTIME_DIR="${runtime_tmp}"
	export XDG_RUNTIME_DIR
fi
# ====== 一時領域と環境の準備ここまで ======

# ====== 前提コマンドと Node.js バージョンの確認 ======
command -v node >/dev/null 2>&1 || die "node コマンドが見つかりません"
command -v npm >/dev/null 2>&1 || die "npm コマンドが見つかりません"

node - <<'NODE' || die "Node.js 24.22.3 以上または 26.13.1 以上が必要です (現在: $(node -v))"
const [major, minor, patch] = process.versions.node.split(/[.-]/).slice(0, 3).map(Number)
const supported =
	(major === 24 && (minor > 22 || (minor === 22 && patch >= 3))) ||
	(major === 26 && (minor > 13 || (minor === 13 && patch >= 1))) ||
	major > 26
process.exit(supported ? 0 : 1)
NODE
# ====== 前提コマンドと Node.js バージョンの確認ここまで ======

# ====== dsh のインストール ======
npm_bin="$(npm prefix -g)/bin"
PATH="${npm_bin}:${PATH}"
export PATH

current_version=""
if command -v dsh >/dev/null 2>&1; then
	current_version=$(dsh --version 2>/dev/null | head -n 1)
fi

if [ "${current_version}" = "${target_version}" ]; then
	log "dsh ${target_version} は既にインストール済み"
else
	log "dsh ${target_version} をインストール"
	npm install -g "@deepseek-ai/dsh@${target_version}"
fi
command -v dsh >/dev/null 2>&1 || die "dsh コマンドが見つかりません"

runtime_version=$(dsh --version 2>/dev/null | head -n 1)
log "インストール済み dsh バージョン: ${runtime_version}"

npm_root=$(npm root -g)
dsh_package_dir="${npm_root}/@deepseek-ai/dsh"
[ -d "${dsh_package_dir}" ] || die "dsh パッケージの配置先が見つかりません: ${dsh_package_dir}"
# ====== dsh のインストールここまで ======

# ====== プロファイルごとのプラグイン整理 ======
if [ ! -d "${profiles_dir}" ]; then
	log "プロファイルディレクトリが見つかりません: ${profiles_dir}"
else

	for profile_dir in "${profiles_dir}"/*; do

		[ -d "${profile_dir}" ] || continue
		[ -f "${profile_dir}/package.json" ] || continue

		profile_name=$(basename "${profile_dir}")
		removed_file="${work_dir}/${profile_name}.removed"
		incompatible_file="${work_dir}/${profile_name}.incompatible"
		dump_err_file="${work_dir}/${profile_name}.dump.err"
		: > "${removed_file}"
		: > "${incompatible_file}"

		# 宣言上の互換性を満たさないプラグインの検出
		node - "${profile_dir}" "${runtime_version}" "${dsh_package_dir}" > "${incompatible_file}" <<'NODE'
const fs = require('node:fs')
const path = require('node:path')
const { createRequire } = require('node:module')

const [profileDir, runtimeVersion, dshPackageDir] = process.argv.slice(2)
const semver = createRequire(path.join(dshPackageDir, 'package.json'))('semver')
const manifest = JSON.parse(fs.readFileSync(path.join(profileDir, 'package.json'), 'utf8'))
const dependencies = Object.keys(manifest.dependencies ?? {})

const satisfies = range => {
	if (typeof range !== 'string' || range.trim() === '') return false
	try {
		return semver.satisfies(runtimeVersion, range, { includePrerelease: true })
	} catch {
		return false
	}
}

const hasOwn = (value, key) => Object.prototype.hasOwnProperty.call(value, key)

const unmetRequirements = plugin => {
	const enginesValue = hasOwn(plugin, 'engines') ? plugin.engines : {}
	if (typeof enginesValue !== 'object' || enginesValue === null || Array.isArray(enginesValue)) return true
	if (hasOwn(enginesValue, 'dsh')) return !satisfies(enginesValue.dsh)

	const peersValue = hasOwn(plugin, 'peerDependencies') ? plugin.peerDependencies : {}
	if (typeof peersValue !== 'object' || peersValue === null || Array.isArray(peersValue)) return true

	for (const [name, range] of Object.entries(peersValue)) {
		if (name !== '@deepseek-ai/dsh' && !name.startsWith('@deepseek-ai/dsh-')) continue
		if (typeof range !== 'string') return true
		const requirement = ['workspace:^', 'workspace:~', 'workspace:*'].includes(range)
			? runtimeVersion
			: range
		if (!satisfies(requirement)) return true
	}
	return false
}

for (const name of dependencies) {
	if (name.startsWith('@deepseek-ai/')) continue

	const pluginManifestPath = path.join(profileDir, 'node_modules', name, 'package.json')
	if (!fs.existsSync(pluginManifestPath)) {
		console.error(`プラグイン ${name} の package.json が見つかりません: ${pluginManifestPath}`)
		continue
	}

	try {
		const plugin = JSON.parse(fs.readFileSync(pluginManifestPath, 'utf8'))
		if (unmetRequirements(plugin)) console.log(name)
	} catch (error) {
		console.error(`プラグイン ${name} の package.json を読み込めません: ${String(error)}`)
		console.log(name)
	}
}
NODE

		# 宣言上互換性のないプラグインの削除
		while IFS= read -r package_name; do

			[ -n "${package_name}" ] || continue
			if ! command -v pnpm >/dev/null 2>&1; then
				die "プラグインを削除するには pnpm が必要です"
			fi

			log "profile ${profile_name}: 互換性のないプラグイン ${package_name} を削除"
			if ! DSH_HOME="${dsh_home}" dsh plugin --profile "${profile_name}" remove "${package_name}"; then
				die "プラグインの削除に失敗しました: ${profile_name}/${package_name}"
			fi
			printf '%s\n' "${package_name}" >> "${removed_file}"

		done < "${incompatible_file}"

		# 削除したプラグインを参照する patch 項目の除去
		if [ -s "${removed_file}" ]; then
			cleanup_patch_entries "${profile_dir}" "${removed_file}"
		fi

		# 構成ダンプで検出される実行時非互換プラグインの除去
		list_third_party_plugins "${profile_dir}" > "${incompatible_file}"

		if [ -s "${incompatible_file}" ]; then

			DSH_HOME="${dsh_home}" dsh --profile "${profile_name}" --dump-config \
				>/dev/null 2>"${dump_err_file}" || true

			: > "${work_dir}/${profile_name}.runtime-incompatible"
			while IFS= read -r package_name; do

				[ -n "${package_name}" ] || continue
				if grep -Fq -e "${package_name}" "${dump_err_file}"; then
					printf '%s\n' "${package_name}" >> "${work_dir}/${profile_name}.runtime-incompatible"
				fi

			done < "${incompatible_file}"

			if [ -s "${work_dir}/${profile_name}.runtime-incompatible" ]; then
				while IFS= read -r package_name; do

					[ -n "${package_name}" ] || continue
					if ! command -v pnpm >/dev/null 2>&1; then
						die "プラグインを削除するには pnpm が必要です"
					fi

					log "profile ${profile_name}: 実行時互換性のないプラグイン ${package_name} を削除"
					if ! DSH_HOME="${dsh_home}" dsh plugin --profile "${profile_name}" remove "${package_name}"; then
						die "プラグインの削除に失敗しました: ${profile_name}/${package_name}"
					fi
					printf '%s\n' "${package_name}" >> "${removed_file}"

				done < "${work_dir}/${profile_name}.runtime-incompatible"

				cleanup_patch_entries "${profile_dir}" "${removed_file}"
			fi
		fi

		# プロファイル設定の古い残骸の整理
		profile_changed=0
		if [ -s "${removed_file}" ]; then
			profile_changed=1
		fi

		cleanup_result=$(node - "${profile_dir}" <<'NODE'
const fs = require('node:fs')
const path = require('node:path')

const [profileDir] = process.argv.slice(2)
const manifest = JSON.parse(fs.readFileSync(path.join(profileDir, 'package.json'), 'utf8'))
const dependencies = new Set(Object.keys(manifest.dependencies ?? {}))
const messages = []

const packageNameOf = spec => {
	const cleaned = spec.trim().replace(/^['"]|['"]$/g, '')
	if (cleaned.startsWith('@')) {
		const slash = cleaned.indexOf('/')
		if (slash === -1) return cleaned
		const at = cleaned.indexOf('@', slash)
		return at === -1 ? cleaned : cleaned.slice(0, at)
	}
	const at = cleaned.indexOf('@')
	return at === -1 ? cleaned : cleaned.slice(0, at)
}

const writePreservingMode = (file, content) => {
	const tmpFile = `${file}.tmp-${process.pid}`
	const mode = fs.statSync(file).mode
	fs.writeFileSync(tmpFile, content)
	fs.chmodSync(tmpFile, mode)
	fs.renameSync(tmpFile, file)
}

// compatibility.json の不要なバージョン例外の除去
const compatibilityPath = path.join(profileDir, 'compatibility.json')
if (fs.existsSync(compatibilityPath)) {
	const raw = fs.readFileSync(compatibilityPath, 'utf8')
	let compatibility = null
	try {
		compatibility = JSON.parse(raw)
	} catch (error) {
		console.error(`compatibility.json を解析できないため変更しません: ${String(error)}`)
	}

	if (compatibility !== null && typeof compatibility === 'object' && !Array.isArray(compatibility)) {
		let changed = false
		for (const key of Object.keys(compatibility)) {
			const separator = key.lastIndexOf('@')
			const packageName = separator > 0 ? key.slice(0, separator) : key
			const packageVersion = separator > 0 ? key.slice(separator + 1) : ''
			let installedVersion = null
			const pluginManifestPath = path.join(profileDir, 'node_modules', packageName, 'package.json')
			if (fs.existsSync(pluginManifestPath)) {
				try {
					installedVersion = JSON.parse(fs.readFileSync(pluginManifestPath, 'utf8')).version
				} catch {
					installedVersion = null
				}
			}
			if (!dependencies.has(packageName) || installedVersion !== packageVersion) {
				delete compatibility[key]
				changed = true
			}
		}

		if (changed) {
			if (Object.keys(compatibility).length === 0) {
				fs.unlinkSync(compatibilityPath)
				messages.push('compatibility.json を削除')
			} else {
				writePreservingMode(compatibilityPath, `${JSON.stringify(compatibility, null, 2)}\n`)
				messages.push('compatibility.json を更新')
			}
		}
	}
}

// pnpm-workspace.yaml の不要な minimumReleaseAgeExclude の除去
const workspacePath = path.join(profileDir, 'pnpm-workspace.yaml')
if (fs.existsSync(workspacePath)) {
	const raw = fs.readFileSync(workspacePath, 'utf8')
	const eol = raw.includes('\r\n') ? '\r\n' : '\n'
	const hadTrailingNewline = raw.endsWith('\n')
	const lines = raw.split(/\r?\n/)
	if (hadTrailingNewline) lines.pop()

	const outputLines = []
	let changed = false
	for (let index = 0; index < lines.length; index += 1) {
		const line = lines[index]
		if (!/^minimumReleaseAgeExclude:[ \t]*(?:#.*)?$/.test(line)) {
			outputLines.push(line)
			continue
		}

		const items = []
		let itemIndex = index + 1
		while (itemIndex < lines.length && /^[ \t]+-[ \t]+/.test(lines[itemIndex])) {
			items.push(lines[itemIndex])
			itemIndex += 1
		}

		const kept = items.filter(item => {
			const value = item.replace(/^[ \t]+-[ \t]+/, '')
			const spec = value.replace(/[ \t]+#.*$/, '')
			return dependencies.has(packageNameOf(spec))
		})

		if (kept.length === items.length) {
			outputLines.push(line, ...items)
		} else {
			changed = true
			if (kept.length > 0) outputLines.push(line, ...kept)
		}
		index = itemIndex - 1
	}

	if (changed) {
		writePreservingMode(
			workspacePath,
			outputLines.join(eol) + (hadTrailingNewline ? eol : ''),
		)
		messages.push('pnpm-workspace.yaml を更新')
	}
}

if (messages.length > 0) console.log(messages.join(', '))
NODE
		)

		if [ -n "${cleanup_result}" ]; then
			profile_changed=1
			log "profile ${profile_name}: ${cleanup_result}"
		fi

		# 空ディレクトリの除去と pnpm 状態の更新
		if [ -d "${profile_dir}/node_modules" ]; then
			find "${profile_dir}/node_modules" -mindepth 1 -depth -type d -empty \
				-exec rmdir {} \; 2>/dev/null || true
		fi
		if [ "${profile_changed}" -eq 1 ] && command -v pnpm >/dev/null 2>&1; then
			if ! (
				cd "${profile_dir}" &&
					pnpm install --reporter=append-only
			); then
				log "profile ${profile_name}: pnpm install に失敗しました"
			fi
		fi

	done

fi
# ====== プロファイルごとのプラグイン整理ここまで ======

# ====== 最終確認 ======
if [ -d "${profiles_dir}" ]; then
	for profile_dir in "${profiles_dir}"/*; do

		[ -d "${profile_dir}" ] || continue
		[ -f "${profile_dir}/package.json" ] || continue

		profile_name=$(basename "${profile_dir}")
		final_err="${work_dir}/${profile_name}.final.err"
		if ! DSH_HOME="${dsh_home}" dsh --profile "${profile_name}" --dump-config \
			>/dev/null 2>"${final_err}"; then
			cat "${final_err}" >&2
			die "profile ${profile_name} の構成確認に失敗しました"
		fi
		if [ -s "${final_err}" ]; then
			log "profile ${profile_name} の構成確認で警告があります"
			cat "${final_err}" >&2
		fi

	done
fi

log "完了: dsh ${runtime_version}"
# ====== 最終確認ここまで ======
