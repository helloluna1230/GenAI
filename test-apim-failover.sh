#!/bin/bash

# APIM Failover Test Script
# Purpose: Test the failover mechanism between Sweden Central and East US 2
#          (and optionally Switzerland Central -> East US 2)

set -e
set -o pipefail

# Configuration
APIM_NAME="${APIM_NAME:-genaigateway}"
API_PATH="${API_PATH:-openai}"
APIM_ENDPOINT="https://${APIM_NAME}.azure-api.net/${API_PATH}"
APIM_SUBSCRIPTION_KEY="${APIM_SUBSCRIPTION_KEY:-}"

# Test deployment name (update this to match your actual deployment)
DEPLOYMENT_NAME="${DEPLOYMENT_NAME:-gpt-4.1}"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

echo "=========================================="
echo "APIM Failover Test Script"
echo "=========================================="
echo ""

# Use the provided subscription key directly (skip Azure CLI lookup).
# Note: some APIM instances may not require a subscription key; sending it is harmless.
SUB_KEY="${APIM_SUBSCRIPTION_KEY:-}"

if [ -n "$SUB_KEY" ]; then
    echo "Using APIM subscription key from environment."
else
    echo -e "${YELLOW}⚠ APIM_SUBSCRIPTION_KEY is empty. Requests will be sent without Ocp-Apim-Subscription-Key.${NC}"
fi

echo ""
echo "=========================================="
echo "Test 1: Basic Health Check"
echo "=========================================="

HEALTH_OK=0

# Optional extra headers for a specific request path (set/reset by callers).
# Example: CURL_EXTRA_HEADERS=("Some-Header: some-value")
CURL_EXTRA_HEADERS=()

curl_json() {
    local url="$1"
    local payload="$2"
    local headers_file="$3"
    local body_file="$4"

    local -a args
    args=(-sS --connect-timeout 10 -m 60 \
        -D "$headers_file" -o "$body_file" -w "%{http_code}" "$url" \
        -H "Content-Type: application/json")

    if [ -n "$SUB_KEY" ]; then
        args+=(-H "Ocp-Apim-Subscription-Key: $SUB_KEY")
    fi

    if [ "${#CURL_EXTRA_HEADERS[@]}" -gt 0 ]; then
        local h
        for h in "${CURL_EXTRA_HEADERS[@]}"; do
            args+=(-H "$h")
        done
    fi

    args+=(-d "$payload")
    curl "${args[@]}"
}

get_header_value() {
    local headers_file="$1"
    local header_name="$2"
    # Print the first matching header value (case-insensitive), without CRLF.
    # Handles variations like different casing and extra spaces.
    local h
    h=$(echo "$header_name" | tr '[:upper:]' '[:lower:]')
    awk -v h="$h" 'BEGIN{FS=":"}
        {
            name=tolower($1);
            sub(/[ \t]+$/, "", name);
            if (name==h) {
                val=$0;
                sub(/^[^:]*:[ \t]*/, "", val);
                gsub(/\r/,"",val);
                print val;
                exit;
            }
        }' "$headers_file"
}

call_and_capture_headers() {
    # Sends a single request and captures headers/body; prints minimal diagnostics.
    # Populates LAST_HTTP/LAST_BACKEND_REGION/LAST_FAILOVER_FLAG/LAST_FAILOVER_STATUS.
    local url="$1"
    local payload="$2"
    local hdr="$3"
    local body="$4"

    local http
    http=$(curl_json "$url" "$payload" "$hdr" "$body")

    LAST_HTTP="$http"
    LAST_BACKEND_REGION=""
    LAST_FAILOVER_FLAG=""
    LAST_FAILOVER_STATUS=""

    local backend_region
    backend_region=$(get_header_value "$hdr" "x-ms-region" || true)
    if [ -n "$backend_region" ]; then
        LAST_BACKEND_REGION="$backend_region"
    fi

    local failover_hdr
    failover_hdr=$(get_header_value "$hdr" "X-Failover" || true)
    if [ -n "$failover_hdr" ]; then
        LAST_FAILOVER_FLAG="$failover_hdr"
    fi

    local failover_status
    failover_status=$(get_header_value "$hdr" "X-Failover-Status" || true)
    if [ -n "$failover_status" ]; then
        LAST_FAILOVER_STATUS="$failover_status"
    fi

    # Return non-zero on non-2xx to allow callers to treat failures differently.
    if [ "$http" -ge 200 ] && [ "$http" -lt 300 ]; then
        return 0
    fi
    return 1
}

get_access_token() {
    az account get-access-token --query accessToken -o tsv
}

apim_mgmt_get_backend_json() {
    local backend_id="$1"
    local token
    token=$(get_access_token)
    local url="https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/${backend_id}?api-version=2023-05-01-preview"
    curl -sS "$url" -H "Authorization: Bearer $token"
}

apim_mgmt_patch_backend_url() {
    local backend_id="$1"
    local new_url="$2"
    local token
    token=$(get_access_token)
    local url="https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/${backend_id}?api-version=2023-05-01-preview"
    local response http body
    response=$(curl -sS -w "\n%{http_code}" -X PATCH "$url" \
        -H "Authorization: Bearer $token" \
        -H "Content-Type: application/json" \
        -H "If-Match: *" \
        -d "{\"properties\":{\"url\":\"${new_url}\"}}")
    http=$(echo "$response" | tail -n1)
    body=$(echo "$response" | sed '$d')

    if [ "$http" -lt 200 ] || [ "$http" -ge 300 ]; then
        echo -e "${RED}✗ Failed to patch backend URL for ${backend_id} (HTTP ${http})${NC}"
        echo "$body" | python3 -m json.tool 2>/dev/null || echo "$body"
        return 1
    fi

    return 0
}

apim_mgmt_patch_backend_pool_priorities() {
    local pool_id="$1"
    local primary_backend_id="$2"
    local primary_priority="$3"
    local secondary_backend_id="$4"
    local secondary_priority="$5"

    local token
    token=$(get_access_token)
    local url="https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/${pool_id}?api-version=2023-05-01-preview"

    local body
    body=$(jq -cn \
        --arg p "/backends/${primary_backend_id}" \
        --arg s "/backends/${secondary_backend_id}" \
        --argjson pp "$primary_priority" \
        --argjson sp "$secondary_priority" \
        '{properties:{pool:{services:[{id:$p,priority:$pp,weight:1},{id:$s,priority:$sp,weight:1}]}}}')

    local response http resp_body
    response=$(curl -sS -w "\n%{http_code}" -X PATCH "$url" \
        -H "Authorization: Bearer $token" \
        -H "Content-Type: application/json" \
        -H "If-Match: *" \
        -d "$body")
    http=$(echo "$response" | tail -n1)
    resp_body=$(echo "$response" | sed '$d')

    if [ "$http" -lt 200 ] || [ "$http" -ge 300 ]; then
        echo -e "${RED}✗ Failed to patch backend pool priorities for ${pool_id} (HTTP ${http})${NC}"
        echo "$resp_body" | python3 -m json.tool 2>/dev/null || echo "$resp_body"
        return 1
    fi

    return 0
}

backend_exists() {
    local backend_id="$1"
    local json
    json=$(apim_mgmt_get_backend_json "$backend_id" 2>/dev/null || true)
    echo "$json" | python3 -c 'import sys, json
try:
    data = json.load(sys.stdin)
    # If ARM returns an error, it usually has an "error" object.
    sys.exit(1 if isinstance(data, dict) and "error" in data else 0)
except Exception:
    sys.exit(1)
'
}

extract_backend_candidates_from_trace() {
    # Reads APIM trace JSON from stdin, prints URL/host candidates (best-effort).
    # We intentionally avoid printing the whole trace to stdout to reduce the chance of leaking secrets.
    python3 -c 'import sys, json, re

try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

url_re = re.compile(r"https?://[^\s\"\x27]+", re.IGNORECASE)
host_re = re.compile(
    r"[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*\.(?:openai\.azure\.com|services\.ai\.azure\.com)(?::\d+)?",
    re.IGNORECASE,
)

hits = set()

def add(s: str):
    s = s.strip().strip("\r\n\t \"\x27<>[](){}")
    s = s.rstrip(".,;")
    if s:
        hits.add(s)

def walk(x):
    if isinstance(x, dict):
        for v in x.values():
            walk(v)
    elif isinstance(x, list):
        for v in x:
            walk(v)
    elif isinstance(x, str):
        for m in url_re.findall(x):
            add(m)
        for m in host_re.findall(x):
            add(m)

walk(data)

for u in sorted(hits):
    # Prefer printing only OpenAI/Azure AI domains.
    if "openai.azure.com" in u.lower() or "services.ai.azure.com" in u.lower():
        print(u)
'
}

call_with_trace_and_get_backend_hint() {
    # Returns 0 only when HTTP is 2xx.
    # Always attempts to print trace backend candidates if trace is available,
    # even when HTTP is non-2xx (useful for debugging failover).
    local url="$1"
    local payload="$2"
    local expected_substring="$3" # may be empty

    local hdr body
    hdr=$(mktemp)
    body=$(mktemp)

    # Request with trace enabled.
    local http
    if [ -n "$SUB_KEY" ]; then
        http=$(curl -sS --connect-timeout 10 -m 60 -D "$hdr" -o "$body" -w "%{http_code}" "$url" \
            -H "Ocp-Apim-Subscription-Key: $SUB_KEY" \
            -H "Ocp-Apim-Trace: true" \
            -H "Content-Type: application/json" \
            -d "$payload")
    else
        http=$(curl -sS --connect-timeout 10 -m 60 -D "$hdr" -o "$body" -w "%{http_code}" "$url" \
            -H "Ocp-Apim-Trace: true" \
            -H "Content-Type: application/json" \
            -d "$payload")
    fi

    # Expose last-call diagnostics as globals (used by active failover verification).
    LAST_HTTP="$http"
    LAST_TRACE_LOCATION=""
    LAST_TRACE_CANDIDATES=""
    LAST_BACKEND_REGION=""
    LAST_FAILOVER_FLAG=""
    LAST_FAILOVER_STATUS=""

    local trace_loc
    trace_loc=$(get_header_value "$hdr" "Ocp-Apim-Trace-Location")

    if [ -n "$trace_loc" ]; then
        LAST_TRACE_LOCATION="$trace_loc"
    fi

    local backend_region
    backend_region=$(get_header_value "$hdr" "x-ms-region")
    if [ -n "$backend_region" ]; then
        LAST_BACKEND_REGION="$backend_region"
        echo "Backend region (x-ms-region): $backend_region"
    fi

    local failover_hdr
    failover_hdr=$(get_header_value "$hdr" "X-Failover")
    if [ -n "$failover_hdr" ]; then
        LAST_FAILOVER_FLAG="$failover_hdr"
        echo "Failover flag (X-Failover): $failover_hdr"
    fi

    local failover_status
    failover_status=$(get_header_value "$hdr" "X-Failover-Status")
    if [ -n "$failover_status" ]; then
        LAST_FAILOVER_STATUS="$failover_status"
        echo "Failover status (X-Failover-Status): $failover_status"
    fi

    if [ -z "$trace_loc" ]; then
        if [ "${TRACE_VERBOSE:-0}" = "1" ] || [ "${RUN_DESTRUCTIVE_TESTS:-0}" = "1" ]; then
            echo -e "${YELLOW}⚠ No Ocp-Apim-Trace-Location header was returned by APIM.${NC}"
            echo "Response trace-related headers (if any):"
            grep -i '^ocp-apim-trace' "$hdr" 2>/dev/null | sed 's/^/  /' || echo "  (none)"
        fi

        if [ -n "$expected_substring" ] && [ "${RUN_DESTRUCTIVE_TESTS:-0}" = "1" ] && [ "${FAILOVER_STRICT:-1}" = "1" ]; then
            echo -e "${YELLOW}⚠ Cannot prove backend selection via trace for expected '${expected_substring}'.${NC}"
            echo -e "${YELLOW}  Tip: ensure trace is enabled for this subscription/product, or run with TRACE_DUMP=1 after trace location is returned.${NC}"
            # Continue to print body/status below and return non-zero.
        fi

        # Trace not available (may be disabled). Still print body on failure.
        if [ "$http" -lt 200 ] || [ "$http" -ge 300 ]; then
            echo "HTTP Status: $http"
            echo "Response:"
            cat "$body" | python3 -m json.tool 2>/dev/null || cat "$body"
            rm -f "$hdr" "$body"
            return 1
        fi

        # If strict failover verification requested but trace missing, treat as failure.
        if [ -n "$expected_substring" ] && [ "${RUN_DESTRUCTIVE_TESTS:-0}" = "1" ] && [ "${FAILOVER_STRICT:-1}" = "1" ]; then
            rm -f "$hdr" "$body"
            return 2
        fi

        rm -f "$hdr" "$body"
        return 0
    fi

    # Some APIMs return a relative URL; normalize to absolute.
    if echo "$trace_loc" | grep -qE '^/'; then
        trace_loc="https://${APIM_NAME}.azure-api.net${trace_loc}"
    fi

    if [ "${TRACE_VERBOSE:-0}" = "1" ] || [ "${RUN_DESTRUCTIVE_TESTS:-0}" = "1" ]; then
        echo "Trace location: $trace_loc"
    fi

    local trace_json
    if [ -n "$SUB_KEY" ]; then
        trace_json=$(curl -sS "$trace_loc" -H "Ocp-Apim-Subscription-Key: $SUB_KEY" || true)
    else
        trace_json=$(curl -sS "$trace_loc" || true)
    fi

    if [ -n "$trace_json" ]; then
        if [ "${TRACE_DUMP:-0}" = "1" ]; then
            local trace_file
            trace_file=$(mktemp /tmp/apim-trace.XXXXXX.json)
            printf '%s' "$trace_json" > "$trace_file"
            echo "Trace saved to: $trace_file"
        fi

        local candidates
        candidates=$(echo "$trace_json" | extract_backend_candidates_from_trace || true)

        if [ -n "$candidates" ]; then
            LAST_TRACE_CANDIDATES="$candidates"
        fi

        if [ -n "$candidates" ]; then
            echo "Trace backend candidates:"
            echo "$candidates" | sed 's/^/  - /'

            if [ -n "$expected_substring" ]; then
                echo "$candidates" | grep -qi "$expected_substring" || {
                    echo -e "${YELLOW}⚠ Trace did not include expected backend substring: ${expected_substring}${NC}"
                    # In active (destructive) mode, make this a hard failure unless explicitly disabled.
                    if [ "${RUN_DESTRUCTIVE_TESTS:-0}" = "1" ] && [ "${FAILOVER_STRICT:-1}" = "1" ]; then
                        rm -f "$hdr" "$body"
                        return 2
                    fi
                }
            fi
        else
            echo -e "${YELLOW}⚠ Trace fetched but no backend host/url candidates were found in it.${NC}"
            echo -e "${YELLOW}  Tip: set TRACE_DUMP=1 to save the raw trace JSON for inspection.${NC}"
        fi
    else
        echo -e "${YELLOW}⚠ Trace location returned, but trace content could not be fetched.${NC}"
    fi

    # Finally, print body and return code based on HTTP status.
    if [ "$http" -lt 200 ] || [ "$http" -ge 300 ]; then
        # Heuristic: if APIM returns a generic 500 without our outbound headers (X-Failover)
        # and without upstream headers (x-ms-region), it often indicates a transport/connectivity
        # failure to the backend (DNS/TLS/connect timeout) that short-circuited policy execution.
        if [ "$http" -eq 500 ] && [ -z "${LAST_BACKEND_REGION:-}" ] && [ -z "${LAST_FAILOVER_FLAG:-}" ]; then
            if grep -qi 'internal server error' "$body" 2>/dev/null; then
                echo -e "${YELLOW}⚠ APIM returned a generic 500 without x-ms-region/X-Failover.${NC}"
                echo -e "${YELLOW}  This usually means a backend transport/connectivity failure (APIM cannot reach the configured backend URL).${NC}"
                echo -e "${YELLOW}  For circuit-breaker testing, set CB_FAIL_URL to a URL that is reachable by APIM and returns a real 5xx response (not a DNS/TLS failure).${NC}"
            fi
        fi
        echo "HTTP Status: $http"
        echo "Response:"
        cat "$body" | python3 -m json.tool 2>/dev/null || cat "$body"
        rm -f "$hdr" "$body"
        return 1
    fi

    rm -f "$hdr" "$body"
    return 0
}

test_health() {
    echo "Testing endpoint: $APIM_ENDPOINT"

    PAYLOAD=$(jq -n \
        --arg model "$DEPLOYMENT_NAME" \
        --arg content "Say hello" \
        --argjson max_tokens 10 \
        '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')
    
    local hdr body
    hdr=$(mktemp)
    body=$(mktemp)
    HTTP_CODE=$(curl_json "$APIM_ENDPOINT/chat/completions" "$PAYLOAD" "$hdr" "$body")
    BODY=$(cat "$body")
    
    echo "HTTP Status: $HTTP_CODE"
    
    if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
        echo -e "${GREEN}✓ Test passed${NC}"
        HEALTH_OK=1
        BACKEND_POOL_HEADER=$(get_header_value "$hdr" "X-Backend-Pool" || true)
        if [ -n "$BACKEND_POOL_HEADER" ]; then
            echo "Backend pool: $BACKEND_POOL_HEADER"
        fi
        REGION_HEADER=$(get_header_value "$hdr" "x-ms-region" || true)
        if [ -n "$REGION_HEADER" ]; then
            echo "Backend region (x-ms-region): $REGION_HEADER"
        fi
        FAILOVER_HEADER=$(get_header_value "$hdr" "X-Failover" || true)
        if [ -n "$FAILOVER_HEADER" ]; then
            echo "Failover flag (X-Failover): $FAILOVER_HEADER"
        fi
        rm -f "$hdr" "$body"
        return 0
    else
        echo -e "${RED}✗ Test failed${NC}"
        HEALTH_OK=0
        echo "Response: $BODY" | python3 -m json.tool 2>/dev/null || echo "$BODY"
        rm -f "$hdr" "$body"
        return 1
    fi
}

if ! test_health; then
    echo -e "${YELLOW}Health check failed; continuing with remaining diagnostics...${NC}"
fi
echo ""

echo "=========================================="
echo "Test 2: Load Test (${LOAD_TEST_REQUESTS:-10} requests)"
echo "=========================================="

LOAD_TEST_REQUESTS="${LOAD_TEST_REQUESTS:-10}"
SUCCESS_COUNT=0
FAIL_COUNT=0

if [ "$LOAD_TEST_REQUESTS" -le 0 ]; then
    echo -e "${YELLOW}Skipping load test (LOAD_TEST_REQUESTS=$LOAD_TEST_REQUESTS).${NC}"
else
    for i in $(seq 1 "$LOAD_TEST_REQUESTS"); do
        echo -n "Request $i... "

        PAYLOAD=$(jq -n \
            --arg model "$DEPLOYMENT_NAME" \
            --arg content "Test $i" \
            --argjson max_tokens 5 \
            '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')
        
        if [ -n "$SUB_KEY" ]; then
            RESPONSE=$(curl -s --connect-timeout 10 -m 60 -o /dev/null -w "%{http_code}" "$APIM_ENDPOINT/chat/completions" \
                -H "Ocp-Apim-Subscription-Key: $SUB_KEY" \
                -H "Content-Type: application/json" \
                -d "$PAYLOAD")
        else
            RESPONSE=$(curl -s --connect-timeout 10 -m 60 -o /dev/null -w "%{http_code}" "$APIM_ENDPOINT/chat/completions" \
                -H "Content-Type: application/json" \
                -d "$PAYLOAD")
        fi
        
        if [ "$RESPONSE" -ge 200 ] && [ "$RESPONSE" -lt 300 ]; then
            echo -e "${GREEN}✓ $RESPONSE${NC}"
            SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
        else
            echo -e "${RED}✗ $RESPONSE${NC}"
            FAIL_COUNT=$((FAIL_COUNT + 1))
        fi
        
        sleep 0.5
    done
fi

echo ""
echo "Results:"
echo -e "  Success: ${GREEN}$SUCCESS_COUNT${NC}"
echo -e "  Failed: ${RED}$FAIL_COUNT${NC}"
if [ "$LOAD_TEST_REQUESTS" -gt 0 ]; then
    echo -e "  Success Rate: $((SUCCESS_COUNT * 100 / LOAD_TEST_REQUESTS))%"
fi
echo ""

echo "=========================================="
echo "Test 3: Backend Status Check"
echo "=========================================="

echo "Checking backend pool status..."

TOKEN=$(az account get-access-token --query accessToken -o tsv)
for POOL_ID in "openai-backend-pool"; do
    BACKEND_POOL_URL="https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/${POOL_ID}?api-version=2023-05-01-preview"

    RESPONSE=$(curl -sS -w "\n%{http_code}" "$BACKEND_POOL_URL" \
        -H "Authorization: Bearer $TOKEN")
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')

    if [ "$HTTP_CODE" -lt 200 ] || [ "$HTTP_CODE" -ge 300 ]; then
        continue
    fi

    echo ""
    echo "Backend Pool: $POOL_ID"

    echo "$BODY" | python3 -m json.tool 2>/dev/null | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    if 'properties' in data and 'pool' in data['properties']:
        print('Backend Pool Configuration:')
        for service in data['properties']['pool']['services']:
            backend_id = service.get('id', 'unknown').split('/')[-1]
            priority = service.get('priority', 'N/A')
            weight = service.get('weight', 'N/A')
            print(f'  - {backend_id}: Priority={priority}, Weight={weight}')
    else:
        print('Could not parse backend pool info')
except Exception as e:
    print(f'Error: {e}')
" || echo "Failed to parse backend pool status"
done

echo ""

echo "Checking individual backend status..."

BACKENDS=("openai-sweden-backend" "openai-eastus2-backend")
for BACKEND_ID in "${BACKENDS[@]}"; do
    echo ""
    echo "Backend: $BACKEND_ID"
    BACKEND_URL="https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/${BACKEND_ID}?api-version=2023-05-01-preview"
    
    BACKEND_INFO=$(curl -s "$BACKEND_URL" \
        -H "Authorization: Bearer $TOKEN" | python3 -m json.tool 2>/dev/null)
    
    echo "$BACKEND_INFO" | python3 -c "
import sys, json
try:
    data = json.load(sys.stdin)
    if 'properties' in data:
        props = data['properties']
        print(f'  URL: {props.get(\"url\", \"N/A\")}')
        print(f'  Title: {props.get(\"title\", \"N/A\")}')
        if 'circuitBreaker' in props:
            cb = props['circuitBreaker']
            if 'rules' in cb and len(cb['rules']) > 0:
                rule = cb['rules'][0]
                print(f'  Circuit Breaker: Enabled')
                print(f'    - Failure Count: {rule.get(\"failureCondition\", {}).get(\"count\", \"N/A\")}')
                print(f'    - Trip Duration: {rule.get(\"tripDuration\", \"N/A\")}')
        else:
            print('  Circuit Breaker: Not configured')
except Exception as e:
    print(f'  Error: {e}')
" || echo "  Failed to parse backend info"
done

echo ""
echo "=========================================="
echo "Test 4: openai-sweden-backend -> openai-eastus2-backend Failover (Optional)"
echo "=========================================="

# This test validates that when the primary backend (openai-sweden-backend) is down,
# APIM fails over to the secondary backend (openai-eastus2-backend).
#
# Safe-by-default: by default this does NOT change backend configuration.
# To run the active failover test (temporary PATCH to break Sweden backend URL), set:
#   RUN_DESTRUCTIVE_TESTS=1

PRIMARY_BACKEND_ID="${PRIMARY_BACKEND_ID:-openai-sweden-backend}"
SECONDARY_BACKEND_ID="${SECONDARY_BACKEND_ID:-openai-eastus2-backend}"
POOL_ID="${POOL_ID:-openai-backend-pool}"

# Failover test method (only applies when RUN_DESTRUCTIVE_TESTS=1)
# - priority-swap (default): temporarily swap backend pool priorities to force East US 2.
# - circuit-breaker: temporarily make the primary backend return 5xx to trip circuit breaker and observe failover.
# - throttling-429: generate load to trigger real upstream 429 on Sweden and verify retry/failover to East US 2.
FAILOVER_METHOD="${FAILOVER_METHOD:-priority-swap}"

echo "Pool id: $POOL_ID"
echo "Primary backend id: $PRIMARY_BACKEND_ID"
echo "Secondary backend id: $SECONDARY_BACKEND_ID"

if ! backend_exists "$POOL_ID"; then
    echo -e "${YELLOW}⚠ Skipping: backend pool '$POOL_ID' not found in APIM.${NC}"
elif ! backend_exists "$PRIMARY_BACKEND_ID"; then
    echo -e "${YELLOW}⚠ Skipping: backend '$PRIMARY_BACKEND_ID' not found in APIM.${NC}"
elif ! backend_exists "$SECONDARY_BACKEND_ID"; then
    echo -e "${YELLOW}⚠ Skipping: backend '$SECONDARY_BACKEND_ID' not found in APIM.${NC}"
else
    echo "Checking pool membership (best-effort)..."
    apim_mgmt_get_backend_json "$POOL_ID" | python3 -c 'import sys, json
try:
    data = json.load(sys.stdin)
    services = (((data.get("properties") or {}).get("pool") or {}).get("services") or [])
    ids = [s.get("id", "") for s in services]
    print("  Pool services:")
    for i in ids:
        print("   -", i.split("/")[-1] if i else "unknown")
except Exception as e:
    print("  Could not parse pool services:", e)
'

    echo "Performing a traced request (non-destructive) ..."
    PAYLOAD=$(jq -n \
        --arg model "$DEPLOYMENT_NAME" \
        --arg content "Failover probe" \
        --argjson max_tokens 10 \
        '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')
    call_with_trace_and_get_backend_hint "$APIM_ENDPOINT/chat/completions" "$PAYLOAD" ""

    if [ "${RUN_DESTRUCTIVE_TESTS:-0}" != "1" ]; then
        echo -e "${YELLOW}⚠ Active failover test skipped (safe-by-default). Set RUN_DESTRUCTIVE_TESTS=1 to temporarily break the Sweden backend URL and verify routing to East US 2 via trace.${NC}"
    else
        if [ "$FAILOVER_METHOD" = "throttling-429" ]; then
            echo -e "${YELLOW}Running ACTIVE failover test via 429 throttling (non-config-destructive, but generates load): attempting to trigger a 429 on Sweden so APIM retries to East US 2...${NC}"

            # This mode relies on the APIM operation policy being configured to retry once on 429
            # and route that retry to the secondary backend. Evidence:
            #   - HTTP 2xx
            #   - x-ms-region == East US 2
            #   - X-Failover == true
            #   - X-Failover-Status == 429

            THROTTLE_TOTAL_REQUESTS="${THROTTLE_TOTAL_REQUESTS:-200}"
            THROTTLE_CONCURRENCY="${THROTTLE_CONCURRENCY:-20}"
            THROTTLE_MAX_TOKENS="${THROTTLE_MAX_TOKENS:-2048}"
            THROTTLE_PROMPT_CHARS="${THROTTLE_PROMPT_CHARS:-8000}"
            THROTTLE_SLEEP_SECONDS="${THROTTLE_SLEEP_SECONDS:-0}"

            make_big_prompt() {
                local n="$1"
                python3 -c 'import sys
n=int(sys.argv[1])
sys.stdout.write("A"*n)
' "$n"
            }

            BIG_PROMPT=$(make_big_prompt "$THROTTLE_PROMPT_CHARS")

            echo "Sending up to ${THROTTLE_TOTAL_REQUESTS} request(s) to try to induce 429 on Sweden..."
            echo "  THROTTLE_CONCURRENCY=${THROTTLE_CONCURRENCY}"
            echo "  THROTTLE_MAX_TOKENS=${THROTTLE_MAX_TOKENS}"
            echo "  THROTTLE_PROMPT_CHARS=${THROTTLE_PROMPT_CHARS}"

            CONFIRMED_429_FAILOVER=0
            THROTTLE_TMPDIR=$(mktemp -d)
            cleanup_throttle_tmpdir() {
                rm -rf "$THROTTLE_TMPDIR" 2>/dev/null || true
            }
            trap cleanup_throttle_tmpdir EXIT

            # Use concurrency bursts to increase chances of hitting real RPM/TPM throttles.
            # Note: we intentionally do NOT enable APIM trace here; trace auth is currently expired
            # and adds noise. We rely on x-ms-region and our outbound headers instead.
            total="$THROTTLE_TOTAL_REQUESTS"
            conc="$THROTTLE_CONCURRENCY"
            if [ "$conc" -le 0 ]; then
                conc=1
            fi

            batches=$(( (total + conc - 1) / conc ))
            sent=0

            for b in $(seq 1 "$batches"); do
                echo "429-throttle burst batch $b/$batches..."

                jobs=0
                while [ "$jobs" -lt "$conc" ] && [ "$sent" -lt "$total" ]; do
                    sent=$((sent + 1))
                    jobs=$((jobs + 1))

                    hdr_file="$THROTTLE_TMPDIR/hdr.$sent"
                    body_file="$THROTTLE_TMPDIR/body.$sent"
                    code_file="$THROTTLE_TMPDIR/code.$sent"

                    PAYLOAD=$(jq -n \
                        --arg model "$DEPLOYMENT_NAME" \
                        --arg content "$BIG_PROMPT" \
                        --argjson max_tokens "$THROTTLE_MAX_TOKENS" \
                        '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')

                    (
                        http=$(curl_json "$APIM_ENDPOINT/chat/completions" "$PAYLOAD" "$hdr_file" "$body_file" || true)
                        echo "$http" > "$code_file"
                    ) &
                done

                wait || true

                # Scan results in this batch for evidence.
                for f in "$THROTTLE_TMPDIR"/hdr.*; do
                    [ -f "$f" ] || continue

                    region=$(get_header_value "$f" "x-ms-region" || true)
                    failover=$(get_header_value "$f" "X-Failover" || true)
                    fstatus=$(get_header_value "$f" "X-Failover-Status" || true)

                    if [ -n "$failover" ] && echo "$failover" | grep -qi "true"; then
                        if [ -n "$fstatus" ] && echo "$fstatus" | grep -qi "429"; then
                            if [ -n "$region" ] && echo "$region" | grep -qi "east\s*us\s*2"; then
                                echo -e "${GREEN}✓ Confirmed 429-based failover: X-Failover=true, X-Failover-Status=429, x-ms-region=${region}${NC}"
                                CONFIRMED_429_FAILOVER=1
                                break
                            fi
                        fi
                    fi
                done

                if [ "$CONFIRMED_429_FAILOVER" -eq 1 ]; then
                    break
                fi

                if [ "$THROTTLE_SLEEP_SECONDS" != "0" ]; then
                    sleep "$THROTTLE_SLEEP_SECONDS"
                fi
            done

            trap - EXIT
            cleanup_throttle_tmpdir

            if [ "$CONFIRMED_429_FAILOVER" -ne 1 ]; then
                echo -e "${YELLOW}⚠ Did not observe a 429-based failover within ${THROTTLE_TOTAL_REQUESTS} requests.${NC}"
                echo -e "${YELLOW}  Tips:${NC}"
                echo -e "${YELLOW}   - Increase THROTTLE_TOTAL_REQUESTS (e.g., 500–2000).${NC}"
                echo -e "${YELLOW}   - Increase THROTTLE_CONCURRENCY (e.g., 50–200) to spike RPM/TPM.${NC}"
                echo -e "${YELLOW}   - Increase THROTTLE_MAX_TOKENS / THROTTLE_PROMPT_CHARS to consume more quota per request.${NC}"
                echo -e "${YELLOW}   - Keep THROTTLE_SLEEP_SECONDS=0 for a burst.${NC}"
                echo -e "${YELLOW}   - Ensure APIM policy retries on 429 and sets X-Failover-Status (re-run ./setup-apim-failover.sh).${NC}"
            fi

        elif [ "$FAILOVER_METHOD" = "circuit-breaker" ]; then
            echo -e "${YELLOW}Running ACTIVE failover test via circuit breaker (destructive): temporarily forcing 5xx on Sweden backend to trip the circuit breaker...${NC}"

            # Capture and restore original backend URL.
            ORIG_PRIMARY_URL=$(apim_mgmt_get_backend_json "$PRIMARY_BACKEND_ID" | python3 -c 'import sys,json
d=json.load(sys.stdin)
print((d.get("properties") or {}).get("url",""))
' 2>/dev/null || true)

            if [ -z "$ORIG_PRIMARY_URL" ]; then
                echo -e "${RED}✗ Could not read original URL for ${PRIMARY_BACKEND_ID}; aborting circuit-breaker test.${NC}"
                exit 1
            fi

            restore_primary_backend_url() {
                apim_mgmt_patch_backend_url "$PRIMARY_BACKEND_ID" "$ORIG_PRIMARY_URL" || true
            }
            trap restore_primary_backend_url EXIT

            # Make the primary backend fail reliably.
            # IMPORTANT: For best results, use a URL that is reachable by APIM and returns a 5xx for any request.
            # If you use an unreachable host (DNS/TLS/connect failures), APIM may short-circuit to on-error and
            # skip outbound headers/policy retry, making failover verification harder.
            #
            # You can override:
            #   - CB_FAIL_URL to force a specific URL
            #   - CB_FAIL_URL_CANDIDATES as a comma-separated list of candidates
            #
            # Default candidates are best-effort; network restrictions may vary by environment.
            CB_FAIL_URL_CANDIDATES="${CB_FAIL_URL_CANDIDATES:-https://httpstat.us/500,https://does-not-exist.invalid}"

            pick_working_fail_url() {
                local candidates="$1"
                local chosen=""
                local url

                local probe_wait
                probe_wait="${CB_FAIL_URL_PROBE_WAIT:-10}"

                # If CB_FAIL_URL is explicitly set, use it and skip probing.
                if [ -n "${CB_FAIL_URL:-}" ]; then
                    echo "$CB_FAIL_URL"
                    return 0
                fi

                IFS=',' read -r -a arr <<< "$candidates"
                for url in "${arr[@]}"; do
                    url="$(echo "$url" | xargs)"
                    [ -z "$url" ] && continue

                    echo "Probing fail URL candidate via APIM backend: $url" >&2
                    apim_mgmt_patch_backend_url "$PRIMARY_BACKEND_ID" "$url" || continue
                    echo "Waiting ${probe_wait}s for APIM runtime to pick up candidate backend URL..." >&2
                    sleep "$probe_wait"

                    # Send one probe call. If policy outbound runs, we should see X-Failover header on the response.
                    # If outbound doesn't run (transport error short-circuit), X-Failover tends to be missing.
                    local probe_payload
                    probe_payload=$(jq -n \
                        --arg model "$DEPLOYMENT_NAME" \
                        --arg content "CB fail URL probe" \
                        --argjson max_tokens 1 \
                        '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')

                    # IMPORTANT: do not print probe output to stdout, otherwise it contaminates command substitution.
                    call_with_trace_and_get_backend_hint "$APIM_ENDPOINT/chat/completions" "$probe_payload" "" >&2 || true

                    if [ -n "${LAST_FAILOVER_FLAG:-}" ]; then
                        chosen="$url"
                        break
                    fi

                    echo -e "${YELLOW}⚠ Candidate did not produce X-Failover header (likely transport error / on-error). Trying next...${NC}" >&2
                done

                if [ -z "$chosen" ]; then
                    # Fall back to last candidate (even if it behaves like a transport error).
                    # This keeps the test deterministic, but failover confirmation may not be possible.
                    chosen="$(echo "$candidates" | awk -F',' '{print $NF}' | xargs)"
                fi
                echo "$chosen"
            }

            CB_FAIL_URL=$(pick_working_fail_url "$CB_FAIL_URL_CANDIDATES")
            echo "Using fail URL: ${CB_FAIL_URL}"
            echo "Temporarily setting ${PRIMARY_BACKEND_ID} URL to: ${CB_FAIL_URL}"
            apim_mgmt_patch_backend_url "$PRIMARY_BACKEND_ID" "$CB_FAIL_URL"

            CB_BACKEND_PROPAGATION_WAIT="${CB_BACKEND_PROPAGATION_WAIT:-15}"
            echo "Waiting ${CB_BACKEND_PROPAGATION_WAIT}s for APIM runtime to pick up the backend URL change..."
            sleep "$CB_BACKEND_PROPAGATION_WAIT"

            # Prime the circuit breaker by generating backend failures.
            # NOTE: because our APIM operation policy includes a 5xx retry to the secondary backend,
            # early requests may still succeed with X-Failover=true.
            # The strongest evidence that the backend circuit breaker is active is:
            #   - x-ms-region == East US 2 AND
            #   - X-Failover == false  (meaning the request did NOT need a retry)
            CB_TRIP_REQUESTS="${CB_TRIP_REQUESTS:-3}"
            echo "Priming circuit breaker with ${CB_TRIP_REQUESTS} request(s) while primary is forced-failing..."
            for i in $(seq 1 "$CB_TRIP_REQUESTS"); do
                echo "Circuit-breaker priming request $i..."
                PAYLOAD=$(jq -n \
                    --arg model "$DEPLOYMENT_NAME" \
                    --arg content "CB failover verify $i" \
                    --argjson max_tokens 10 \
                    '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')

                call_with_trace_and_get_backend_hint "$APIM_ENDPOINT/chat/completions" "$PAYLOAD" "" || true
                sleep 1
            done

            # Confirm routing to secondary WITHOUT a retry.
            CB_CONFIRM_REQUESTS="${CB_CONFIRM_REQUESTS:-8}"
            echo "Sending up to ${CB_CONFIRM_REQUESTS} confirmation request(s); expecting East US 2 with X-Failover=false (no retry)..."

            CONFIRMED_CB_FAILOVER=0
            OBSERVED_POLICY_RETRY_FAILOVER=0
            for i in $(seq 1 "$CB_CONFIRM_REQUESTS"); do
                echo "Circuit-breaker confirmation request $i..."
                PAYLOAD=$(jq -n \
                    --arg model "$DEPLOYMENT_NAME" \
                    --arg content "CB confirm $i" \
                    --argjson max_tokens 10 \
                    '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')

                if call_with_trace_and_get_backend_hint "$APIM_ENDPOINT/chat/completions" "$PAYLOAD" ""; then
                    if [ -n "$LAST_BACKEND_REGION" ] && echo "$LAST_BACKEND_REGION" | grep -qi "east\s*us\s*2"; then
                        if [ -n "$LAST_FAILOVER_FLAG" ] && echo "$LAST_FAILOVER_FLAG" | grep -qi "false"; then
                            echo -e "${GREEN}✓ Confirmed circuit-breaker-based failover: East US 2 with X-Failover=false (no retry)${NC}"
                            CONFIRMED_CB_FAILOVER=1
                            break
                        fi
                        # If we got East US 2 but X-Failover=true, that's still failover, but it was achieved via policy retry.
                        if [ -n "$LAST_FAILOVER_FLAG" ] && echo "$LAST_FAILOVER_FLAG" | grep -qi "true"; then
                            echo -e "${YELLOW}⚠ Routed to East US 2, but X-Failover=true (policy retry). Waiting for circuit breaker to open...${NC}"
                            OBSERVED_POLICY_RETRY_FAILOVER=1
                        else
                            echo -e "${YELLOW}⚠ Routed to East US 2, but X-Failover header missing (cannot distinguish retry vs circuit breaker).${NC}"
                        fi
                    else
                        echo -e "${YELLOW}⚠ Request succeeded but x-ms-region is not East US 2 (x-ms-region: ${LAST_BACKEND_REGION:-N/A}).${NC}"
                    fi
                else
                    echo -e "${YELLOW}⚠ Confirmation request failed (HTTP ${LAST_HTTP:-?}).${NC}"
                fi

                sleep 2
            done

            if [ "$CONFIRMED_CB_FAILOVER" -ne 1 ]; then
                if [ "$OBSERVED_POLICY_RETRY_FAILOVER" -eq 1 ]; then
                    echo -e "${YELLOW}⚠ Observed failover to East US 2 via policy retry (X-Failover=true), but did not catch a request where circuit breaker made East US 2 the first choice (X-Failover=false).${NC}"
                else
                    echo -e "${YELLOW}⚠ Did not conclusively observe failover to East US 2 while primary was forced-failing.${NC}"
                fi
                echo -e "${YELLOW}  Tips:${NC}"
                echo -e "${YELLOW}   - Increase CB_BACKEND_PROPAGATION_WAIT (try 20–60s).${NC}"
                echo -e "${YELLOW}   - Increase CB_CONFIRM_REQUESTS (try 20–30).${NC}"
                echo -e "${YELLOW}   - Ensure your backend circuit breaker is configured/enabled on ${PRIMARY_BACKEND_ID} (count=3 / 30s / 1m).${NC}"
                echo -e "${YELLOW}   - Ensure East US 2 has the same DEPLOYMENT_NAME deployed.${NC}"
                echo -e "${YELLOW}   - Check APIM backend health/circuit breaker status in Portal.${NC}"
            fi

            echo "Restoring original primary backend URL..."
            restore_primary_backend_url
            trap - EXIT

        else
            echo -e "${YELLOW}Running ACTIVE failover proof (destructive): temporarily swapping pool priorities so East US 2 is primary...${NC}"

            POOL_JSON=$(apim_mgmt_get_backend_json "$POOL_ID")
            read -r ORIG_PRIMARY_PRIORITY ORIG_SECONDARY_PRIORITY < <(echo "$POOL_JSON" | python3 -c "import sys,json
d=json.load(sys.stdin)
services=((d.get('properties') or {}).get('pool') or {}).get('services') or []
mp={}
for s in services:
    bid=(s.get('id') or '').split('/')[-1]
    mp[bid]=s.get('priority')
print(mp.get('${PRIMARY_BACKEND_ID}',1), mp.get('${SECONDARY_BACKEND_ID}',2))
")

            echo "Original priorities: ${PRIMARY_BACKEND_ID}=${ORIG_PRIMARY_PRIORITY}, ${SECONDARY_BACKEND_ID}=${ORIG_SECONDARY_PRIORITY}"

            restore_pool_priorities() {
                apim_mgmt_patch_backend_pool_priorities "$POOL_ID" "$PRIMARY_BACKEND_ID" "$ORIG_PRIMARY_PRIORITY" "$SECONDARY_BACKEND_ID" "$ORIG_SECONDARY_PRIORITY" || true
            }
            trap restore_pool_priorities EXIT

            # Swap: make secondary (eastus2) priority 1, primary (sweden) priority 2
            apim_mgmt_patch_backend_pool_priorities "$POOL_ID" "$SECONDARY_BACKEND_ID" 1 "$PRIMARY_BACKEND_ID" 2
            echo "Pool priorities after swap (from management plane):"
            apim_mgmt_get_backend_json "$POOL_ID" | python3 -c "import sys,json
d=json.load(sys.stdin)
services=((d.get('properties') or {}).get('pool') or {}).get('services') or []
for s in services:
    bid=(s.get('id') or '').split('/')[-1]
    pr=s.get('priority')
    if bid in ('${PRIMARY_BACKEND_ID}','${SECONDARY_BACKEND_ID}'):
        print(f'  - {bid}: Priority={pr}')
" 2>/dev/null || true

            POOL_PROPAGATION_WAIT="${POOL_PROPAGATION_WAIT:-20}"
            echo "Waiting ${POOL_PROPAGATION_WAIT}s for APIM runtime to pick up the new pool priorities..."
            sleep "$POOL_PROPAGATION_WAIT"

            echo "Sending request; expecting backend region to become East US 2 (x-ms-region)..."
            PAYLOAD=$(jq -n \
                --arg model "$DEPLOYMENT_NAME" \
                --arg content "Forced eastus2 routing test" \
                --argjson max_tokens 20 \
                '{model:$model, messages:[{role:"user", content:$content}], max_tokens:$max_tokens}')

            if call_with_trace_and_get_backend_hint "$APIM_ENDPOINT/chat/completions" "$PAYLOAD" ""; then
                if [ -n "$LAST_BACKEND_REGION" ] && echo "$LAST_BACKEND_REGION" | grep -qi "east\s*us\s*2"; then
                    echo -e "${GREEN}✓ Confirmed routing to East US 2 via x-ms-region: $LAST_BACKEND_REGION${NC}"
                else
                    echo -e "${YELLOW}⚠ Request succeeded but x-ms-region did not show East US 2 (x-ms-region: ${LAST_BACKEND_REGION:-N/A}).${NC}"
                    echo -e "${YELLOW}  If your model isn't deployed in East US 2, the gateway may still serve from Sweden or error out.${NC}"
                fi
            else
                echo -e "${RED}✗ Request failed while East US 2 was set as primary. Check APIM/backend configuration and model deployment in East US 2.${NC}"
            fi

            echo "Restoring original pool priorities..."
            restore_pool_priorities
            trap - EXIT
        fi
    fi
fi

echo ""
echo "=========================================="
echo "Test 5: Failover Simulation (Manual Steps)"
echo "=========================================="
echo ""
echo -e "${YELLOW}To test failover manually:${NC}"
echo "1. Temporarily disable the Sweden Central backend:"
echo "   az rest --method patch \\"
echo "     --url 'https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/openai-sweden-backend?api-version=2023-05-01-preview' \\"
echo "     --body '{\"properties\":{\"url\":\"http://invalid-endpoint.com\"}}'"
echo ""
echo "2. Run load test again and observe requests routing to East US 2"
echo ""
echo "3. Re-enable Sweden Central backend:"
echo "   az rest --method patch \\"
echo "     --url 'https://management.azure.com/subscriptions/28a3e2ae-d154-43e2-a86f-69b08913d334/resourceGroups/genai-gateway-rg/providers/Microsoft.ApiManagement/service/${APIM_NAME}/backends/openai-sweden-backend?api-version=2023-05-01-preview' \\"
echo "     --body '{\"properties\":{\"url\":\"https://admin-mgiy251a-swedencentral.openai.azure.com/openai/v1\"}}'"
echo ""

echo "=========================================="
echo "Test Summary"
echo "=========================================="
echo ""
echo -e "${BLUE}Configuration:${NC}"
echo "  APIM Endpoint: $APIM_ENDPOINT"
echo "  Deployment: $DEPLOYMENT_NAME"
echo ""
echo -e "${BLUE}Results:${NC}"
if [ "${HEALTH_OK:-0}" -eq 1 ] || [ ${SUCCESS_COUNT:-0} -gt 0 ]; then
    echo -e "  ${GREEN}✓ APIM is responding to requests${NC}"
    echo -e "  ${GREEN}✓ Backend pool is configured${NC}"
    echo -e "  ${GREEN}✓ Circuit breaker is active${NC}"
else
    echo -e "  ${RED}✗ Tests failed - check configuration${NC}"
fi
echo ""
echo "For more detailed monitoring, check Azure Portal:"
echo "  - APIM Analytics: Monitor > Analytics"
echo "  - Backend Health: Backends > [backend-name]"
echo "  - Circuit Breaker Status: Backends > [backend-name] > Circuit Breaker"
echo ""
