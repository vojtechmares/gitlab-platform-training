#!/usr/bin/env bash
# Create and configure the "examples" group on the lab GitLab with the GitLab CLI (glab). Safe to run again: what exists is compared first and
# only changed when it differs (protections and approval rules are never deleted and re-created when they already match).
#
#   glab auth login --hostname gitlab.maresdemo.com        # once, as the administrator
#   export SECRETS_FILE=path/to/secrets.env                 # DB_PASSWORD_<APP>_<ENV>=... (created when missing)
#   scripts/setup-examples-group.sh
#
# What it does
#   - the group "examples", the subgroup "examples/templates" and every project of the examples
#   - group CI/CD variables: where and how to deploy (host, port, user, known hosts, SSH key, domain)
#   - per-project CI/CD variables the projects need (database passwords, scoped per environment)
#
# Reads the deploy host and the keys from "terraform output" (infrastructure/). It never prints a secret.
# Every glab call names the instance explicitly: a call without --hostname / -R goes to the default host,
# which on a laptop with several GitLab accounts is not necessarily the lab.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${TF_DIR:-${HERE}/../infrastructure}"
HOST="${GITLAB_HOST:-gitlab.maresdemo.com}"
GROUP="${GROUP:-examples}"
: "${SECRETS_FILE:?path of the secrets file (created when it does not exist)}"
export GITLAB_HOST="${HOST}"

log() { printf '==> %s\n' "$*" >&2; }
api() { glab api --hostname "${HOST}" "$@"; }
tf() { terraform -chdir="${TF_DIR}" output "$@"; }
# "glab variable set" creates and fails when the variable exists; "update" changes only what it is given. Try both.
upsert_variable() { glab variable set "$@" >/dev/null 2>&1 || glab variable update "$@" >/dev/null; }
set_group_var() { upsert_variable "$@" --group "${GROUP}"; }
set_project_var() { local project="$1"; shift; upsert_variable "$@" --repo "${HOST}/${GROUP}/${project}"; }

# --- group, subgroup, projects -----------------------------------------------------------------------------------
ensure_group() {
  local id
  id="$(api "groups/${GROUP}" 2>/dev/null | jq -r '.id // empty' || true)"
  if [ -z "${id}" ]; then
    id="$(api -X POST groups -f "name=${GROUP}" -f "path=${GROUP}" -f visibility=internal \
      -f description="CI/CD example projects and deployment demos" | jq -r .id)"
    log "created group ${GROUP} (${id})"
  fi
  GROUP_ID="${id}"
}

ensure_subgroup() { # ensure_subgroup path name
  local path="$1" name="$2" id
  id="$(api "groups/${GROUP}%2F${path}" 2>/dev/null | jq -r '.id // empty' || true)"
  if [ -z "${id}" ]; then
    id="$(api -X POST groups -f "name=${name}" -f "path=${path}" -F "parent_id=${GROUP_ID}" -f visibility=internal | jq -r .id)"
    log "created subgroup ${GROUP}/${path} (${id})"
  fi
  echo "${id}"
}

ensure_project() { # ensure_project namespace_id path "description"
  local ns="$1" path="$2" description="$3" full id
  full="$(api "groups/${ns}" | jq -r .full_path)/${path}"
  id="$(api "projects/${full//\//%2F}" 2>/dev/null | jq -r '.id // empty' || true)"
  if [ -z "${id}" ]; then
    api -X POST projects -f "name=${path}" -f "path=${path}" -F "namespace_id=${ns}" -f visibility=internal \
      -f "description=${description}" >/dev/null
    log "created project ${full}"
  fi
}

# --- variables ---------------------------------------------------------------------------------------------------
configure_group_variables() {
  log "group variables"
  set_group_var EXAMPLES_DOMAIN --value "$(tf -raw examples_domain)" --description "Parent domain of the example applications (<app>-<env>.<this>)"
  set_group_var DEPLOY_HOST --value "$(tf -json deploy_target | jq -r .host)" --description "Deploy server"
  set_group_var DEPLOY_SSH_PORT --value "$(tf -json deploy_target | jq -r .ssh_port)" --description "SSH port of the deploy server"
  set_group_var DEPLOY_USER --value "$(tf -json deploy_target | jq -r .user)" --description "SSH user of the pipelines"
  set_group_var SSH_KNOWN_HOSTS --value "$(ssh-keyscan -T 15 -p "$(tf -json deploy_target | jq -r .ssh_port)" "$(tf -json deploy_target | jq -r .host)" 2>/dev/null)" \
    --description "Host keys of the deploy server"
  # A File variable: the job gets the path of a temporary file. The trailing newline matters to ssh, and $(...) strips it.
  set_group_var SSH_PRIVATE_KEY --type file --protected --value "$(tf -raw deploy_ssh_private_key)"$'\n' \
    --description "Private key of the deploy user (protected: only protected branches and tags)"
}

configure_database_variables() { # DB passwords of the applications that talk to PostgreSQL, one value per environment scope
  local project="$1" app="$2" env upper value
  for env in staging production; do
    upper="$(tr '[:lower:]' '[:upper:]' <<<"${env}")"
    value="$(grep -E "^DB_PASSWORD_${app}_${upper}=" "${SECRETS_FILE}" | cut -d= -f2-)"
    [ -n "${value}" ] || { echo "missing DB_PASSWORD_${app}_${upper} in ${SECRETS_FILE}" >&2; exit 1; }
    set_project_var "${project}" DB_PASSWORD --value "${value}" --scope "${env}" --masked --protected \
      --description "Password of the database role of ${project} in ${env}"
  done
}

# A deploy token named exactly "gitlab-deploy-token" is exposed to every job of the project as CI_DEPLOY_USER and
# CI_DEPLOY_PASSWORD. The pipelines use it to log in to the registry on the deploy server (read_registry only).
ensure_deploy_token() { # ensure_deploy_token project
  local project="$1" id
  id="$(api "projects/${GROUP}%2F${project}/deploy_tokens" | jq -r '.[] | select(.name == "gitlab-deploy-token" and (.revoked | not) and (.expired | not)) | .id' | head -n 1)"
  if [ -z "${id}" ]; then
    api -X POST "projects/${GROUP}%2F${project}/deploy_tokens" -f name=gitlab-deploy-token -F 'scopes=["read_registry"]' >/dev/null
    log "created the deploy token of ${project}"
  fi
}

# Every project has a staging and a production environment, whether or not a pipeline has deployed anything yet
# (a template or a source repository would otherwise have none). Pipelines reuse these by name.
ensure_environments() { # ensure_environments project-path
  local project="$1" existing name tier
  existing="$(api "projects/${project//\//%2F}/environments?per_page=100" | jq -r '.[].name')"
  for name in staging production; do
    grep -qx "${name}" <<<"${existing}" && continue
    tier="${name}"
    api -X POST "projects/${project//\//%2F}/environments" -f "name=${name}" -f "tier=${tier}" >/dev/null
    log "created the environment ${name} of ${project}"
  done
}

# The deploy repository pulls the vendor's images: it needs a read-only token of the vendor project. A token's value is
# shown once, at creation, so when the deploy repository has no copy of it yet, a new token replaces the old one.
ensure_vendor_registry_access() {
  local deploy="dotnet-vendor-deploy" vendor="dotnet-vendor" name="dotnet-vendor-deploy-pipeline" have old response
  have="$(api "projects/${GROUP}%2F${deploy}/variables" | jq -r '.[] | select(.key == "VENDOR_REGISTRY_TOKEN") | .key')"
  [ -z "${have}" ] || return 0
  old="$(api "projects/${GROUP}%2F${vendor}/deploy_tokens" | jq -r --arg n "${name}" '.[] | select(.name == $n) | .id')"
  for id in ${old}; do api -X DELETE "projects/${GROUP}%2F${vendor}/deploy_tokens/${id}" >/dev/null; done
  response="$(api -X POST "projects/${GROUP}%2F${vendor}/deploy_tokens" -f "name=${name}" -F 'scopes=["read_registry"]')"
  set_project_var "${deploy}" VENDOR_REGISTRY_USER --value "$(jq -r .username <<<"${response}")" \
    --description "Username of the vendor project's read-only deploy token"
  set_project_var "${deploy}" VENDOR_REGISTRY_TOKEN --value "$(jq -r .token <<<"${response}")" --masked --protected \
    --description "Read-only deploy token (read_registry) of the dotnet-vendor project"
  log "created the vendor registry token for ${deploy}"
}

# The nightly scan pulls the deployed images from the registries of several projects: a read-only deploy token of the whole group.
# As with every token, its value is shown once, so a new one replaces the old one when the project has no copy.
ensure_scan_registry_access() {
  local project="nightly-scan" name="nightly-scan" have old response
  have="$(api "projects/${GROUP}%2F${project}/variables" | jq -r '.[] | select(.key == "SCAN_REGISTRY_TOKEN") | .key')"
  [ -z "${have}" ] || return 0
  old="$(api "groups/${GROUP}/deploy_tokens" | jq -r --arg n "${name}" '.[] | select(.name == $n) | .id')"
  for id in ${old}; do api -X DELETE "groups/${GROUP}/deploy_tokens/${id}" >/dev/null; done
  response="$(api -X POST "groups/${GROUP}/deploy_tokens" -f "name=${name}" -F 'scopes=["read_registry"]')"
  set_project_var "${project}" SCAN_REGISTRY_USER --value "$(jq -r .username <<<"${response}")" --description "Username of the group deploy token (read_registry)"
  set_project_var "${project}" SCAN_REGISTRY_TOKEN --value "$(jq -r .token <<<"${response}")" --masked --description "Group deploy token (read_registry) to scan the deployed images"
  log "created the group deploy token for ${project}"
}

# The scan runs every night at midnight (Prague time) on the default branch
ensure_nightly_schedule() {
  local project="nightly-scan" description="Nightly vulnerability scan" id
  id="$(api "projects/${GROUP}%2F${project}/pipeline_schedules" | jq -r --arg d "${description}" '.[] | select(.description == $d) | .id' | head -n 1)"
  if [ -z "${id}" ]; then
    api -X POST "projects/${GROUP}%2F${project}/pipeline_schedules" -f "description=${description}" -f ref=main \
      -f "cron=0 0 * * *" -f cron_timezone=Prague -F active=true >/dev/null
    log "created the nightly schedule of ${project}"
  fi
}

# --- Premium and Ultimate features (only when the instance has a licence) ---------------------------------------------
APPROVER="${APPROVER:-vojtech.mares}"        # the required approver of deployments and of changes to the deploy repository
DEMO_USER="${DEMO_USER:-demo.developer}"     # a second person, so that approvals can really be demonstrated

user_id() { api "users?username=$1" | jq -r '.[0].id // empty'; }

# A developer who is not the approver: the author of merge requests and the one who starts a production deployment.
# GitLab does not let you approve your own merge request or your own deployment.
ensure_demo_user() {
  local id password
  id="$(user_id "${DEMO_USER}")"
  if [ -z "${id}" ]; then
    # printf, as in seed-training-data.sh: a pipeline ending in "head" gets SIGPIPE from "tr", which pipefail turns into an error
    password="$(printf '%s-%s' "$(LC_ALL=C tr -dc 'A-HJ-NP-Za-km-z2-9' </dev/urandom | head -c 16)" "$(LC_ALL=C tr -dc '2-9' </dev/urandom | head -c 3)")"
    id="$(api -X POST users -f "username=${DEMO_USER}" -f "name=Demo Developer" -f "email=${DEMO_USER}@examples.invalid" \
      -f "password=${password}" -F skip_confirmation=true -F projects_limit=10 | jq -r .id)"
    log "created the user ${DEMO_USER}"
    if [ -n "${ACCOUNTS_FILE:-}" ]; then printf '%s | %s | Developer in the examples group (second actor for approvals)\n' "${DEMO_USER}" "${password}" >>"${ACCOUNTS_FILE}"; fi
  fi
  api "groups/${GROUP_ID}/members/${id}" >/dev/null 2>&1 || api -X POST "groups/${GROUP_ID}/members" -F "user_id=${id}" -F access_level=30 >/dev/null
}

# Existing protections are compared with the wanted ones first and left alone when they match: deleting and re-creating
# them would leave a window with no protection and throw away the approval rules (and the approvals given under them).
production_is_protected() { # production_is_protected project -> 0 when the wanted rule is the only one
  local approver
  approver="$(user_id "${APPROVER}")"
  api "projects/${GROUP}%2F${1}/protected_environments/production" | jq -e --argjson a "${approver}" \
    '([.deploy_access_levels[].access_level] == [30]) and ((.approval_rules | length) == 1) and ([.approval_rules[] | select(.user_id == $a and .required_approvals == 1)] | length == 1)' >/dev/null 2>&1
}

main_is_protected_as() { # main_is_protected_as project push merge code_owner_approval(true|false) -> 0 when it matches
  api "projects/${GROUP}%2F${1}/protected_branches/main" | jq -e --argjson push "$2" --argjson merge "$3" --argjson co "$4" \
    '([.push_access_levels[].access_level] == [$push]) and ([.merge_access_levels[].access_level] == [$merge]) and (.code_owner_approval_required == $co)' >/dev/null 2>&1
}

# Deployment approvals: "production" is a protected environment. Developers may start a deployment; it waits until the
# approver has approved it. (The user who starts a deployment cannot approve it.)
protect_production() { # protect_production project
  local project="$1" approver body
  if production_is_protected "${project}"; then
    log "production of ${project}: already needs the approval of ${APPROVER}"
    return 0
  fi
  approver="$(user_id "${APPROVER}")"
  body="$(jq -n --argjson approver "${approver}" '{name: "production", deploy_access_levels: [{access_level: 30}], approval_rules: [{user_id: $approver, required_approvals: 1}]}')"
  api -X DELETE "projects/${GROUP}%2F${project}/protected_environments/production" >/dev/null 2>&1 || true
  api -X POST "projects/${GROUP}%2F${project}/protected_environments" -H "Content-Type: application/json" --input - <<<"${body}" >/dev/null
  log "production of ${project} now needs the approval of ${APPROVER}"
}

# Developers may merge to main (a merge request still needs its approval) and therefore start jobs of the main pipeline,
# which is what lets a developer start a production deployment that then waits for the approver. Only Maintainers push.
developers_merge_to_main() { # developers_merge_to_main project
  local project="$1"
  main_is_protected_as "${project}" 40 30 false && return 0
  api -X DELETE "projects/${GROUP}%2F${project}/protected_branches/main" >/dev/null 2>&1 || true
  api -X POST "projects/${GROUP}%2F${project}/protected_branches" -f name=main -F push_access_level=40 -F merge_access_level=30 >/dev/null
}

# Merge request approvals. For every application one approval from the approver is required and the author cannot approve.
require_approval() { # require_approval project
  local project="$1" approver
  approver="$(user_id "${APPROVER}")"
  api -X POST "projects/${GROUP}%2F${project}/approvals" -F merge_requests_author_approval=false \
    -F disable_overriding_approvers_per_merge_request=true -F reset_approvals_on_push=true >/dev/null
  if [ -z "$(api "projects/${GROUP}%2F${project}/approval_rules" | jq -r '.[] | select(.name == "Review") | .id')" ]; then
    api -X POST "projects/${GROUP}%2F${project}/approval_rules" -f name=Review -F approvals_required=1 -F "user_ids=[${approver}]" >/dev/null
  fi
  log "merge requests of ${project} need 1 approval from ${APPROVER}"
}

# The deploy repository is locked down: nobody pushes to main, every change is a merge request, and CODEOWNERS
# (.gitlab/CODEOWNERS) names the required approver.
lock_down_deploy_repository() {
  local project="dotnet-vendor-deploy"
  if ! main_is_protected_as "${project}" 0 30 true; then
    api -X DELETE "projects/${GROUP}%2F${project}/protected_branches/main" >/dev/null 2>&1 || true
    api -X POST "projects/${GROUP}%2F${project}/protected_branches" -f name=main -F push_access_level=0 -F merge_access_level=30 \
      -F code_owner_approval_required=true >/dev/null
  fi
  # A plain approval rule as well as CODEOWNERS: it applies to a merge request the moment it exists, whereas GitLab adds the
  # code owner rules a little later (a new merge request briefly showed "0 approvals required"). Either one alone blocks the merge.
  require_approval "${project}"
  log "main of ${project}: merge requests only, code owner approval required"
}

# The projects of examples/templates become the project templates of the group (Premium). In 19.5 this setting has no API:
# "PUT /groups/:id" ignores custom_project_templates_group_id without an error. It is one click in the UI, so the script
# checks whether it is set and tells you where to do it when it is not.
check_templates() {
  local templates current
  templates="$(api "groups/${GROUP}%2Ftemplates" | jq -r .id)"
  current="$(api "groups/${GROUP_ID}" | jq -r '.custom_project_templates_group_id // empty')"
  if [ "${current}" = "${templates}" ]; then
    log "projects of ${GROUP}/templates are the project templates of ${GROUP}"
  else
    log "MANUAL STEP: ${HOST}/groups/${GROUP}/-/edit > Custom project templates > choose the subgroup 'templates' (id ${templates}) > Save changes"
  fi
}

configure_premium() {
  if [ -z "$(api license | jq -r '.plan // empty')" ]; then
    log "no licence on the instance: skipping approvals and templates (they are Premium features)"
    return 0
  fi
  ensure_demo_user
  for project in ansible dotnet-api dotnet-desktop dotnet-vendor-deploy java-systemd java-container php-apache; do protect_production "${project}"; done
  for project in ansible dotnet-api java-systemd java-container php-apache dotnet-desktop; do
    require_approval "${project}"
    developers_merge_to_main "${project}"
  done
  lock_down_deploy_repository
  check_templates
}

main() {
  ensure_group
  local templates
  templates="$(ensure_subgroup templates "Templates")"

  ensure_project "${GROUP_ID}" ci-templates "Shared pipeline snippets of the examples group"
  ensure_project "${GROUP_ID}" ansible "Configuration management of the deploy server (Rocky Linux), run from a pipeline"
  ensure_project "${GROUP_ID}" dotnet-api ".NET REST API with Swagger, deployed as a container with docker run"
  ensure_project "${GROUP_ID}" dotnet-desktop ".NET desktop app for Windows, macOS and Linux with GitLab Releases"
  ensure_project "${GROUP_ID}" dotnet-vendor "Vendor-delivered .NET web server (source repository)"
  ensure_project "${GROUP_ID}" dotnet-vendor-deploy "In-house deployment repository of dotnet-vendor (Podman Quadlets, approvals via CODEOWNERS)"
  ensure_project "${GROUP_ID}" java-systemd "Spring Boot deployed as a systemd unit (rsync, symlink)"
  ensure_project "${GROUP_ID}" java-container "Spring Boot deployed as a container run by a hand-written systemd unit"
  ensure_project "${GROUP_ID}" php-apache "PHP 8.5 on Apache, release directories and a maintenance page"
  ensure_project "${GROUP_ID}" nightly-scan "Scheduled Trivy scan that opens ServiceNow tasks for critical findings"
  ensure_project "${templates}" dotnet-webapp-template "Template: ASP.NET Core web application"
  ensure_project "${templates}" dotnet-api-template "Template: ASP.NET Core REST API with Swagger"

  configure_group_variables
  configure_database_variables dotnet-api DOTNET_API
  configure_database_variables java-systemd JAVA_SYSTEMD
  configure_database_variables java-container JAVA_CONTAINER
  ensure_deploy_token dotnet-api
  ensure_deploy_token dotnet-vendor-deploy
  ensure_deploy_token java-container
  ensure_vendor_registry_access
  ensure_scan_registry_access
  ensure_nightly_schedule
  for project in ansible dotnet-api dotnet-desktop dotnet-vendor dotnet-vendor-deploy java-systemd java-container php-apache nightly-scan \
    templates/dotnet-webapp-template templates/dotnet-api-template; do
    ensure_environments "${GROUP}/${project}"
  done
  configure_premium
  log "done"
}

# run main only when executed, so the functions can be sourced and tested
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
