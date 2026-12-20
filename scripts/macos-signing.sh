# Sourced by the native packaging scripts. Only an explicit team opts in to
# uploading the app to Apple via the account configured in Xcode.
check_signing_options() {
  if [[ -n "${STAR_RAFT_NOTARY_PROFILE+x}" && -z "${STAR_RAFT_NOTARY_PROFILE:-}" ]]; then
    echo "STAR_RAFT_NOTARY_PROFILE 不能为空，请指定公证配置或取消设置该变量" >&2
    return 2
  fi
  if [[ -n "${STAR_RAFT_NOTARY_KEYCHAIN+x}" && -z "${STAR_RAFT_NOTARY_KEYCHAIN:-}" ]]; then
    echo "STAR_RAFT_NOTARY_KEYCHAIN 不能为空，使用默认钥匙串请取消设置该变量" >&2
    return 2
  fi
  if [[ -n "${STAR_RAFT_SIGN_IDENTITY+x}" && ( -z "${STAR_RAFT_SIGN_IDENTITY:-}" || "${STAR_RAFT_SIGN_IDENTITY:-}" == - ) ]]; then
    echo "请提供有效的 Developer ID Application 身份，临时构建请取消设置 STAR_RAFT_SIGN_IDENTITY" >&2
    return 2
  fi
  if [[ -n "${STAR_RAFT_XCODE_TEAM_ID+x}" ]]; then
    [[ "$STAR_RAFT_XCODE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || {
      echo "STAR_RAFT_XCODE_TEAM_ID 必须是 10 位苹果开发团队 ID" >&2
      return 2
    }
    if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}${STAR_RAFT_NOTARY_PROFILE:-}${STAR_RAFT_NOTARY_KEYCHAIN:-}" ]]; then
      echo "Xcode 自动签名不能与本地签名身份或公证配置混用" >&2
      return 2
    fi
  fi
  if [[ -n "${STAR_RAFT_NOTARY_KEYCHAIN:-}" && -z "${STAR_RAFT_NOTARY_PROFILE:-}" ]]; then
    echo "指定公证钥匙串时还需要 STAR_RAFT_NOTARY_PROFILE" >&2
    return 2
  fi
  if [[ -n "${STAR_RAFT_NOTARY_PROFILE:-}" && -z "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
    echo "使用公证配置时还需要 STAR_RAFT_SIGN_IDENTITY" >&2
    return 2
  fi
}

sign_macos_code() {
  if [[ -n "${STAR_RAFT_SIGN_IDENTITY:-}" ]]; then
    codesign --force --sign "$STAR_RAFT_SIGN_IDENTITY" --options runtime --timestamp "$1"
  elif [[ -n "${STAR_RAFT_XCODE_TEAM_ID:-}" ]]; then
    codesign --force --sign - --options runtime "$1"
  else
    codesign --force --sign - "$1"
  fi
}

# Check Apple's Developer ID intermediate and application certificate extensions.
# A valid ad hoc, Apple Development or App Store signature must fail this check.
verify_developer_id() {
  local requirement='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists'
  local team=$1
  shift
  if [[ -n "$team" ]]; then
    [[ "$team" =~ ^[A-Z0-9]{10}$ ]] || return 1
    requirement+=" and certificate leaf[subject.OU] = \"$team\""
  fi
  codesign --verify --strict -R="$requirement" "$@"
}

verify_release_app() {
  local app=$1 team details code
  local python="$app/Contents/Helpers/ResponseDecryptPython.app"
  local helper="$app/Contents/Helpers/mitmproxy.app"
  local engine="$helper/Contents/MacOS/mitmdump"
  local -a programs=("$app" "$app/Contents/MacOS/star-raft-js" "$python")
  codesign --verify --deep --strict "$app" || return 1
  team=${STAR_RAFT_XCODE_TEAM_ID:-$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=//p')}
  [[ -n "$team" ]] || return 1
  verify_developer_id "$team" "${programs[@]}" || return 1
  # Keychain builds keep the official mitmproxy distribution and its original team.
  verify_developer_id "${STAR_RAFT_XCODE_TEAM_ID:-}" "$helper" "$engine" || return 1
  for code in "${programs[@]}" "$engine"; do
    details=$(codesign -dvv "$code" 2>&1)
    if [[ "$details" != *"Timestamp="* || "$details" != *"Runtime Version="* ]]; then
      echo "缺少安全时间戳或强化运行时 $code" >&2
      return 1
    fi
  done
}
