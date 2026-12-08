#!/bin/bash
#
# Copyright 2026 Red Hat Inc.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
set -euo pipefail

# Generate the preprovisioned RHEL EDPM NodeSet and Deployment CRs from the
# templates in templates/preprovisioned/.
#
# Usage: gen-preprovisioned-nodeset.sh <total_nodes> <ansible_user> <out_dir> [secrets ...]
#   total_nodes   number of edpm-compute-<N> nodes (IPs start at 192.168.122.100)
#   ansible_user  ansible SSH user on the nodes (edpm_compute injects the
#                 ansibleee key for root)
#   out_dir       directory to write nodeset.yaml and deployment.yaml into
#   secrets       optional secret names to reference in ansibleVarsFrom
#                 (e.g. subscription-manager redhat-registry); each is
#                 included independently

TOTAL_NODES=${1:?usage: gen-preprovisioned-nodeset.sh <total_nodes> <ansible_user> <out_dir> [secrets ...]}
ANSIBLE_USER=${2:?ansible_user required}
OUT_DIR=${3:?out_dir required}
shift 3
SECRETS="$*"

SCRIPTPATH="$( cd "$(dirname "$0")" >/dev/null 2>&1 ; pwd -P )"
TEMPLATES="$(realpath -e "$SCRIPTPATH/../templates/preprovisioned")"

mkdir -p "$OUT_DIR"

NODES=""
i=0
while [ "$i" -lt "$TOTAL_NODES" ]; do
    ip="192.168.122.$((100 + i))"
    NODES="${NODES}      edpm-compute-${i}:
        hostName: edpm-compute-${i}
        ansible:
          ansibleHost: ${ip}
        networks:
          - name: ctlplane
            subnetName: subnet1
            defaultRoute: true
            fixedIP: ${ip}
          - name: internalapi
            subnetName: subnet1
          - name: storage
            subnetName: subnet1
          - name: tenant
            subnetName: subnet1
"
    i=$((i + 1))
done

DATASOURCES=""
for secret in $SECRETS; do
    if [ -z "$DATASOURCES" ]; then
        DATASOURCES="      ansibleVarsFrom:
"
    fi
    if [ "$secret" = "subscription-manager" ]; then
        # edpm_bootstrap_command reads the org and activation key through
        # the subscription_manager_ prefixed vars.
        DATASOURCES="${DATASOURCES}        - prefix: subscription_manager_
          secretRef:
            name: ${secret}
"
    else
        DATASOURCES="${DATASOURCES}        - secretRef:
            name: ${secret}
"
    fi
done

# Repositories (RHOSO_REPOS, space-separated) and release (RHSM_RELEASE) are
# rendered into both rhc_repositories and the edpm_bootstrap_command repos.
# The bootstrap block is emitted only when the subscription-manager secret is
# referenced: without it the {{ subscription_manager_* }} vars are undefined
# and the nodes are expected to be registered already (deploy_rhoso_edpm_rhel).
RHC_RELEASE="${RHSM_RELEASE:-}"
RHC_REPOSITORIES=""
REPO_ENABLE_ARGS=""
for repo in ${RHOSO_REPOS:-}; do
    RHC_REPOSITORIES="${RHC_REPOSITORIES}          - {name: \"${repo}\", state: enabled}
"
    REPO_ENABLE_ARGS="${REPO_ENABLE_ARGS} --enable=${repo}"
done

BOOTSTRAP_COMMAND=""
for secret in $SECRETS; do
    if [ "$secret" = "subscription-manager" ]; then
        RELEASE_CMD=""
        if [ -n "$RHC_RELEASE" ]; then
            RELEASE_CMD="          subscription-manager release --set=${RHC_RELEASE}
"
        fi
        BOOTSTRAP_COMMAND="        edpm_bootstrap_command: |
          set -e
          subscription-manager identity || subscription-manager register --org {{ subscription_manager_org }} --activationkey {{ subscription_manager_activationkey }}
${RELEASE_CMD}          subscription-manager repos --disable=*
          subscription-manager repos${REPO_ENABLE_ARGS}
        edpm_bootstrap_release_version_package: []"
        if [ -n "$RHC_RELEASE" ]; then
            BOOTSTRAP_COMMAND="${BOOTSTRAP_COMMAND}
        rhc_release: ${RHC_RELEASE}"
        fi
        BOOTSTRAP_COMMAND="${BOOTSTRAP_COMMAND}
        rhc_repositories:
          - {name: \"*\", state: disabled}
${RHC_REPOSITORIES}"
    fi
done

# The j2 network template is embedded under edpm_network_config_template,
# indented to its YAML block level.
NETWORK_TEMPLATE="$(sed 's/^/          /' "$TEMPLATES/network_config_template.j2")"

awk -v nodes="$NODES" -v user="$ANSIBLE_USER" -v datasources="$DATASOURCES" \
    -v nettemplate="$NETWORK_TEMPLATE" -v bootstrap="$BOOTSTRAP_COMMAND" '
    { gsub(/\$\{NODES\}/, nodes);
      gsub(/\$\{ANSIBLE_USER\}/, user);
      gsub(/\$\{RH_DATASOURCES\}/, datasources);
      gsub(/\$\{BOOTSTRAP_COMMAND\}/, bootstrap);
      gsub(/\$\{NETWORK_TEMPLATE\}/, nettemplate);
      print }
' "$TEMPLATES/nodeset-template.yaml" > "$OUT_DIR/nodeset.yaml"

cp "$TEMPLATES/deployment.yaml" "$OUT_DIR/deployment.yaml"
echo "Generated $OUT_DIR/nodeset.yaml and $OUT_DIR/deployment.yaml"
