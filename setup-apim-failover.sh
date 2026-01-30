#!/bin/bash

# Azure APIM Configuration Script
# Purpose: Configure APIM to route requests to Azure Foundry OpenAI endpoints with failover
# Primary: Sweden Central, Failover: East US 2

set -eE  # Exit on error, also trigger ERR trap on errors in functions

############################################
# Configuration Variables
#
# This script is designed to be idempotent: re-running it should converge APIM
# resources to the configuration below.
#
# You can override most values via environment variables.
############################################

SUBSCRIPTION_ID="${SUBSCRIPTION_ID:- subscription-id-here }"
RESOURCE_GROUP="${RESOURCE_GROUP:-genai-gateway-rg}"
APIM_NAME="${APIM_NAME:-genaigateway}"
API_VERSION="${API_VERSION:-2023-05-01-preview}"

APIM_RESOURCE_ID="/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${RESOURCE_GROUP}/providers/Microsoft.ApiManagement/service/${APIM_NAME}"

# Backend URLs (no trailing slash).
# For the v1 inference surface used by this repo, the backend base URL should typically end with /openai/v1.
SWEDEN_BACKEND_URL="${SWEDEN_BACKEND_URL:-https://project1-swedencentral.openai.azure.com/openai/v1}"
EASTUS2_BACKEND_URL="${EASTUS2_BACKEND_URL:-https://project2-eastus2.openai.azure.com/openai/v1}"

############################
# Backend IDs
############################
SWEDEN_BACKEND_ID="${SWEDEN_BACKEND_ID:-openai-sweden-backend}"
EASTUS2_BACKEND_ID="${EASTUS2_BACKEND_ID:-openai-eastus2-backend}"
BACKEND_POOL_ID="${BACKEND_POOL_ID:-openai-backend-pool}"

############################
# API Configuration
############################
API_ID="${API_ID:-openai-api}"
API_PATH="${API_PATH:-openai}"

############################
# State file (optional)
#
# Previously this script used STATE_FILE to skip steps on resume.
# That could prevent updates if you changed configuration and re-ran.
# We keep the state file only for display/debugging, but we DO NOT use it to skip PUT steps.
############################
STATE_FILE=".apim-setup-state"

# Function to get access token
get_access_token() {
    az account get-access-token --query accessToken -o tsv
}

# Function to check HTTP response status
check_response() {
    local response="$1"
    local step_name="$2"
    
    if echo "$response" | grep -q '"error"'; then
        echo "❌ Error in ${step_name}:"
        echo "$response" | python3 -m json.tool 2>/dev/null || echo "$response"
        echo ""
        echo "Execution stopped due to error. Fix the issue and run again."
        exit 1
    fi
}

# Trap errors and cleanup
trap 'echo ""; echo "❌ Script execution failed. Check error messages above."; exit 1' ERR

echo "=========================================="
echo "Azure APIM Failover Configuration Script"
echo "=========================================="

# Function to mark step as completed (best-effort; not used for skipping)
mark_step_completed() {
    echo "$1" >> "$STATE_FILE" 2>/dev/null || true
    echo "✓ Step completed: $1"
}

# Check if logged in to Azure
echo "Checking Azure CLI login status..."
if ! az account show &> /dev/null; then
    echo "Not logged in. Please login to Azure CLI..."
    az login
fi

echo "Current subscription: $(az account show --query name -o tsv)"
echo ""

# Show previous state file if present (informational only)
if [ -f "$STATE_FILE" ]; then
    echo "⚠ Found previous execution state file (informational):"
    cat "$STATE_FILE" | sed 's/^/  - /'
    echo ""
fi

# Step 1: Create/Update Backend for Sweden Central using REST API
echo "[1/6] Creating/updating backend for Sweden Central using REST API..."
    
    TOKEN=$(get_access_token)
    BACKEND_URL="${APIM_RESOURCE_ID}/backends/${SWEDEN_BACKEND_ID}?api-version=${API_VERSION}"
    
    cat > /tmp/sweden-backend.json << EOF
{
  "properties": {
    "url": "${SWEDEN_BACKEND_URL}",
    "protocol": "http",
    "title": "Sweden Central OpenAI",
    "description": "Azure OpenAI Sweden Central Endpoint",
    "circuitBreaker": {
      "rules": [
        {
          "name": "openai-circuit-breaker",
          "failureCondition": {
            "count": 3,
            "interval": "PT30S",
            "statusCodeRanges": [
              {
                "min": 500,
                "max": 599
              }
            ]
          },
          "tripDuration": "PT1M"
        }
      ]
    }
  }
}
EOF
    
    RESPONSE=$(curl -s -w "\n%{http_code}" -X PUT "https://management.azure.com${BACKEND_URL}" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "Content-Type: application/json" \
        -d @/tmp/sweden-backend.json)
    
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')
    
if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
    echo "✓ Sweden Central backend created/updated successfully"
    mark_step_completed "sweden_backend"
else
    echo "❌ Failed to create/update Sweden Central backend (HTTP $HTTP_CODE)"
    check_response "$BODY" "Sweden Central Backend"
fi

# Step 2: Create/Update Backend for East US 2 using REST API
echo "[2/6] Creating/updating backend for East US 2 using REST API..."
    
    TOKEN=$(get_access_token)
    BACKEND_URL="${APIM_RESOURCE_ID}/backends/${EASTUS2_BACKEND_ID}?api-version=${API_VERSION}"
    
    cat > /tmp/eastus2-backend.json << EOF
{
  "properties": {
    "url": "${EASTUS2_BACKEND_URL}",
    "protocol": "http",
    "title": "East US 2 OpenAI",
    "description": "Azure OpenAI East US 2 Endpoint",
    "circuitBreaker": {
      "rules": [
        {
          "name": "openai-circuit-breaker",
          "failureCondition": {
            "count": 3,
            "interval": "PT30S",
            "statusCodeRanges": [
              {
                "min": 500,
                "max": 599
              }
            ]
          },
          "tripDuration": "PT1M"
        }
      ]
    }
  }
}
EOF
    
    RESPONSE=$(curl -s -w "\n%{http_code}" -X PUT "https://management.azure.com${BACKEND_URL}" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "Content-Type: application/json" \
        -d @/tmp/eastus2-backend.json)
    
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')
    
if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
    echo "✓ East US 2 backend created/updated successfully"
    mark_step_completed "eastus2_backend"
else
    echo "❌ Failed to create/update East US 2 backend (HTTP $HTTP_CODE)"
    check_response "$BODY" "East US 2 Backend"
fi

# Step 3: Create/Update Backend Pool using REST API
echo "[3/6] Creating/updating backend pool with failover priorities..."
    
    TOKEN=$(get_access_token)
    POOL_URL="${APIM_RESOURCE_ID}/backends/${BACKEND_POOL_ID}?api-version=${API_VERSION}"
    
    cat > /tmp/backend-pool.json << EOF
{
  "properties": {
    "type": "Pool",
    "pool": {
      "services": [
        {
          "id": "/backends/${SWEDEN_BACKEND_ID}",
          "priority": 1,
          "weight": 1
        },
        {
          "id": "/backends/${EASTUS2_BACKEND_ID}",
          "priority": 2,
          "weight": 1
        }
      ]
    },
    "title": "OpenAI Backend Pool",
    "description": "Load balanced pool with failover from Sweden to East US 2"
  }
}
EOF
    
    RESPONSE=$(curl -s -w "\n%{http_code}" -X PUT "https://management.azure.com${POOL_URL}" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "Content-Type: application/json" \
        -d @/tmp/backend-pool.json)
    
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')
    
if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
    echo "✓ Backend pool created/updated successfully"
    mark_step_completed "backend_pool"
else
    echo "❌ Failed to create/update backend pool (HTTP $HTTP_CODE)"
    check_response "$BODY" "Backend Pool"
fi

# Step 4: Create/Update API
echo "[4/6] Creating/updating OpenAI API..."
if az apim api show \
    --resource-group "$RESOURCE_GROUP" \
    --service-name "$APIM_NAME" \
    --api-id "$API_ID" &> /dev/null; then
    # Ensure key properties are updated (path/display name/subscription requirement)
    az apim api update \
        --resource-group "$RESOURCE_GROUP" \
        --service-name "$APIM_NAME" \
        --api-id "$API_ID" \
        --set path="$API_PATH" displayName="OpenAI API with Failover" subscriptionRequired=true \
        >/dev/null
    echo "✓ API updated successfully"
else
    az apim api create \
        --resource-group "$RESOURCE_GROUP" \
        --service-name "$APIM_NAME" \
        --api-id "$API_ID" \
        --path "$API_PATH" \
        --display-name "OpenAI API with Failover" \
        --protocols https \
        --subscription-required true \
        >/dev/null
    echo "✓ API created successfully"
fi
mark_step_completed "api_created"

# Step 5: Ensure a wildcard API Operation exists (method=* urlTemplate=/*)
echo "[5/6] Ensuring wildcard API operation exists..."
TOKEN=$(get_access_token)
OPS_URL="${APIM_RESOURCE_ID}/apis/${API_ID}/operations?api-version=${API_VERSION}"
OPS_RESPONSE=$(curl -s "https://management.azure.com${OPS_URL}" -H "Authorization: Bearer ${TOKEN}")

WILDCARD_OP_ID=$(echo "$OPS_RESPONSE" | python3 -c 'import sys, json
data=json.load(sys.stdin)
for op in data.get("value", []):
    p=op.get("properties", {})
    if (p.get("method") == "*") and (p.get("urlTemplate") == "/*"):
        print(op.get("name", ""))
        raise SystemExit(0)
raise SystemExit(1)
' 2>/dev/null || true)

if [ -n "$WILDCARD_OP_ID" ]; then
    echo "✓ Wildcard operation already exists: $WILDCARD_OP_ID"
else
    az apim api operation create \
        --resource-group "$RESOURCE_GROUP" \
        --service-name "$APIM_NAME" \
        --api-id "$API_ID" \
        --url-template "/*" \
        --method "*" \
        --display-name "All Operations" \
        --description "Proxy all OpenAI operations" \
        >/dev/null || true
    # Re-fetch to get the created operation id
    OPS_RESPONSE=$(curl -s "https://management.azure.com${OPS_URL}" -H "Authorization: Bearer ${TOKEN}")
    WILDCARD_OP_ID=$(echo "$OPS_RESPONSE" | python3 -c 'import sys, json
data=json.load(sys.stdin)
for op in data.get("value", []):
    p=op.get("properties", {})
    if (p.get("method") == "*") and (p.get("urlTemplate") == "/*"):
        print(op.get("name", ""))
        raise SystemExit(0)
raise SystemExit(1)
' 2>/dev/null || true)
    if [ -z "$WILDCARD_OP_ID" ]; then
        echo "❌ Failed to create/find wildcard operation. Please check API configuration."
        exit 1
    fi
    echo "✓ Wildcard operation created: $WILDCARD_OP_ID"
fi

mark_step_completed "api_operation"

# Step 6: Create and apply policy with backend pool using REST API
echo "[6/6] Creating and applying policy with backend pool..."

TOKEN=$(get_access_token)

# Apply at API scope so it affects all operations (including /chat/completions).
POLICY_URL="${APIM_RESOURCE_ID}/apis/${API_ID}/policies/policy?api-version=${API_VERSION}"
    
  cat > /tmp/policy.xml << EOF
<policies>
    <inbound>
        <base />
        <authentication-managed-identity resource="https://cognitiveservices.azure.com" />
        <set-backend-service backend-id="openai-backend-pool" />
    </inbound>
    <backend>
    <!--
      Failover behavior:
      - Normal: first attempt goes to backend pool (Sweden priority 1).
      - On failure or upstream 429/5xx: retry once to East US 2.
      Note: this APIM instance validates that backend section allows only ONE top-level policy.
      To comply, everything is wrapped under a single <retry>.
    -->
    <retry condition="@(context.Response == null || context.Response.StatusCode == 429 || context.Response.StatusCode >= 500)" count="1" interval="0">
      <choose>
        <!-- On the retry iteration, context.Response/LastError will reflect the previous failure. -->
        <when condition="@((context.LastError != null) || (context.Response != null &amp;&amp; (context.Response.StatusCode == 429 || context.Response.StatusCode >= 500)))">
          <set-variable name="didFailover" value="true" />
          <set-variable name="failoverStatusCode" value="@(context.Response != null ? context.Response.StatusCode.ToString() : &quot;none&quot;)" />
          <set-variable name="failoverReason" value="upstream" />
          <set-backend-service backend-id="openai-eastus2-backend" />
        </when>
      </choose>

      <forward-request buffer-request-body="true" />
    </retry>
    </backend>
    <outbound>
        <base />
        <set-header name="X-Backend-Pool" exists-action="override">
            <value>openai-backend-pool</value>
        </set-header>
      <set-header name="X-Failover" exists-action="override">
        <value>@(context.Variables.ContainsKey("didFailover") ? (string)context.Variables["didFailover"] : "false")</value>
      </set-header>
      <set-header name="X-Failover-Status" exists-action="override">
        <value>@(context.Variables.ContainsKey("failoverStatusCode") ? (string)context.Variables["failoverStatusCode"] : "")</value>
      </set-header>
      <set-header name="X-Failover-Reason" exists-action="override">
        <value>@(context.Variables.ContainsKey("failoverReason") ? (string)context.Variables["failoverReason"] : "")</value>
      </set-header>
    </outbound>
    <on-error>
      <base />
    </on-error>
</policies>
EOF

    POLICY_CONTENT=$(cat /tmp/policy.xml)
    cat > /tmp/policy-body.json << EOF
{
  "properties": {
    "value": $(echo "$POLICY_CONTENT" | jq -Rs .),
    "format": "xml"
  }
}
EOF

RESPONSE=$(curl -s -w "\n%{http_code}" -X PUT "https://management.azure.com${POLICY_URL}" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "Content-Type: application/json" \
    -d @/tmp/policy-body.json)
    
    HTTP_CODE=$(echo "$RESPONSE" | tail -n1)
    BODY=$(echo "$RESPONSE" | sed '$d')
    
if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
    echo "✓ Policy applied successfully"
    mark_step_completed "policy_applied"
else
    echo "❌ Failed to apply policy (HTTP $HTTP_CODE)"
    check_response "$BODY" "Policy Application"
fi

# Clean up temporary files
rm -f /tmp/sweden-backend.json /tmp/eastus2-backend.json /tmp/backend-pool.json /tmp/policy.xml /tmp/policy-body.json



echo ""
echo "=========================================="
echo "✓ Configuration completed successfully!"
echo "=========================================="
echo ""
echo "API Endpoint: https://${APIM_NAME}.azure-api.net/${API_PATH}"
echo ""
echo "Backend Pool Configuration:"
echo "  - Sweden Central (Priority 1) with Circuit Breaker"
echo "  - East US 2 (Priority 2) with Circuit Breaker"
echo ""
echo "Circuit Breaker Settings:"
echo "  - Triggers after 3 failures in 30 seconds"
echo "  - Opens circuit for 1 minute"
echo "  - Automatically fails over to next priority backend"
echo ""
echo "The APIM will use managed identity for authentication with Azure OpenAI endpoints."
echo ""

# Keep STATE_FILE for troubleshooting (optional).
# If you prefer a clean run each time, uncomment the next two lines.
# rm -f "$STATE_FILE"
# echo "State file cleaned up. Run script again to reconfigure from scratch."

echo ""
