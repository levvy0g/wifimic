# Sourced by the build scripts. Picks the signing identity and defines airmic_codesign <path>...
#   AIRMIC_SIGN_ID set -> that identity (Developer ID), hardened runtime + timestamp
#   else, if packaging/make-signing-identity.sh has run on this Mac -> the fixed self-signed identity
#   else               -> ad-hoc ("-")
_AIRMIC_BUILD="$HOME/Library/Application Support/AirMic-Build"
_AIRMIC_KC=""
if [[ -n "${AIRMIC_SIGN_ID:-}" ]]; then
  SIGN="$AIRMIC_SIGN_ID"
  SIGN_OPTS=(--force --sign "$SIGN" --options runtime --timestamp)
elif [[ -f "$_AIRMIC_BUILD/identity" ]]; then
  SIGN=$(cat "$_AIRMIC_BUILD/identity")
  _AIRMIC_KC="$_AIRMIC_BUILD/signing.keychain-db"
  security unlock-keychain -p "$(cat "$_AIRMIC_BUILD/keychain-password")" "$_AIRMIC_KC"
  SIGN_OPTS=(--force --sign "$SIGN")
else
  SIGN="-"
  SIGN_OPTS=(--force --sign -)
fi

# codesign only finds the self-signed identity when its keychain is in the user's search list:
# add it for the duration of the call, then put the list back exactly as it was.
airmic_codesign() {
  if [[ -z "$_AIRMIC_KC" ]]; then codesign "${SIGN_OPTS[@]}" "$@"; return; fi
  local orig=() line rc=0
  while IFS= read -r line; do line="${line#"${line%%[![:space:]]*}"}"; orig+=("${line//\"/}"); done \
    < <(security list-keychains -d user)
  security list-keychains -d user -s "${orig[@]}" "$_AIRMIC_KC"
  codesign "${SIGN_OPTS[@]}" "$@" || rc=$?
  security list-keychains -d user -s "${orig[@]}"
  return $rc
}
