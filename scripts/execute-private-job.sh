#!/usr/bin/env bash
set -euo pipefail

# Blind, zero-leak runner harness for private repository CI jobs.
# Security invariants:
#   1. Never print private repository names, commit messages, file paths, or build logs to stdout/stderr.
#   2. Never leave credentials in .git/config, command-line arguments, or child build environments.
#   3. Never upload artifacts to the public repository; publish artifacts & failure logs solely to
#      private Draft Releases on PRIVATE_REPO and report Commit Statuses back to PRIVATE_REPO.
#   4. Always wipe temporary workspaces, credentials, and logs on EXIT / INT / TERM.

umask 077

GITHUB_API_URL="${GITHUB_API_URL:-https://api.github.com}"
GITHUB_UPLOAD_URL="${GITHUB_UPLOAD_URL:-https://uploads.github.com}"
GITHUB_GIT_BASE_URL="${GITHUB_GIT_BASE_URL:-https://github.com}"

PRIVATE_REPO="${PRIVATE_REPO:-}"
PRIVATE_REPO_TOKEN="${PRIVATE_REPO_TOKEN:-}"
JOB_NAME="${JOB_NAME:-}"
TARGET_SHA="${TARGET_SHA:-}"
UPLOAD_MODE="${UPLOAD_MODE:-on-failure}"
STATUS_CONTEXT="${STATUS_CONTEXT:-External CI / ${JOB_NAME}}"
KEEP_DRAFTS="${KEEP_DRAFTS:-5}"
RUN_ID_TAG="${GITHUB_RUN_ID_TAG:-${GITHUB_RUN_ID:-local}}"

log_info() {
  printf '[ci-runner] %s\n' "$1"
}

log_err() {
  printf '[ci-runner] ERROR: %s\n' "$1" >&2
}

if [[ -z "${PRIVATE_REPO}" || -z "${PRIVATE_REPO_TOKEN}" ]]; then
  log_err "Missing required secrets: PRIVATE_REPO and/or PRIVATE_REPO_TOKEN"
  exit 1
fi

if [[ ! "${PRIVATE_REPO}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
  log_err "Invalid PRIVATE_REPO format"
  exit 1
fi

# Mask private repository identifiers in GitHub Actions logs immediately.
printf '::add-mask::%s\n' "${PRIVATE_REPO}"
printf '::add-mask::%s\n' "${PRIVATE_REPO#*/}"

if [[ ! "${JOB_NAME}" =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; then
  log_err "Invalid JOB_NAME"
  exit 1
fi

case "${UPLOAD_MODE}" in
  always|on-failure|never) ;;
  *)
    log_err "Invalid UPLOAD_MODE"
    exit 1
    ;;
esac

if [[ ! "${KEEP_DRAFTS}" =~ ^[0-9]+$ ]]; then
  KEEP_DRAFTS=5
fi

if [[ ! "${STATUS_CONTEXT}" =~ ^[A-Za-z0-9\ _./-]{1,64}$ ]]; then
  STATUS_CONTEXT="External CI / ${JOB_NAME}"
fi

RUN_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/ci-run.XXXXXX")"
WORK_DIR="${RUN_ROOT}/work"
ARTIFACT_DIR="${RUN_ROOT}/artifacts"
LOG_DIR="${RUN_ROOT}/logs"
API_DIR="${RUN_ROOT}/api"
GIT_CONFIG_TEMP="${RUN_ROOT}/gitconfig"

mkdir -p "${WORK_DIR}" "${ARTIFACT_DIR}" "${LOG_DIR}" "${API_DIR}"

cleanup() {
  rm -rf "${RUN_ROOT}" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

api_request() {
  local method="$1"
  local url="$2"
  local body_file="${3:-}"
  local out_file="$4"
  local content_type="${5:-application/json}"
  local code

  if [[ -n "${body_file}" ]]; then
    code="$(curl -sS \
      -X "${method}" \
      -H "Authorization: Bearer ${PRIVATE_REPO_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -H "Content-Type: ${content_type}" \
      --data-binary "@${body_file}" \
      -o "${out_file}" \
      -w '%{http_code}' \
      "${url}" 2>/dev/null || printf '000')"
  else
    code="$(curl -sS \
      -X "${method}" \
      -H "Authorization: Bearer ${PRIVATE_REPO_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -H "X-GitHub-Api-Version: 2022-11-28" \
      -o "${out_file}" \
      -w '%{http_code}' \
      "${url}" 2>/dev/null || printf '000')"
  fi

  printf '%s' "${code}"
}

post_status() {
  local state="$1"
  local description="$2"
  local target_url="${3:-}"
  local payload_file="${API_DIR}/status-payload.json"
  local resp_file="${API_DIR}/status-resp.json"
  local code

  if [[ -n "${target_url}" ]]; then
    jq -nc \
      --arg state "${state}" \
      --arg desc "${description}" \
      --arg ctx "${STATUS_CONTEXT}" \
      --arg url "${target_url}" \
      '{state: $state, description: $desc, context: $ctx, target_url: $url}' > "${payload_file}"
  else
    jq -nc \
      --arg state "${state}" \
      --arg desc "${description}" \
      --arg ctx "${STATUS_CONTEXT}" \
      '{state: $state, description: $desc, context: $ctx}' > "${payload_file}"
  fi

  code="$(api_request "POST" "${GITHUB_API_URL}/repos/${PRIVATE_REPO}/statuses/${TARGET_SHA}" "${payload_file}" "${resp_file}")"
  if [[ "${code}" != "201" && "${code}" != "200" ]]; then
    log_info "[stage:status] warning (http=${code})"
  fi
}

resolve_default_sha() {
  local repo_file="${API_DIR}/repo.json"
  local commit_file="${API_DIR}/commit.json"
  local code default_branch resolved

  code="$(api_request "GET" "${GITHUB_API_URL}/repos/${PRIVATE_REPO}" "" "${repo_file}")"
  if [[ "${code}" != "200" ]]; then
    log_err "Unable to resolve default branch (http=${code})"
    exit 1
  fi
  default_branch="$(jq -r '.default_branch // empty' "${repo_file}")"
  if [[ -z "${default_branch}" ]]; then
    log_err "Default branch missing in repository metadata"
    exit 1
  fi

  code="$(api_request "GET" "${GITHUB_API_URL}/repos/${PRIVATE_REPO}/commits/${default_branch}" "" "${commit_file}")"
  if [[ "${code}" != "200" ]]; then
    log_err "Unable to resolve HEAD commit (http=${code})"
    exit 1
  fi
  resolved="$(jq -r '.sha // empty' "${commit_file}")"
  printf '%s' "${resolved}"
}

TOTAL_START="$(date +%s)"

# Step 1: Resolve and validate commit SHA
if [[ -z "${TARGET_SHA}" ]]; then
  TARGET_SHA="$(resolve_default_sha)"
fi

if [[ ! "${TARGET_SHA}" =~ ^[0-9a-f]{40}$ ]]; then
  log_err "Invalid commit SHA (expected 40 lowercase hex characters)"
  exit 1
fi

SHORT_SHA="${TARGET_SHA:0:7}"
printf '::add-mask::%s\n' "${TARGET_SHA}"
printf '::add-mask::%s\n' "${SHORT_SHA}"

log_info "[stage:init] job=${JOB_NAME} upload_mode=${UPLOAD_MODE}"
post_status "pending" "Running ${JOB_NAME} on external runner"

# Step 2: Silent sparse checkout of exact commit
STAGE_START="$(date +%s)"
AUTH_B64="$(printf 'x-access-token:%s' "${PRIVATE_REPO_TOKEN}" | base64 | tr -d '\r\n')"
cat > "${GIT_CONFIG_TEMP}" <<EOF
[credential]
	helper =
[http "${GITHUB_GIT_BASE_URL}/"]
	extraHeader = AUTHORIZATION: basic ${AUTH_B64}
EOF
chmod 600 "${GIT_CONFIG_TEMP}"
unset AUTH_B64

run_checkout() {
  export GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_GLOBAL="${GIT_CONFIG_TEMP}"

  git -C "${WORK_DIR}" init --initial-branch=main || return 1
  git -C "${WORK_DIR}" remote add origin "${GITHUB_GIT_BASE_URL}/${PRIVATE_REPO}.git" || return 1
  git -C "${WORK_DIR}" sparse-checkout init --cone || return 1
  git -C "${WORK_DIR}" sparse-checkout set tools/ci/remote-runner || return 1

  if ! git -C "${WORK_DIR}" fetch --depth 1 --filter=blob:none origin "${TARGET_SHA}"; then
    git -C "${WORK_DIR}" fetch --depth 1 origin "${TARGET_SHA}" || return 1
  fi
  git -C "${WORK_DIR}" checkout --detach FETCH_HEAD || return 1

  local sparse_file="${WORK_DIR}/tools/ci/remote-runner/sparse-${JOB_NAME}.txt"
  if [[ -f "${sparse_file}" ]]; then
    local sparse_args=()
    local raw_line line
    while IFS= read -r raw_line || [[ -n "${raw_line}" ]]; do
      line="${raw_line%$'\r'}"
      case "${line}" in
        ""|\#*) continue ;;
        -*|*..*)
          echo "Rejected unsafe sparse path entry" >&2
          return 1
          ;;
      esac
      sparse_args+=("${line}")
    done < "${sparse_file}"

    if [[ "${#sparse_args[@]}" -gt 0 ]]; then
      git -C "${WORK_DIR}" sparse-checkout add -- "${sparse_args[@]}" || return 1
    fi
  else
    git -C "${WORK_DIR}" sparse-checkout disable || return 1
  fi
}

checkout_ok=true
if ! run_checkout >"${LOG_DIR}/checkout.log" 2>&1; then
  checkout_ok=false
fi

# Immediately purge git credentials and remote reference before executing any target script.
rm -f "${GIT_CONFIG_TEMP}"
git -C "${WORK_DIR}" remote remove origin >/dev/null 2>&1 || true

STAGE_END="$(date +%s)"
if [[ "${checkout_ok}" != "true" ]]; then
  log_err "[stage:checkout] failed ($((STAGE_END - STAGE_START))s)"
  post_status "failure" "External CI (${JOB_NAME}) checkout failed"
  exit 1
fi

RUNNER_SCRIPT="${WORK_DIR}/tools/ci/remote-runner/run-${JOB_NAME}.sh"
if [[ ! -f "${RUNNER_SCRIPT}" || -L "${RUNNER_SCRIPT}" ]]; then
  log_err "[stage:checkout] runner script missing for job=${JOB_NAME}"
  post_status "failure" "External CI (${JOB_NAME}) runner script missing"
  exit 1
fi
log_info "[stage:checkout] ok ($((STAGE_END - STAGE_START))s)"

# Step 3: Execute private build/test script completely stripped of tokens and redirected to private log files
STAGE_START="$(date +%s)"
set +e
(
  cd "${WORK_DIR}"
  env \
    -u PRIVATE_REPO_TOKEN \
    -u PRIVATE_REPO \
    -u GITHUB_TOKEN \
    CI=true \
    CI_ARTIFACT_DIR="${ARTIFACT_DIR}" \
    CI_LOG_DIR="${LOG_DIR}" \
    bash "./tools/ci/remote-runner/run-${JOB_NAME}.sh" "${ARTIFACT_DIR}" "${LOG_DIR}"
) >"${LOG_DIR}/exec.log" 2>&1
EXEC_EXIT=$?
set -e
STAGE_END="$(date +%s)"
EXEC_SEC="$((STAGE_END - STAGE_START))"

if [[ "${EXEC_EXIT}" -eq 0 ]]; then
  log_info "[stage:exec] ok (${EXEC_SEC}s)"
else
  log_info "[stage:exec] failed (exit=${EXEC_EXIT}, ${EXEC_SEC}s)"
fi

# Step 4: Publish artifacts & logs privately to Draft Release on PRIVATE_REPO when required
SHOULD_UPLOAD=false
if [[ "${UPLOAD_MODE}" == "always" ]]; then
  SHOULD_UPLOAD=true
elif [[ "${UPLOAD_MODE}" == "on-failure" && "${EXEC_EXIT}" -ne 0 ]]; then
  SHOULD_UPLOAD=true
fi

RELEASE_HTML_URL=""
UPLOAD_FAILED=false

if [[ "${SHOULD_UPLOAD}" == "true" ]]; then
  STAGE_START="$(date +%s)"
  LOG_ARCHIVE="${RUN_ROOT}/ci-${JOB_NAME}-logs-${SHORT_SHA}.tar.gz"
  BUNDLE_STAGE="${RUN_ROOT}/bundle-stage"
  mkdir -p "${BUNDLE_STAGE}/logs"
  cp -R "${LOG_DIR}/." "${BUNDLE_STAGE}/logs/" 2>/dev/null || true
  if [[ -d "${ARTIFACT_DIR}/diagnostics" ]]; then
    cp -R "${ARTIFACT_DIR}/diagnostics" "${BUNDLE_STAGE}/diagnostics" 2>/dev/null || true
  fi
  tar -czf "${LOG_ARCHIVE}" -C "${BUNDLE_STAGE}" . >/dev/null 2>&1 || true

  STATUS_WORD="SUCCESS"
  if [[ "${EXEC_EXIT}" -ne 0 ]]; then
    STATUS_WORD="FAILURE"
  fi

  TAG_PREFIX="ci-${JOB_NAME}-"
  RELEASE_TAG="${TAG_PREFIX}${SHORT_SHA}-${RUN_ID_TAG}-${GITHUB_RUN_ATTEMPT:-1}-$(date +%s)"
  RELEASE_TITLE="CI ${JOB_NAME} (${SHORT_SHA}) - ${STATUS_WORD}"
  RELEASE_BODY="$(printf 'Automated external CI run.\n\n- Commit: `%s`\n- Job: `%s`\n- Result: **%s** (exit `%s`)\n- Duration: `%ss`\n' \
    "${TARGET_SHA}" "${JOB_NAME}" "${STATUS_WORD}" "${EXEC_EXIT}" "${EXEC_SEC}")"

  REL_PAYLOAD="${API_DIR}/release-payload.json"
  REL_RESP="${API_DIR}/release-resp.json"
  jq -nc \
    --arg tag "${RELEASE_TAG}" \
    --arg name "${RELEASE_TITLE}" \
    --arg body "${RELEASE_BODY}" \
    '{tag_name: $tag, name: $name, body: $body, draft: true, prerelease: true}' > "${REL_PAYLOAD}"

  REL_CODE="$(api_request "POST" "${GITHUB_API_URL}/repos/${PRIVATE_REPO}/releases" "${REL_PAYLOAD}" "${REL_RESP}")"
  if [[ "${REL_CODE}" != "201" ]]; then
    log_err "[stage:publish] create draft release failed (http=${REL_CODE})"
    UPLOAD_FAILED=true
  else
    RELEASE_HTML_URL="$(jq -r '.html_url // empty' "${REL_RESP}")"
    RAW_UPLOAD_URL="$(jq -r '.upload_url // empty' "${REL_RESP}")"
    UPLOAD_BASE_URL="${RAW_UPLOAD_URL%%\{*}"
    if [[ -z "${UPLOAD_BASE_URL}" ]]; then
      RELEASE_ID="$(jq -r '.id // empty' "${REL_RESP}")"
      UPLOAD_BASE_URL="${GITHUB_UPLOAD_URL}/repos/${PRIVATE_REPO}/releases/${RELEASE_ID}/assets"
    fi

    uploaded_count=0
    upload_one() {
      local file_path="$1"
      local file_name encoded_name resp_file code
      file_name="$(basename "${file_path}")"
      encoded_name="$(jq -rn --arg s "${file_name}" '$s | @uri')"
      resp_file="${API_DIR}/upload-${uploaded_count}.json"
      code="$(api_request "POST" "${UPLOAD_BASE_URL}?name=${encoded_name}" "${file_path}" "${resp_file}" "application/octet-stream")"
      if [[ "${code}" != "201" && "${code}" != "200" ]]; then
        log_err "[stage:publish] asset upload failed (http=${code})"
        UPLOAD_FAILED=true
      else
        uploaded_count=$((uploaded_count + 1))
      fi
    }

    if [[ -f "${LOG_ARCHIVE}" ]]; then
      upload_one "${LOG_ARCHIVE}"
    fi

    # Upload all top-level regular artifact files produced by the target runner script.
    for artifact_file in "${ARTIFACT_DIR}"/*; do
      if [[ -f "${artifact_file}" && ! -L "${artifact_file}" ]]; then
        upload_one "${artifact_file}"
      fi
    done

    # Auto-prune older private Draft Releases for this job prefix, keeping KEEP_DRAFTS newest.
    LIST_RESP="${API_DIR}/releases-list.json"
    LIST_CODE="$(api_request "GET" "${GITHUB_API_URL}/repos/${PRIVATE_REPO}/releases?per_page=50" "" "${LIST_RESP}")"
    if [[ "${LIST_CODE}" == "200" ]]; then
      OLD_IDS="$(jq -r --arg prefix "${TAG_PREFIX}" --argjson keep "${KEEP_DRAFTS}" \
        '[.[] | select(.draft == true and ((.tag_name // "") | startswith($prefix)))] | .[$keep:][] | .id' \
        "${LIST_RESP}" 2>/dev/null || true)"
      if [[ -n "${OLD_IDS}" ]]; then
        while IFS= read -r old_id; do
          [[ -z "${old_id}" ]] && continue
          api_request "DELETE" "${GITHUB_API_URL}/repos/${PRIVATE_REPO}/releases/${old_id}" "" "${API_DIR}/del-${old_id}.json" >/dev/null || true
        done <<< "${OLD_IDS}"
      fi
    fi

    STAGE_END="$(date +%s)"
    log_info "[stage:publish] ok (assets=${uploaded_count}, $((STAGE_END - STAGE_START))s)"
  fi
fi

# Step 5: Report final Commit Status to PRIVATE_REPO
TOTAL_END="$(date +%s)"
TOTAL_SEC="$((TOTAL_END - TOTAL_START))"

if [[ "${EXEC_EXIT}" -eq 0 && "${UPLOAD_FAILED}" == "false" ]]; then
  post_status "success" "External CI (${JOB_NAME}) passed (${TOTAL_SEC}s)" "${RELEASE_HTML_URL}"
  log_info "[result] success (${TOTAL_SEC}s)"
  exit 0
else
  if [[ "${EXEC_EXIT}" -eq 0 && "${UPLOAD_FAILED}" == "true" ]]; then
    post_status "failure" "External CI (${JOB_NAME}) artifact publish failed (${TOTAL_SEC}s)" "${RELEASE_HTML_URL}"
    log_err "[result] failed (publish error, ${TOTAL_SEC}s)"
    exit 1
  fi
  post_status "failure" "External CI (${JOB_NAME}) failed (exit=${EXEC_EXIT}, ${TOTAL_SEC}s)" "${RELEASE_HTML_URL}"
  log_err "[result] failed (exit=${EXEC_EXIT}, ${TOTAL_SEC}s)"
  exit "${EXEC_EXIT}"
fi
