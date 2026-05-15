#!/bin/bash
# Test AI API connectivity using config from the luan container

BASE_URL="${1:-http://localhost:8080}"

json_val() {
    echo "$1" | grep -o "\"$2\":\"[^\"]*\"" | head -1 | sed "s/\"$2\":\"//;s/\"$//" | sed 's|\\\/|/|g; s|\\/|/|g'
}

echo "=== AI API Test ==="
echo "Fetching AI config from $BASE_URL/_api/config ..."

CONFIG=$(curl -s "$BASE_URL/_api/config")
AI_KEY=$(json_val "$CONFIG" "ai_api_key")
AI_MODEL=$(json_val "$CONFIG" "ai_model")
AI_BASE_URL=$(json_val "$CONFIG" "ai_base_url")

echo "  ai_base_url: ${AI_BASE_URL:-<not set>}"
echo "  ai_model:    ${AI_MODEL:-<not set>}"
echo "  ai_api_key:  ${AI_KEY:+***${AI_KEY: -4}}"

if [ -z "$AI_KEY" ]; then
    echo "SKIP: ai_api_key not configured"
    exit 77
fi

if [ -z "$AI_BASE_URL" ]; then
    echo "SKIP: ai_base_url not configured"
    exit 77
fi

if [ -z "$AI_MODEL" ]; then
    AI_MODEL="gpt-4o"
    echo "  (using default model: $AI_MODEL)"
fi

echo ""
echo "Sending test request to $AI_BASE_URL/chat/completions ..."

RESPONSE=$(curl -s -w "\n%{http_code}" "$AI_BASE_URL/chat/completions" \
    -H "Authorization: Bearer $AI_KEY" \
    -H "Content-Type: application/json" \
    -d "{
        \"model\": \"$AI_MODEL\",
        \"messages\": [{\"role\": \"user\", \"content\": \"Say hello in one word.\"}],
        \"max_tokens\": 10
    }")

HTTP_CODE=$(echo "$RESPONSE" | tail -1)
BODY=$(echo "$RESPONSE" | sed '$d')

echo "  HTTP Status: $HTTP_CODE"

if [ "$HTTP_CODE" = "200" ]; then
    CONTENT=$(echo "$BODY" | grep -o '"content":"[^"]*"' | head -1 | sed 's/"content":"//;s/"$//')
    MODEL_USED=$(echo "$BODY" | grep -o '"model":"[^"]*"' | head -1 | sed 's/"model":"//;s/"$//')
    echo "  Model: $MODEL_USED"
    echo "  Response: $CONTENT"
    echo ""
    echo "PASS: AI API is working"
else
    echo "  Response: $BODY"
    echo ""
    echo "FAIL: AI API returned $HTTP_CODE"
    exit 1
fi
