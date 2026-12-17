#!/bin/bash
# spejder-report.sh - HTTP inventory reporter for the Spejder provisioning runtime
#
# Operator-triggered, run from the scout's console when a technician is ready to
# onboard the box. POSTs each /root/inventory/<MAC>.json to the spejder-server
# ingest applet running on the Ansible node. Replaces the former SMB uploader.
#
# No credentials: this is a plain HTTP POST on the internal onboarding network.
# The scout's resolver is Cloudflare/Quad9 (see 20-wired.network), so internal
# names do not resolve here - the operator enters the applet's IP directly.
#
# Version history:
# 0.1.0 - Initial version. Replaces smbupload.sh / the CIFS DeployTools path.
# 0.1.1 - Disable curl Expect: 100-continue to avoid a round-trip stall
set -euo pipefail

# Solarized dark palette - chosen for deuteranopes (red/green colourblind)
CY="\e[38;5;37m"   # Cyan       - information
GR="\e[38;5;64m"   # Green      - success / ok
YL="\e[38;5;136m"  # Yellow     - warning
OR="\e[38;5;166m"  # Orange     - non-fatal error
RD="\e[38;5;160m"  # Red        - error / fatal
RS="\e[0m"         # Reset

info()    { echo -e "${CY}[INFO]${RS}    $*"; }
ok()      { echo -e "${GR}[OK]${RS}      $*"; }
warn()    { echo -e "${YL}[WARN]${RS}    $*"; }
nonfatal(){ echo -e "${OR}[NOTICE]${RS}  $*"; }
err()     { echo -e "${RD}[ERROR]${RS}   $*" >&2; }

OUTDIR="/root/inventory"
PORT="8080"

##############################################################################
# Wait for hwcollect inventory to exist
##############################################################################
info "Checking for inventory data..."

MAX_WAIT=300
WAITED=0
JSON_COUNT=0

while [ ${WAITED} -lt ${MAX_WAIT} ]; do
  JSON_COUNT="$(find "${OUTDIR}" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l)"
  if [ "${JSON_COUNT}" -gt 0 ]; then
    ok "Found ${JSON_COUNT} inventory file(s) in ${OUTDIR}"
    break
  fi
  warn "No inventory files found yet - waiting for hwcollect to complete..."
  sleep 5
  WAITED=$((WAITED + 5))
done

if [ "${JSON_COUNT}" -eq 0 ]; then
  err "No inventory files found in ${OUTDIR} after ${MAX_WAIT}s"
  err "Run hwcollect.sh first - aborting report"
  exit 1
fi

echo
info "Inventory files to report:"
for f in "${OUTDIR}"/*.json; do
  echo -e "  ${CY}→${RS} $(basename "${f}")"
done
echo

##############################################################################
# Context: show this scout's own address and subnet to help the operator
##############################################################################
PRIMARY_IF="$(ip route 2>/dev/null | awk '/default/ {print $5}' | head -n1)"
[ -z "${PRIMARY_IF}" ] && PRIMARY_IF="eth0"

IPADDR="$(ip -4 addr show "${PRIMARY_IF}" 2>/dev/null \
  | awk '/inet / {print $2}' \
  | cut -d/ -f1 \
  | head -n1)"

if [ -n "${IPADDR}" ]; then
  SUBNET="$(echo "${IPADDR}" | awk -F. '{print $1"."$2"."$3}')"
  info "This scout: ${IPADDR} on ${PRIMARY_IF}  (subnet ${SUBNET}.0/24)"
fi
echo

##############################################################################
# Prompt for the spejder-server applet address - always interactive
##############################################################################
echo -e "${YL}=================================================${RS}"
echo -e "${YL}  SPEJDER-SERVER TARGET${RS}"
echo -e "${YL}=================================================${RS}"
echo

read -rp "$(echo -e "${CY}Applet host/IP${RS} (the Ansible node): ")" SERVER
if [ -z "${SERVER}" ]; then
  err "No applet address given - aborting"
  exit 1
fi

read -rp "$(echo -e "${CY}Port${RS} [${PORT}]: ")" PORT_IN
[ -n "${PORT_IN}" ] && PORT="${PORT_IN}"

BASE="http://${SERVER}:${PORT}"

##############################################################################
# Probe reachability before posting
##############################################################################
info "Testing ${BASE}/health ..."
if ! curl -fsS --max-time 10 "${BASE}/health" >/dev/null 2>&1; then
  err "Could not reach ${BASE} - check the address, port, and that"
  err "'spejder-server serve' is running on the Ansible node"
  exit 1
fi
ok "Applet reachable"
echo

##############################################################################
# POST each inventory file
##############################################################################
UPLOADED=0
FAILED=0

for f in "${OUTDIR}"/*.json; do
  FNAME="$(basename "${f}")"
  info "Reporting ${FNAME}..."
  HTTP_CODE="$(curl -sS -o /tmp/spejder-report.resp -w '%{http_code}' \
    --max-time 30 \
    -X POST \
    -H "Content-Type: application/json" \
    -H "Expect:" \
    --data-binary "@${f}" \
    "${BASE}/inventory" 2>/dev/null || echo "000")"
  if [ "${HTTP_CODE}" = "200" ]; then
    ok "Reported ${FNAME} - $(cat /tmp/spejder-report.resp 2>/dev/null)"
    UPLOADED=$((UPLOADED + 1))
  else
    nonfatal "Failed ${FNAME} (HTTP ${HTTP_CODE}) - $(cat /tmp/spejder-report.resp 2>/dev/null)"
    FAILED=$((FAILED + 1))
  fi
done
rm -f /tmp/spejder-report.resp

echo
if [ ${FAILED} -eq 0 ]; then
  ok "Report complete - ${UPLOADED} file(s) delivered to ${BASE}"
else
  warn "Report finished - ${UPLOADED} succeeded, ${FAILED} failed"
fi
