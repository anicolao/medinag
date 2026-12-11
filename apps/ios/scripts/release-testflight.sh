#!/usr/bin/env bash
set -euo pipefail
set +x

script_directory="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repository_root="$(cd "$script_directory/../../.." && pwd)"
developer_directory="${MEDINAG_XCODE_DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
apple_configuration="${MEDINAG_APPLE_CONFIG:-$HOME/.config/hunger/testflight.env}"
firebase_configuration="${MEDINAG_FIREBASE_PLIST:-$repository_root/apps/ios/MediNag/Resources/GoogleService-Info.plist}"
bundle_identifier="org.boardgamescafe.medinag"
app_name="MediNag"
app_sku="medinag-ios"
testflight_group="${MEDINAG_TESTFLIGHT_GROUP:-Internal}"
marketing_version="${MEDINAG_MARKETING_VERSION:-0.1.0}"
alarm_prototype="${MEDINAG_ALARM_PROTOTYPE:-0}"
alarm_patient="${MEDINAG_ALARM_PATIENT:-0}"
alarm_baseline="${MEDINAG_ALARM_BASELINE:-0}"
alarm_reliability="${MEDINAG_ALARM_RELIABILITY:-0}"
presentation_widget="${MEDINAG_PRESENTATION_WIDGET:-0}"
notification_patient="${MEDINAG_NOTIFICATION_PATIENT:-0}"
critical_notifications="${MEDINAG_CRITICAL_NOTIFICATIONS:-0}"
phone_only=0
release_scheme="MediNag"
release_operation="${1:-release}"
case "$release_operation" in
  release|--preflight|--archive-only|--publish-archive) ;;
  *) printf 'Use --preflight, --archive-only, --publish-archive, or no argument.\n' >&2; exit 1 ;;
esac
if [[ "$alarm_reliability" == "1" && "$alarm_baseline" == "0" && "$alarm_patient" == "0" && "$alarm_prototype" == "0" ]]; then
  release_scheme="MediNagAlarmReliability"
  phone_only=1
elif [[ "$alarm_reliability" != "0" ]]; then
  printf 'Select only MEDINAG_ALARM_RELIABILITY=1 for the schedule reliability trial.\n' >&2
  exit 1
elif [[ "$alarm_baseline" == "1" && "$alarm_patient" == "0" && "$alarm_prototype" == "0" ]]; then
  release_scheme="MediNagAlarmBaseline"
  phone_only=1
elif [[ "$alarm_baseline" != "0" ]]; then
  fail_baseline='Select only the baseline variant (MEDINAG_ALARM_BASELINE=1).'
  printf '%s\n' "$fail_baseline" >&2
  exit 1
elif [[ "$alarm_patient" == "1" && "$alarm_prototype" == "0" ]]; then
  release_scheme="MediNagAlarmPatient"
  phone_only=1
elif [[ "$alarm_prototype" == "1" && "$alarm_patient" == "0" ]]; then
  release_scheme="MediNagAlarmPrototype"
  phone_only=1
elif [[ "$alarm_prototype" != "0" || "$alarm_patient" != "0" ]]; then
  printf 'Select exactly one valid AlarmKit variant (0 or 1).\n' >&2
  exit 1
fi

if [[ "$notification_patient" == "1" && "$release_scheme" == "MediNag" ]]; then
  release_scheme="MediNagNotificationPatient"
  phone_only=1
elif [[ "$notification_patient" != "0" ]]; then
  printf 'The notification executable cannot be combined with AlarmKit variants.\n' >&2
  exit 1
fi
if [[ "$critical_notifications" == "1" && "$release_scheme" == "MediNagNotificationPatient" ]]; then
  release_scheme="MediNagCriticalPatient"
elif [[ "$critical_notifications" != "0" ]]; then
  printf 'Critical Alerts requires the notification executable and Apple-approved signing.\n' >&2
  exit 1
fi

if [[ "$presentation_widget" == "1" && "$release_scheme" == "MediNagAlarmReliability" ]]; then
  release_scheme="MediNagAlarmPresentation"
elif [[ "$presentation_widget" != "0" ]]; then
  printf 'MEDINAG_PRESENTATION_WIDGET=1 requires the reliability trial alone.\n' >&2
  exit 1
fi

fail() {
  printf 'Error: %s\n' "$1" >&2
  exit 1
}

if [[ "${MEDINAG_DAILY_TRIAL:-0}" == "1" ]]; then
  [[ "$release_scheme" == "MediNag" ]] || fail 'Select the daily trial alone.'
  release_scheme=MediNagDailyTrial
  phone_only=1
fi

if [[ ! -x "$developer_directory/usr/bin/xcodebuild" ]]; then
  fail "Xcode was not found at $developer_directory"
fi
export DEVELOPER_DIR="$developer_directory"

for command_name in curl jq node openssl plutil security; do
  command -v "$command_name" >/dev/null 2>&1 || fail "$command_name is required"
done

[[ -f "$apple_configuration" ]] || fail "Apple handoff is missing: $apple_configuration"
# shellcheck disable=SC1090
source "$apple_configuration"

apple_team_identifier="${MEDINAG_APPLE_TEAM_ID:-${HUNGER_APPLE_TEAM_ID:-}}"
asc_key_path="${MEDINAG_ASC_KEY_PATH:-${HUNGER_ASC_KEY_PATH:-}}"
asc_key_identifier="${MEDINAG_ASC_KEY_ID:-${HUNGER_ASC_KEY_ID:-}}"
asc_issuer_identifier="${MEDINAG_ASC_ISSUER_ID:-${HUNGER_ASC_ISSUER_ID:-}}"
tester_email="${MEDINAG_TESTFLIGHT_TESTER_EMAIL:-${HUNGER_TESTFLIGHT_TESTER_EMAIL:-}}"

[[ "$apple_team_identifier" =~ ^[A-Z0-9]{10}$ ]] || fail "Apple Team ID is missing or invalid"
[[ "$asc_key_identifier" =~ ^[A-Z0-9]{10}$ ]] || fail "App Store Connect key ID is missing or invalid"
[[ "$asc_issuer_identifier" =~ ^[0-9A-Fa-f-]{36}$ ]] || fail "App Store Connect issuer ID is missing or invalid"
[[ -f "$asc_key_path" ]] || fail "App Store Connect private key is missing"
[[ "$tester_email" == *@*.* ]] || fail "The internal tester email is missing or invalid"
openssl pkey -in "$asc_key_path" -noout >/dev/null 2>&1 || fail "The App Store Connect key is not parseable"
login_keychain="$HOME/Library/Keychains/login.keychain-db"
if [[ -f "$login_keychain" ]] && ! security show-keychain-info "$login_keychain" >/dev/null 2>&1; then
  fail "The login keychain is locked; unlock it privately with: security unlock-keychain $login_keychain"
fi

if [[ "$alarm_prototype" != "1" && "$alarm_baseline" != "1" ]]; then
  [[ -f "$firebase_configuration" ]] || fail "Production GoogleService-Info.plist is missing"
  plutil -lint "$firebase_configuration" >/dev/null
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :PROJECT_ID' "$firebase_configuration")" == "medinag" ]] \
    || fail "The Firebase plist is not for the medinag project"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :BUNDLE_ID' "$firebase_configuration")" == "$bundle_identifier" ]] \
    || fail "The Firebase plist does not match $bundle_identifier"
fi

asc_token() {
  node -e '
    const fs = require("fs");
    const crypto = require("crypto");
    const [path, issuer, keyID] = process.argv.slice(1);
    const encode = value => Buffer.from(JSON.stringify(value)).toString("base64url");
    const now = Math.floor(Date.now() / 1000);
    const input = encode({ alg: "ES256", kid: keyID, typ: "JWT" }) + "." +
      encode({ iss: issuer, iat: now - 5, exp: now + 600, aud: "appstoreconnect-v1" });
    const signature = crypto.sign("sha256", Buffer.from(input), {
      key: crypto.createPrivateKey(fs.readFileSync(path)),
      dsaEncoding: "ieee-p1363"
    }).toString("base64url");
    process.stdout.write(input + "." + signature);
  ' "$asc_key_path" "$asc_issuer_identifier" "$asc_key_identifier"
}

asc_request() {
  local method="$1"
  local path="$2"
  local body="${3:-}"
  local token
  token="$(asc_token)"
  if [[ "$method" == "GET" ]]; then
    curl --fail-with-body --silent --show-error --retry 3 --retry-all-errors \
      -H "Authorization: Bearer $token" \
      -H 'Accept: application/json' \
      "https://api.appstoreconnect.apple.com$path"
  else
    curl --fail-with-body --silent --show-error -X "$method" \
      -H "Authorization: Bearer $token" \
      -H 'Accept: application/json' \
      -H 'Content-Type: application/json' \
      --data "$body" \
      "https://api.appstoreconnect.apple.com$path"
  fi
}

url_encode() {
  jq -rn --arg value "$1" '$value | @uri'
}

encoded_bundle_identifier="$(url_encode "$bundle_identifier")"
bundle_response="$(asc_request GET "/v1/bundleIds?filter%5Bidentifier%5D=$encoded_bundle_identifier&limit=200")"
[[ "$(jq --arg id "$bundle_identifier" '[.data[] | select(.attributes.identifier == $id)] | length' <<< "$bundle_response")" == "1" ]] \
  || fail "Register $bundle_identifier in Apple Developer before releasing"

app_response="$(asc_request GET "/v1/apps?filter%5BbundleId%5D=$encoded_bundle_identifier&limit=1")"
if [[ "$(jq '.data | length' <<< "$app_response")" != "1" ]]; then
  printf '%s\n' \
    "The App Store Connect app record is the one required manual step." \
    "Create an iOS app at https://appstoreconnect.apple.com/apps using:" \
    "  Name: $app_name" \
    "  Bundle ID: $bundle_identifier" \
    "  SKU: $app_sku" \
    "  Primary language: English (Canada)" >&2
  exit 2
fi
app_id="$(jq -r '.data[0].id' <<< "$app_response")"

if [[ "${1:-}" == "--preflight" ]]; then
  echo "TestFlight preflight passed for $release_scheme: signing configuration and Apple API access."
  exit 0
fi

group_response="$(asc_request GET "/v1/betaGroups?filter%5Bapp%5D=$app_id&filter%5BisInternalGroup%5D=true&limit=200")"
group_id="$(jq -r --arg name "$testflight_group" '.data[] | select(.attributes.name == $name) | .id' <<< "$group_response" | head -n 1)"
if [[ -z "$group_id" ]]; then
  group_body="$(jq -nc --arg appID "$app_id" --arg name "$testflight_group" \
    '{data:{type:"betaGroups",attributes:{name:$name,isInternalGroup:true,feedbackEnabled:true},relationships:{app:{data:{type:"apps",id:$appID}}}}}')"
  group_response="$(asc_request POST '/v1/betaGroups' "$group_body")"
  group_id="$(jq -r '.data.id' <<< "$group_response")"
  echo "Created the $testflight_group TestFlight group."
fi

builds_response="$(asc_request GET "/v1/builds?filter%5Bapp%5D=$app_id&limit=200")"
if [[ "$release_operation" == '--publish-archive' && -z "${MEDINAG_BUILD_NUMBER:-}" ]]; then
  fail 'Publishing a held archive requires its explicit MEDINAG_BUILD_NUMBER.'
fi
build_number="${MEDINAG_BUILD_NUMBER:-$(jq '([.data[].attributes.version | tonumber? // 0] | max // 0) + 1' <<< "$builds_response")}"
[[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "Could not determine a valid build number"

release_root="$repository_root/apps/ios/DerivedData/TestFlight/$build_number"
archive_path="$release_root/MediNag.xcarchive"
derived_data_path="${MEDINAG_ARCHIVE_DERIVED_DATA:-$release_root/DerivedData}"
result_bundle_path="$release_root/Archive.xcresult"
source_manifest="$release_root/archive-source.json"
if [[ "$release_operation" == '--publish-archive' ]]; then
  [[ -d "$archive_path" && -f "$source_manifest" ]] || fail 'No verified held archive/source manifest exists.'
  [[ "$(jq -r '.iosTree' "$source_manifest")" == "$(git -C "$repository_root" rev-parse HEAD:apps/ios)" ]] \
    || fail 'iOS source changed since this archive was built; build a new candidate.'
  [[ "$(jq -r '.scheme' "$source_manifest")" == "$release_scheme" ]] || fail 'The held archive uses a different app target.'
else
[[ ! -e "$archive_path" ]] || fail "Archive already exists for build $build_number: $archive_path"
git -C "$repository_root" diff --quiet HEAD -- apps/ios || fail 'Commit tracked iOS changes before archiving.'
mkdir -p "$release_root"

cd "$repository_root"
npm run ios:generate
echo "Archiving MediNag $marketing_version ($build_number)..."
xcodebuild archive \
  -project apps/ios/MediNag.xcodeproj \
  -scheme "$release_scheme" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive_path" \
  -derivedDataPath "$derived_data_path" \
  -resultBundlePath "$result_bundle_path" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$asc_key_path" \
  -authenticationKeyID "$asc_key_identifier" \
  -authenticationKeyIssuerID "$asc_issuer_identifier" \
  DEVELOPMENT_TEAM="$apple_team_identifier" \
  CODE_SIGN_STYLE=Automatic \
  CURRENT_PROJECT_VERSION="$build_number" \
  MARKETING_VERSION="$marketing_version"
jq -nc --arg commit "$(git rev-parse HEAD)" --arg tree "$(git rev-parse HEAD:apps/ios)" \
  --arg scheme "$release_scheme" '{commit:$commit,iosTree:$tree,scheme:$scheme}' > "$source_manifest"
fi

application_path="$archive_path/Products/Applications/MediNag.app"
info_plist="$application_path/Info.plist"
[[ -d "$application_path" && -f "$info_plist" ]] || fail "The archive does not contain MediNag.app"
if [[ "$alarm_prototype" != "1" && "$alarm_baseline" != "1" ]]; then
  [[ -f "$application_path/GoogleService-Info.plist" ]] || fail "The archive is missing production Firebase configuration"
fi
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$info_plist")" == "$bundle_identifier" ]] \
  || fail "The archive has the wrong bundle identifier"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")" == "$marketing_version" ]] \
  || fail "The archive has the wrong marketing version"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$info_plist")" == "$build_number" ]] \
  || fail "The archive has the wrong build number"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$info_plist")" == "false" ]] \
  || fail "The archive is missing its encryption declaration"
codesign --verify --deep --strict "$application_path"
if [[ "$phone_only" == "1" ]]; then
  [[ ! -d "$application_path/Watch" ]] || fail "The phone-only prototype unexpectedly embeds a Watch app"
  if [[ "$alarm_baseline" == "1" || "$alarm_reliability" == "1" || "$notification_patient" == "1" ]]; then
    if [[ "$presentation_widget" == "1" ]]; then
      activity_application="$application_path/PlugIns/MediNagAlarmActivity.appex"
      [[ -d "$activity_application" ]] || fail "Presentation B is missing its matching widget extension"
      [[ "$(find "$application_path/PlugIns" -maxdepth 1 -name '*.appex' | wc -l | tr -d ' ')" == "1" ]] \
        || fail "Presentation B must embed exactly one extension"
      [[ "$(/usr/libexec/PlistBuddy -c 'Print :NSSupportsLiveActivities' "$info_plist")" == "true" ]] \
        || fail "Presentation B must declare Live Activities"
      codesign --verify --deep --strict "$activity_application"
    else
      [[ ! -d "$application_path/PlugIns" ]] || fail "The baseline unexpectedly embeds an extension"
      [[ "$(/usr/libexec/PlistBuddy -c 'Print :NSSupportsLiveActivities' "$info_plist" 2>/dev/null || true)" != "true" ]] \
        || fail "Presentation A unexpectedly declares Live Activities"
    fi
    [[ ! -f "$application_path/MediNagAlarm.caf" ]] || fail "The baseline unexpectedly contains a custom sound"
    if [[ "$notification_patient" == "1" ]]; then
      entitlement_xml="$(codesign -d --entitlements :- "$application_path" 2>/dev/null)"
      has_critical="$(plutil -convert json -o - - <<< "$entitlement_xml" | jq -r '."com.apple.developer.usernotifications.critical-alerts" // false')"
      if [[ "$critical_notifications" == "1" ]]; then
        [[ "$has_critical" == "true" ]] || fail "The signed app is missing approved Critical Alerts entitlement"
      else
        [[ "$has_critical" == "false" ]] || fail "Ordinary trial unexpectedly has Critical Alerts entitlement"
      fi
    fi
    if [[ "$alarm_baseline" == "1" ]]; then
      [[ ! -f "$application_path/GoogleService-Info.plist" ]] || fail "The baseline unexpectedly contains Firebase configuration"
    fi
  else
  activity_application="$application_path/PlugIns/MediNagAlarmActivity.appex"
  [[ -d "$activity_application" ]] || fail "The prototype is missing its AlarmKit Live Activity extension"
  [[ "$(/usr/libexec/PlistBuddy -c 'Print :NSSupportsLiveActivities' "$info_plist")" == "true" ]] \
    || fail "Live Activities are not declared in the prototype"
  [[ -n "$(/usr/libexec/PlistBuddy -c 'Print :NSAlarmKitUsageDescription' "$info_plist")" ]] \
    || fail "AlarmKit authorization usage description is missing"
  if [[ "$release_scheme" != MediNagDailyTrial ]]; then
    [[ -f "$application_path/MediNagAlarm.caf" ]] || fail "The prototype alarm sound is missing"
  fi
  codesign --verify --deep --strict "$activity_application"
  fi
else
watch_application="$application_path/Watch/MediNagWatch.app"
watch_info="$watch_application/Info.plist"
[[ -f "$watch_info" ]] || fail "The archive is missing the Watch companion"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$watch_info")" == "$bundle_identifier.watchkitapp" ]] \
  || fail "The Watch companion has the wrong bundle identifier"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :WKCompanionAppBundleIdentifier' "$watch_info")" == "$bundle_identifier" ]] \
  || fail "The Watch companion is linked to a different iPhone app"
[[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$watch_info")" == "$build_number" ]] \
  || fail "The Watch and iPhone build numbers differ"
codesign --verify --deep --strict "$watch_application"
fi

if [[ "$release_operation" == '--archive-only' ]]; then
  echo "Verified and held MediNag $marketing_version ($build_number), target $release_scheme. Nothing uploaded."
  echo "After checks pass, publish using the same target flags, MEDINAG_BUILD_NUMBER=$build_number and --publish-archive."
  exit 0
fi
echo "Uploading MediNag $marketing_version ($build_number) to App Store Connect..."
xcodebuild -exportArchive \
  -archivePath "$archive_path" \
  -exportPath "$release_root/export" \
  -exportOptionsPlist apps/ios/Config/TestFlightExportOptions.plist \
  -allowProvisioningUpdates \
  -authenticationKeyPath "$asc_key_path" \
  -authenticationKeyID "$asc_key_identifier" \
  -authenticationKeyIssuerID "$asc_issuer_identifier"

build_id=""
for _ in {1..80}; do
  candidate_response="$(asc_request GET "/v1/builds?filter%5Bapp%5D=$app_id&filter%5Bversion%5D=$build_number&limit=1")"
  processing_state="$(jq -r '.data[0].attributes.processingState // empty' <<< "$candidate_response")"
  build_id="$(jq -r '.data[0].id // empty' <<< "$candidate_response")"
  if [[ "$processing_state" == "VALID" ]]; then
    break
  fi
  if [[ "$processing_state" == "FAILED" || "$processing_state" == "INVALID" ]]; then
    fail "App Store Connect rejected build $build_number during processing"
  fi
  sleep 15
done
[[ -n "$build_id" && "$processing_state" == "VALID" ]] \
  || fail "Timed out waiting for App Store Connect to process build $build_number"

group_builds="$(asc_request GET "/v1/betaGroups/$group_id/relationships/builds?limit=200")"
if ! jq -e --arg id "$build_id" 'any(.data[]; .id == $id)' <<< "$group_builds" >/dev/null; then
  build_link="$(jq -nc --arg id "$build_id" '{data:[{type:"builds",id:$id}]}')"
  asc_request POST "/v1/betaGroups/$group_id/relationships/builds" "$build_link" >/dev/null
fi

encoded_tester_email="$(url_encode "$tester_email")"
tester_response="$(asc_request GET "/v1/betaTesters?filter%5Bemail%5D=$encoded_tester_email&limit=200")"
user_response="$(asc_request GET "/v1/users?filter%5Busername%5D=$encoded_tester_email&limit=1")"
[[ "$(jq '.data | length' <<< "$user_response")" == "1" ]] \
  || fail "The configured internal tester is not an accepted App Store Connect user"

# App Store Connect can expose multiple beta-tester identities for one team
# user—one per app/group history. Try each existing identity before creating a
# MediNag-scoped one.
tester_id=""
tester_group_link="$(jq -nc --arg id "$group_id" '{data:[{type:"betaGroups",id:$id}]}')"
while IFS= read -r candidate_id; do
  candidate_groups="$(asc_request GET "/v1/betaTesters/$candidate_id/relationships/betaGroups?limit=200")"
  if jq -e --arg id "$group_id" 'any(.data[]; .id == $id)' <<< "$candidate_groups" >/dev/null; then
    tester_id="$candidate_id"
    break
  fi
  if asc_request POST "/v1/betaTesters/$candidate_id/relationships/betaGroups" \
    "$tester_group_link" >/dev/null 2>&1; then
    tester_id="$candidate_id"
    break
  fi
done < <(jq -r '.data[].id' <<< "$tester_response")

if [[ -z "$tester_id" ]]; then
  tester_body="$(jq -nc \
    --arg email "$tester_email" \
    --arg firstName "$(jq -r '.data[0].attributes.firstName // "MediNag"' <<< "$user_response")" \
    --arg lastName "$(jq -r '.data[0].attributes.lastName // "Tester"' <<< "$user_response")" \
    --arg groupID "$group_id" \
    '{data:{type:"betaTesters",attributes:{email:$email,firstName:$firstName,lastName:$lastName},relationships:{betaGroups:{data:[{type:"betaGroups",id:$groupID}]}}}}')"
  tester_response="$(asc_request POST '/v1/betaTesters' "$tester_body")"
  tester_id="$(jq -r '.data.id' <<< "$tester_response")"
fi

group_testers="$(asc_request GET "/v1/betaGroups/$group_id/betaTesters?limit=200")"
jq -e --arg id "$tester_id" 'any(.data[]; .id == $id)' <<< "$group_testers" >/dev/null \
  || fail "Apple did not confirm the configured tester in the internal group"

echo "MediNag $marketing_version ($build_number) is processed and assigned to $testflight_group."
