#!/usr/bin/env bash
# Acceptance check of the "examples" group on the lab GitLab: every claim is checked against the instance and the deploy server.
#
#   glab auth login --hostname gitlab.maresdemo.com        # once
#   scripts/verify-examples.sh
#
# Checks, with glab and curl (and ssh to the servers, as root, when your key is loaded):
#   - the group and its projects; the latest default-branch pipeline of each (success, or waiting at a manual production gate)
#   - staging and production environments in each project, and a successful last deployment where a pipeline deploys
#   - every application over HTTPS with certificate verification ON (no curl -k)
#   - the desktop release and its assets, the nightly schedule and a scheduled run, the Ansible pipeline
#   - the deploy server: systemd units, rootless Podman units, PostgreSQL, Caddy, SELinux enforcing, SELinux denials
#   - the runner's default image
#   - the Premium features (deployment approvals, merge request approvals, code owners, group templates), when a licence is active
# The check of the group's Custom project templates setting reads GitLab's database over ssh (read-only); it is skipped without ssh.
# Exit status 0 when nothing failed. SKIP lines are not failures: they say what could not be checked and why.
# shellcheck disable=SC2015 # "cond && pass || fail": pass never fails, so the fail branch runs only when cond is false
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${TF_DIR:-${HERE}/../infrastructure}"
HOST="${GITLAB_HOST:-gitlab.maresdemo.com}"
GROUP="${GROUP:-examples}"
export GITLAB_HOST="${HOST}"

PASS=0 FAIL=0 SKIP=0
pass() { PASS=$((PASS + 1)); printf '  ok    %s\n' "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  SKIP  %s\n' "$*"; }
section() { printf '\n%s\n' "$*"; }
api() { glab api --hostname "${HOST}" "$@" 2>/dev/null; }
enc() { printf '%s' "${GROUP}/$1" | sed 's#/#%2F#g'; }

# project path (below the group) | applications: "host-prefix:path" for staging and production | deploys through a pipeline?
PROJECTS=(ansible ci-templates dotnet-api dotnet-desktop dotnet-vendor dotnet-vendor-deploy java-systemd java-container php-apache
  nightly-scan templates/dotnet-webapp-template templates/dotnet-api-template)
DEPLOYING=(ansible dotnet-api dotnet-vendor-deploy java-systemd java-container php-apache dotnet-desktop)
# application | path that answers 200 | project that deploys it
APPS=(
  "dotnet-api|/api/info|dotnet-api"
  "dotnet-vendor|/api/version|dotnet-vendor-deploy"
  "java-systemd|/actuator/health|java-systemd"
  "java-container|/actuator/health|java-container"
  "php-apache|/info|php-apache"
)

DOMAIN="$(terraform -chdir="${TF_DIR}" output -raw examples_domain 2>/dev/null || echo examples.maresdemo.com)"

section "Group and projects"
if [ -n "$(api "groups/${GROUP}" | jq -r '.id // empty')" ]; then pass "group ${GROUP} exists on ${HOST}"; else fail "group ${GROUP} not found on ${HOST}"; exit 1; fi
for project in "${PROJECTS[@]}"; do
  if [ -n "$(api "projects/$(enc "${project}")" | jq -r '.id // empty')" ]; then pass "project ${project}"; else fail "project ${project} is missing"; fi
done

section "Pipelines (latest on the default branch)"
for project in "${PROJECTS[@]}"; do
  [ "${project}" = ci-templates ] && continue
  id="$(api "projects/$(enc "${project}")/pipelines?ref=main&per_page=1" | jq -r '.[0].id // empty')"
  if [ -z "${id}" ]; then fail "${project}: no pipeline on main"; continue; fi
  status="$(api "projects/$(enc "${project}")/pipelines/${id}" | jq -r .status)"
  failed="$(api "projects/$(enc "${project}")/pipelines/${id}/jobs?per_page=100" | jq -r '[.[] | select(.status == "failed" and (.allow_failure | not))] | length')"
  case "${status}" in
    success | manual) [ "${failed}" = 0 ] && pass "${project}: pipeline ${id} ${status}" || fail "${project}: pipeline ${id} ${status} but ${failed} job(s) failed" ;;
    *) fail "${project}: pipeline ${id} is ${status}" ;;
  esac
done

section "Environments and deployments"
for project in "${PROJECTS[@]}"; do
  [ "${project}" = ci-templates ] && continue
  names="$(api "projects/$(enc "${project}")/environments?per_page=100" | jq -r '.[].name' | sort | tr '\n' ' ')"
  case "${names}" in *"production"*"staging"*) pass "${project}: environments ${names}" ;; *) fail "${project}: needs staging and production, has: ${names:-none}" ;; esac
done
for project in "${DEPLOYING[@]}"; do
  [ "${project}" = dotnet-desktop ] && continue # publishes releases, see below
  for env in staging production; do
    status="$(api "projects/$(enc "${project}")/deployments?environment=${env}&order_by=created_at&sort=desc&per_page=1" | jq -r '.[0].status // "none"')"
    if [ "${status}" = success ]; then
      pass "${project}/${env}: last deployment succeeded"
    elif [ "${status}" = blocked ] && [ "${env}" = production ] \
      && [ "$(api "projects/$(enc "${project}")/protected_environments/production" | jq -r '[.approval_rules[]?] | length')" -ge 1 ]; then
      # not an error: a production deployment that waits for its approval is the control doing its job
      pass "${project}/${env}: a deployment is waiting for the approval of the required approver"
    else
      fail "${project}/${env}: last deployment is ${status}"
    fi
  done
done

section "Applications over HTTPS (certificate verified, no -k)"
for entry in "${APPS[@]}"; do
  IFS='|' read -r app path _ <<<"${entry}"
  for env in staging production; do
    url="https://${app}-${env}.${DOMAIN}${path}"
    result="$(curl -sS -m 20 -o /dev/null -w '%{http_code} %{ssl_verify_result}' "${url}" 2>&1)"
    [ "${result}" = "200 0" ] && pass "${url}" || fail "${url} -> ${result}"
  done
done

section "Releases, schedule, Ansible"
assets="$(api "projects/$(enc dotnet-desktop)/releases" | jq -r '[.[].assets.links[].name] | length')"
[ "${assets:-0}" -ge 5 ] && pass "dotnet-desktop: a GitLab Release with ${assets} assets (win, mac x2, linux, checksums)" || fail "dotnet-desktop: release assets: ${assets:-0}"
versions="$(api "projects/$(enc dotnet-desktop)/pipelines?ref=main&per_page=5" | jq -r '.[0].id')"
test_jobs="$(api "projects/$(enc dotnet-desktop)/pipelines/${versions}/jobs?per_page=100" | jq -r '[.[] | select(.name | startswith("test")) | .status] | join(",")')"
[ "${test_jobs}" = "success,success" ] && pass "dotnet-desktop: tests ran on .NET 9 and 10 (${test_jobs})" || fail "dotnet-desktop: test matrix: ${test_jobs}"
schedule="$(api "projects/$(enc nightly-scan)/pipeline_schedules" | jq -r '.[0] | "\(.cron) \(.active)"')"
[ "${schedule}" = "0 0 * * * true" ] && pass "nightly-scan: schedule at midnight, active" || fail "nightly-scan: schedule is '${schedule}'"
scheduled="$(api "projects/$(enc nightly-scan)/pipelines?source=schedule&per_page=1" | jq -r '.[0].status // "none"')"
[ "${scheduled}" = success ] && pass "nightly-scan: a scheduled pipeline ran and succeeded" || fail "nightly-scan: last scheduled pipeline: ${scheduled}"
tasks="$(api "projects/$(enc nightly-scan)/jobs?scope[]=success&per_page=30" | jq -r '[.[] | select(.name == "report: [production]")][0].id // empty')"
if [ -n "${tasks}" ]; then
  count="$(api "projects/$(enc nightly-scan)/jobs/${tasks}/artifacts/servicenow-tasks-production.json" | jq -r 'length')"
  [ "${count:-0}" -ge 1 ] && pass "nightly-scan: ${count} ServiceNow task(s) from findings with CVSS >= 9.0 (dry run)" || fail "nightly-scan: no task was produced"
else
  fail "nightly-scan: no successful production report job"
fi

section "Deploy server"
if ! command -v terraform >/dev/null 2>&1 || ! IPS="$(terraform -chdir="${TF_DIR}" output -json ip_addresses 2>/dev/null)"; then
  skip "terraform output is not available, server checks skipped"
else
  SSH_PORT="$(terraform -chdir="${TF_DIR}" output -raw ssh_port)"
  DEPLOY_IP="$(jq -r .deploy <<<"${IPS}")"
  RUNNER_IP="$(jq -r .runner <<<"${IPS}")"
  remote() { ssh -o BatchMode=yes -o ConnectTimeout=10 -p "${SSH_PORT}" "root@${DEPLOY_IP}" "$@" 2>/dev/null; }
  if remote true; then
    pass "ssh to the deploy server ($(remote 'grep PRETTY_NAME /etc/os-release | cut -d= -f2 | tr -d \"'))"
    [ "$(remote getenforce)" = Enforcing ] && pass "SELinux is enforcing" || fail "SELinux is not enforcing"
    for unit in caddy docker postgresql; do
      [ "$(remote systemctl is-active "${unit}")" = active ] && pass "${unit} is active" || fail "${unit} is not active"
    done
    for env in staging production; do
      for unit in dotnet-api java-systemd java-container php-apache; do
        [ "$(remote systemctl is-active "${unit}-${env}")" = active ] && pass "${unit}-${env}.service is active" || fail "${unit}-${env}.service is not active"
      done
      state="$(remote "runuser -u svc-dotnet -- env XDG_RUNTIME_DIR=/run/user/\$(id -u svc-dotnet) systemctl --user is-active dotnet-vendor-${env}")"
      [ "${state}" = active ] && pass "dotnet-vendor-${env}.service (Podman Quadlet, rootless) is active" || fail "dotnet-vendor-${env}.service is ${state:-unknown}"
    done
    denials="$(remote "ausearch -m AVC,USER_AVC -ts today 2>/dev/null | grep -c denied" || true)"
    [ "${denials:-0}" = 0 ] && pass "no SELinux denials today" || fail "${denials} SELinux denial(s) today (ausearch -m AVC -ts today)"
  else
    skip "cannot ssh to the deploy server (is your key loaded?), server checks skipped"
  fi
  image="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -p "${SSH_PORT}" "root@${RUNNER_IP}" "grep -m1 '    image = ' /etc/gitlab-runner/config.toml" 2>/dev/null | sed 's/.*= *//; s/"//g')"
  [ "${image}" = "rockylinux/rockylinux:10" ] && pass "runner default image is ${image}" || fail "runner default image is '${image:-unknown}'"
fi

section "Premium features"
licence="$(api license | jq -r '.plan // empty')"
if [ -z "${licence}" ]; then
  skip "no licence is active on the instance: deployment approvals, merge request approvals, code owners and group templates are Premium features"
else
  pass "licence active (${licence})"
  for project in dotnet-api java-systemd java-container php-apache dotnet-vendor-deploy ansible; do
    rules="$(api "projects/$(enc "${project}")/protected_environments/production" | jq -r '[.approval_rules[]?] | length')"
    [ "${rules:-0}" -ge 1 ] && pass "${project}: production is a protected environment with ${rules} approval rule(s)" || fail "${project}: production has no deployment approval rule"
  done
  codeowner="$(api "projects/$(enc dotnet-vendor-deploy)/protected_branches/main" | jq -r '.code_owner_approval_required')"
  [ "${codeowner}" = true ] && pass "dotnet-vendor-deploy: main requires code owner approval" || fail "dotnet-vendor-deploy: code owner approval is not required on main"
  pushes="$(api "projects/$(enc dotnet-vendor-deploy)/protected_branches/main" | jq -r '[.push_access_levels[].access_level] | join(",")')"
  [ "${pushes}" = 0 ] && pass "dotnet-vendor-deploy: nobody can push to main (merge requests only)" || fail "dotnet-vendor-deploy: push access levels on main: ${pushes}"
  mr_state="$(api "projects/$(enc dotnet-vendor-deploy)/merge_requests?state=opened&per_page=1" | jq -r '.[0] | "\(.iid // "none") \(.detailed_merge_status // "none")"')"
  case "${mr_state}" in
    none*) skip "dotnet-vendor-deploy: no open merge request to inspect" ;;
    *not_approved*) pass "dotnet-vendor-deploy: merge request !${mr_state%% *} cannot be merged until the code owner approves" ;;
    *mergeable*)
      # mergeable is right once the code owner rule is approved; it is wrong without that approval
      owner_rule="$(api "projects/$(enc dotnet-vendor-deploy)/merge_requests/${mr_state%% *}/approval_state" \
        | jq -r '[.rules[] | select(.rule_type == "code_owner")] | if length == 0 then "none" elif all(.approved) then "approved" else "open" end')"
      if [ "${owner_rule}" = approved ]; then
        pass "dotnet-vendor-deploy: merge request !${mr_state%% *} is mergeable because its code owner rule is approved"
      else
        fail "dotnet-vendor-deploy: merge request !${mr_state%% *} is mergeable but its code owner rule is '${owner_rule}'"
      fi
      ;;
    *) fail "dotnet-vendor-deploy: merge request !${mr_state%% *} is '${mr_state#* }' (expected not_approved or approved and mergeable)" ;;
  esac
  # "Custom project templates" makes the projects of a subgroup selectable as templates: either for this group only (Group >
  # Settings > General) or for the whole instance (Admin Area > Settings > Templates). It is not the "Templates" repository for
  # file templates (file_template_project_id). In 19.5 the REST API does not report it (the group field stays null), and
  # creating a project from a template works without it, so neither the API nor a trial run proves anything. The stored values
  # are read from GitLab itself (read-only, over ssh to the GitLab VM).
  wanted="$(api "groups/${GROUP}%2Ftemplates" | jq -r '.id // empty')"
  gitlab_ip="$(jq -r '.gitlab // empty' <<<"${IPS:-}" 2>/dev/null)"
  stored=""
  if [ -n "${gitlab_ip}" ]; then
    stored="$(ssh -o BatchMode=yes -o ConnectTimeout=10 -p "${SSH_PORT}" "root@${gitlab_ip}" \
      "podman exec gitlab gitlab-rails runner 'puts [Group.find_by_full_path(%q(${GROUP})).namespace_template_setting&.custom_project_templates_group_id.inspect, ApplicationSetting.current.custom_project_templates_group_id.inspect].join(%q( ))'" 2>/dev/null | tail -n 1)"
  fi
  group_level="${stored% *}"
  instance_level="${stored#* }"
  if [ -z "${stored}" ]; then
    skip "group ${GROUP}: cannot read the stored 'Custom project templates' setting (no ssh to the GitLab VM)"
  elif [ "${group_level}" = "${wanted}" ]; then
    pass "group ${GROUP}: Custom project templates (group level) is the subgroup ${GROUP}/templates (${wanted})"
  elif [ "${instance_level}" = "${wanted}" ]; then
    pass "instance: Custom project templates (Admin Area > Settings > Templates) is the group ${GROUP}/templates (${wanted})"
  else
    fail "Custom project templates is not ${GROUP}/templates (${wanted}): group level ${group_level}, instance level ${instance_level}"
  fi
fi

printf '\n%d passed, %d failed, %d skipped\n' "${PASS}" "${FAIL}" "${SKIP}"
[ "${FAIL}" = 0 ]
