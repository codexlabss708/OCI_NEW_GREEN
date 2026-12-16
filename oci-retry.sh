#!/usr/bin/env bash
# One launch attempt per run. FastCron schedules the GitHub workflow.
set -u
NAME="${VM_NAME:-my-server}"
SHAPE="VM.Standard.A1.Flex"
OCPUS=2
MEMORY_GB=12
SUBNET_NAME="${SUBNET_NAME:-}"
SSH_PUBKEY="$HOME/.ssh/vm-key.pub"
export PATH="$HOME/bin:$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin:$PATH"
export SUPPRESS_LABEL_WARNING=True
STATE="$HOME/.oci-retry"; CACHE="$STATE/ids.env"; DONE="$STATE/done"
mkdir -p "$STATE"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*"; }
notify() {
  if [[ -z "${TELEGRAM_BOT_TOKEN:-}" || -z "${TELEGRAM_CHAT_ID:-}" ]]; then log 'Telegram configuration missing'; return 0; fi
  if ! curl --silent --fail --max-time 20 --output /dev/null \
    --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" --data-urlencode "text=$1" \
    "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage"; then log 'Telegram delivery failed'; fi
  return 0
}
fail() { log "$1"; notify "OCI retry error: $1 ($NAME)"; exit 1; }
[[ -f "$DONE" ]] && exit 0
exec 9>"$STATE/lock"; flock -n 9 || exit 0
command -v oci >/dev/null || fail 'OCI CLI not found'
[[ -s "$SSH_PUBKEY" ]] || fail 'SSH public key missing'
COMP=$(sed -n 's/^[[:space:]]*tenancy[[:space:]]*=[[:space:]]*//p' "$HOME/.oci/config" | head -n1 | tr -d '[:space:]')
[[ -n "$COMP" ]] || fail 'No tenancy in OCI config'
if [[ ! -s "$CACHE" ]]; then
  AD=$(oci iam availability-domain list --compartment-id "$COMP" --query 'data[0].name' --raw-output) || fail 'Availability domain lookup failed'
  if [[ -n "$SUBNET_NAME" ]]; then
    SUBNET=$(oci network subnet list --compartment-id "$COMP" --display-name "$SUBNET_NAME" --query 'data[0].id' --raw-output) || fail 'Subnet lookup failed'
  else
    SUBNET=$(oci network subnet list --compartment-id "$COMP" --query 'data[0].id' --raw-output) || fail 'Subnet lookup failed'
  fi
  IMAGE=$(oci compute image list --compartment-id "$COMP" --operating-system 'Canonical Ubuntu' --operating-system-version '22.04' --shape "$SHAPE" --sort-by TIMECREATED --sort-order DESC --query 'data[0].id' --raw-output) || fail 'Image lookup failed'
  for value in "$AD" "$SUBNET" "$IMAGE"; do [[ -n "$value" && "$value" != null && "$value" != None ]] || fail 'Required OCI resource not found'; done
  printf 'AD=%q\nSUBNET=%q\nIMAGE=%q\n' "$AD" "$SUBNET" "$IMAGE" > "$CACHE"
  log 'Cached AD / subnet / image'
fi
# Cache contains only the three resource identifiers generated above.
source "$CACHE"
Q="length(data[?\"lifecycle-state\" != 'TERMINATED' && \"lifecycle-state\" != 'TERMINATING'])"
N=$(oci compute instance list --compartment-id "$COMP" --display-name "$NAME" --all --query "$Q" --raw-output 2>/dev/null) || fail 'Duplicate check failed; launch skipped'
[[ "$N" =~ ^[0-9]+$ ]] || fail 'Duplicate check returned invalid result; launch skipped'
if [[ "$N" -gt 0 ]]; then
  log "'$NAME' already exists. Done."; touch "$DONE"
  notify "OCI: $NAME already exists. Retry stopped. Disable the FastCron job."
  exit 0
fi
OUT=$(oci compute instance launch --no-retry \
  --compartment-id "$COMP" --availability-domain "$AD" --display-name "$NAME" \
  --shape "$SHAPE" --shape-config "{\"ocpus\": $OCPUS, \"memoryInGBs\": $MEMORY_GB}" \
  --image-id "$IMAGE" --subnet-id "$SUBNET" --assign-public-ip true \
  --ssh-authorized-keys-file "$SSH_PUBKEY" 2>&1)
RC=$?
if [[ $RC -eq 0 ]]; then
  log "SUCCESS - '$NAME' is being created. Check Compute > Instances."; touch "$DONE"
  notify "✅ OCI launch accepted: $NAME | $SHAPE | 2 OCPU | 12 GB | Ubuntu 22.04. Check OCI Console for RUNNING status. Disable the FastCron job."
elif grep -qiE 'out of (host )?capacity' <<< "$OUT"; then
  log 'Out of capacity. Next FastCron trigger will retry.'
elif grep -qiE 'TooManyRequests|"status"[[:space:]]*:[[:space:]]*429' <<< "$OUT"; then
  log 'Throttled by Oracle. Pausing 5 min.'
  notify 'OCI rate limited (429). Pausing 5 minutes.'
  sleep 300
elif grep -qi 'LimitExceeded' <<< "$OUT"; then
  log 'Limit exceeded. Stopping.'; touch "$DONE"
  notify 'OCI LimitExceeded. Retry stopped. Check OCI limits and disable the FastCron job.'
else
  log 'Unexpected OCI error. See Actions log.'; printf '%s\n' "$OUT" | head -n 30
  notify "OCI unexpected error for $NAME. Check GitHub Actions log."
  exit 1
fi
