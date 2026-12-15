#!/usr/bin/env bash
set -euo pipefail

# Measures real HTTP response times with the same 10,000-diaries dataset both
# before and after adding the composite indexes. Run from the backend directory.
# Requirements: Docker Compose, curl and jq. The compose stack must be running.

readonly API_URL="${API_URL:-http://localhost:8080}"
readonly SAMPLE_COUNT="${SAMPLE_COUNT:-20}"
readonly DIARY_COUNT="${DIARY_COUNT:-10000}"
readonly RUN_ID="benchmark-$(date +%s)"
readonly EMAIL="${RUN_ID}@example.test"
readonly PASSWORD="benchmark-password-1234"
readonly NICKNAME="${RUN_ID}"

if [[ ! -f .env ]]; then
  echo ".env file not found. Run this script from the backend directory after creating .env." >&2
  exit 1
fi

# Docker Compose reads .env automatically, but this shell script needs to load
# the same DB credentials explicitly for `docker compose exec mysql`.
set -a
source .env
set +a

if ! command -v jq >/dev/null; then
  echo "jq is required to read the API response." >&2
  exit 1
fi

mysql() {
  docker compose exec -T mysql mysql -N -B -u"${DB_USERNAME}" -p"${DB_PASSWORD}" aidiary "$@"
}

request() {
  curl --fail --silent --show-error "$@"
}

measure() {
  local name="$1"
  local path="$2"
  local sample_file
  sample_file="$(mktemp)"

  # Warm up application and database caches; excluded from the result.
  for _ in 1 2 3; do
    request -o /dev/null -H "Authorization: Bearer ${TOKEN}" "${API_URL}${path}"
  done

  for ((i = 1; i <= SAMPLE_COUNT; i++)); do
    request -o /dev/null -w '%{time_total}\n' \
      -H "Authorization: Bearer ${TOKEN}" "${API_URL}${path}" >>"${sample_file}"
  done

  awk -v name="${name}" -v samples="${SAMPLE_COUNT}" '
    BEGIN { min = 1e9; max = 0; total = 0 }
    { ms = $1 * 1000; total += ms; if (ms < min) min = ms; if (ms > max) max = ms }
    END { printf "%-20s avg %7.2f ms | min %7.2f ms | max %7.2f ms | n=%d\n", name, total / NR, min, max, samples }
  ' "${sample_file}"
  rm -f "${sample_file}"
}

apply_indexes() {
  mysql -e "
    ALTER TABLE diaries
      ADD INDEX idx_diaries_user_deleted_created (user_id, deleted_at, created_at);
    ALTER TABLE emotion_analyses
      ADD INDEX idx_emotion_analyses_diary_created (diary_id, created_at),
      ADD INDEX idx_emotion_analyses_created_diary (created_at, diary_id);
  "
}

drop_indexes() {
  drop_index_if_present diaries idx_diaries_user_deleted_created
  drop_index_if_present emotion_analyses idx_emotion_analyses_diary_created
  drop_index_if_present emotion_analyses idx_emotion_analyses_created_diary
}

drop_index_if_present() {
  local table_name="$1"
  local index_name="$2"
  local index_count

  index_count="$(mysql -e "
    SELECT COUNT(*)
      FROM information_schema.statistics
     WHERE table_schema = DATABASE()
       AND table_name = '${table_name}'
       AND index_name = '${index_name}'
  ")"

  if [[ "${index_count}" -gt 0 ]]; then
    mysql -e "ALTER TABLE ${table_name} DROP INDEX ${index_name}"
  fi
}

echo "Creating a benchmark account through the API..."
SIGNUP_RESPONSE="$(request -X POST "${API_URL}/api/auth/signup" \
  -H 'Content-Type: application/json' \
  --data "{\"email\":\"${EMAIL}\",\"password\":\"${PASSWORD}\",\"nickname\":\"${NICKNAME}\"}")"

TOKEN="$(printf '%s' "${SIGNUP_RESPONSE}" | jq -r '.accessToken')"
if [[ -z "${TOKEN}" || "${TOKEN}" == "null" ]]; then
  echo "Could not obtain a JWT from signup: ${SIGNUP_RESPONSE}" >&2
  exit 1
fi

USER_ID="$(mysql -e "SELECT id FROM users WHERE email = '${EMAIL}'")"
if [[ -z "${USER_ID}" ]]; then
  echo "Could not find the benchmark user in MySQL." >&2
  exit 1
fi

echo "Seeding ${DIARY_COUNT} diaries and one analysis per diary..."
mysql -e "
  SET SESSION cte_max_recursion_depth = ${DIARY_COUNT};
  INSERT INTO diaries (user_id, title, content, created_at)
  WITH RECURSIVE sequence AS (
    SELECT 1 AS n
    UNION ALL SELECT n + 1 FROM sequence WHERE n < ${DIARY_COUNT}
  )
  SELECT ${USER_ID},
         CONCAT('${RUN_ID} diary ', n),
         CASE WHEN MOD(n, 10) = 0 THEN 'benchmark-keyword daily note' ELSE 'daily note' END,
         NOW() - INTERVAL MOD(n, 365) DAY - INTERVAL MOD(n, 1440) MINUTE
    FROM sequence;

  INSERT INTO emotion_analyses (
    diary_id, source, emotion, intensity, joy_score, sadness_score,
    anger_score, anxiety_score, calm_score, feedback, created_at
  )
  SELECT id, 'BENCHMARK', 'JOY', 3, 3, 1, 1, 1, 2, 'benchmark', created_at
    FROM diaries WHERE user_id = ${USER_ID};
"

echo
echo "Baseline (the benchmark composite indexes are absent)"
drop_indexes
measure "Search API" "/api/diaries?keyword=benchmark-keyword&page=0&size=10"
measure "Trend API" "/api/emotions/trends?days=30"

echo
echo "Indexed (same database, same account, same requests)"
apply_indexes
measure "Search API" "/api/diaries?keyword=benchmark-keyword&page=0&size=10"
measure "Trend API" "/api/emotions/trends?days=30"

echo
echo "Indexes were left in place. Benchmark account: ${EMAIL}"
