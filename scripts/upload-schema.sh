#!/bin/bash
set -e

# Defaults to the dev registry (NodePort). Dev topics need TOPIC_PREFIX=dev.
# The prod registry is cluster-only:
#   kubectl port-forward -n events svc/redpanda 28081:8081 &
#   SCHEMA_REGISTRY_URL=http://127.0.0.1:28081 ./scripts/upload-schema.sh artifact
SCHEMA_REGISTRY_URL="${SCHEMA_REGISTRY_URL:-http://ondash:30081}"
TOPIC_PREFIX="${TOPIC_PREFIX:-}"

DOMAIN=$1
if [ -z "$DOMAIN" ]; then
  echo "Usage: $0 <domain>"
  echo "Example: $0 llm"
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"

# Auto-detect latest version
latest=$(ls -d "$REPO_ROOT/schemas/$DOMAIN"/v* 2>/dev/null | sort -V | tail -1)
if [ -z "$latest" ]; then
  echo "Error: No version directory found for domain '$DOMAIN'"
  exit 1
fi

TOPICS_FILE="$latest/topics.json"
if [ ! -f "$TOPICS_FILE" ]; then
  echo "Error: $TOPICS_FILE not found"
  exit 1
fi

# Find the topic .proto in the version directory: events.proto when present
# (other protos may be non-Kafka contracts, e.g. mail/v1/records.proto),
# otherwise the only .proto
if [ -f "$latest/events.proto" ]; then
  PROTO_FILE="$latest/events.proto"
else
  protos=$(find "$latest" -maxdepth 1 -name "*.proto")
  count=$(echo "$protos" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    echo "Error: No .proto file found in $latest"
    exit 1
  fi
  if [ "$count" -gt 1 ]; then
    echo "Error: Several .proto files in $latest and none is events.proto:"
    echo "$protos"
    exit 1
  fi
  PROTO_FILE="$protos"
fi

# Read topics from JSON array
topics=$(jq -r '.[]' "$TOPICS_FILE")
if [ -z "$topics" ]; then
  echo "No topics defined for domain '$DOMAIN'"
  exit 0
fi

echo "Uploading schema for domain: $DOMAIN ($(basename "$latest"))"
echo "Proto file: $PROTO_FILE"
echo ""

# Prepare payload
payload=$(jq -n --rawfile schema "$PROTO_FILE" '{schemaType: "PROTOBUF", schema: $schema}')

for topic in $topics; do
  topic="${TOPIC_PREFIX}${topic}"
  subject="${topic}-value"

  echo "Uploading schema for topic: $topic (subject: $subject)"

  # Delete existing subject (ignore errors if it doesn't exist)
  curl -s -X DELETE "$SCHEMA_REGISTRY_URL/subjects/$subject" > /dev/null 2>&1 || true
  curl -s -X DELETE "$SCHEMA_REGISTRY_URL/subjects/$subject?permanent=true" > /dev/null 2>&1 || true

  # Upload new schema
  response=$(curl -s -w "\n%{http_code}" -X POST \
    -H "Content-Type: application/vnd.schemaregistry.v1+json" \
    -d "$payload" \
    "$SCHEMA_REGISTRY_URL/subjects/$subject/versions")

  http_code=$(echo "$response" | tail -n1)
  body=$(echo "$response" | sed '$d')

  if [ "$http_code" -ge 200 ] && [ "$http_code" -lt 300 ]; then
    echo "  Success: $body"
  else
    echo "  Failed (HTTP $http_code): $body"
  fi
done

echo ""
echo "Done."
