# Makefile for a RHOSO lab deployment on a single host (CRC + EDPM VMs).
#
# This is a wrapper of:
#   - OpenShift via CRC (pinned version, OpenShift 4.20.5)
#     https://github.com/openstack-k8s-operators/install_yamls.git (devsetup)
#   - RHOSO control plane with Cinder (LVM/nvme-tcp) + Swift-backed
#     cinderBackup, from the cinder-operator sample chain:
#     https://github.com/openstack-k8s-operators/cinder-operator/config/samples/backends/lvm/nvme-tcp
#   - EDPM dataplane as libvirt VMs (install_yamls devsetup)
#
# Multi-instance mode (multiple isolated RHOSO instances on one host) wraps
# multi-rhoso instead; see MULTI_RHOSO.md:
#   https://github.com/rhos-vaf/multi-rhoso

# ============================================================================
# CONFIGURATION VARIABLES
# ============================================================================
# Configuration can be provided via:
# 1. Environment variables: export PULL_SECRET=~/pull-secret
# 2. Command-line parameters: make deploy_openstack_k8s_controlplane PULL_SECRET=~/pull-secret

# Pull secret (https://console.redhat.com/openshift/create/local)
PULL_SECRET ?= $(HOME)/pull-secret

# OpenStack control plane namespace (single-instance default: openstack;
# multi-rhoso instances use their own, e.g. rhoso1)
NAMESPACE ?= openstack

# CRC / OpenShift version pinning: CRC 2.57.0 ships OpenShift 4.20.5.
# NOTE: install_yamls' crc-setup.sh only downloads the CRC binary when 'crc'
# is NOT already in PATH, so this Makefile removes a mismatched binary before
# running 'make crc' (see ensure_crc_binary).
CRC_VERSION ?= 2.57.0
CRC_CPUS ?= 12
CRC_RAM ?= 25600
CRC_DISK ?= 100

# EDPM nodes
EDPM_TOTAL_NODES ?= 2
# EDPM VM resources (install_yamls defaults: 8 vCPUs / 20 GiB / 70 GB)
EDPM_CPUS ?= 8
EDPM_RAM ?= 20
EDPM_DISK ?= 70
# EDPM node OS: CentOS Stream version; empty = install_yamls default
# (currently 10). Set to 9 to match the CentOS Stream 9 podified repos.
CENTOS_STREAM_VERSION ?=

# Use the productized operator (RHOSO) from the redhat-operators catalog
# instead of the quay.io community index. For the productized control plane,
# EDPM nodes must be RHEL 9.2/9.4/9.6 preprovisioned nodes
# (deploy_rhoso_edpm_compute / deploy_rhoso_dataplane).
REDHAT_OPERATORS ?= false

# RHEL EDPM compute nodes (deploy_rhoso_edpm_compute): build a RHEL qcow2 via
# the hosted Red Hat Image Builder API and create preprovisioned EDPM VMs.
# Offline token from https://access.redhat.com/management/api/new
REDHAT_OFFLINE_TOKEN ?=
RHEL_IMAGE_DISTRIBUTION ?= rhel-9.6
# Compose poll: retries * delay must stay under the ~15 min token life.
RHEL_IMAGE_BUILD_RETRIES ?= 40
RHEL_IMAGE_BUILD_DELAY ?= 20
# Private dir staging the built image before the VMs use it.
RHEL_IMAGE_CACHE_DIR ?= $(HOME)/.cache/rhoso-lab
# RHSM registration of the VMs; skipped when the activation key is empty.
RHSM_ORG ?=
RHSM_ACTIVATION_KEY ?=
# Ansible SSH user on the RHEL nodes (edpm_compute injects the ansibleee
# key for root).
EDPM_ANSIBLE_USER ?= root
# registry.redhat.io credentials for the redhat-registry secret; when empty,
# extracted from the pull secret.
REDHAT_REGISTRY_USERNAME ?=
REDHAT_REGISTRY_PASSWORD ?=
# RHEL release pin for RHSM, derived from RHEL_IMAGE_DISTRIBUTION. The
# distribution is dotted for rhel-9.6 and above but drops the dot below it
# (rhel-95), so set this manually and quoted for 9.5 and below (e.g. "9.4").
RHSM_RELEASE ?= $(patsubst rhel-%,%,$(RHEL_IMAGE_DISTRIBUTION))
# Repositories enabled on the RHEL EDPM nodes (rhc_repositories in the
# NodeSet and subscription-manager in edpm_bootstrap_command). EUS repos
# pair with the RHSM_RELEASE pin and need an EUS subscription.
RHOSO_REPOS ?= rhel-9-for-x86_64-baseos-eus-rpms rhel-9-for-x86_64-appstream-eus-rpms \
	rhel-9-for-x86_64-highavailability-eus-rpms fast-datapath-for-rhel-9-x86_64-rpms \
	rhoso-18.0-for-rhel-9-x86_64-rpms rhceph-7-tools-for-rhel-9-x86_64-rpms

# Timeouts
DATAPLANE_WAIT_TIMEOUT ?= 2h
CTRLPLANE_WAIT_TIMEOUT ?= 30m

# Internal paths
INSTALL_YAMLS_REPO ?= https://github.com/openstack-k8s-operators/install_yamls.git
INSTALL_YAMLS_BRANCH ?= main
INSTALL_YAMLS_DIR ?= out/install_yamls
LAB_OUTPUT_DIR ?= out
unexport LAB_OUTPUT_DIR
OPENSHIFT_CLIENT ?= $(shell which oc 2>/dev/null || echo $(HOME)/bin/oc)
OPENSHIFT_INSTALL ?= $(shell which openshift-install 2>/dev/null || echo $(HOME)/bin/openshift-install)
OPENSHIFT_RELEASE ?= stable-4.20

# Multi-instance mode: multi-rhoso checkout and instance selection.
# multi-rhoso provides the shared tooling targets (prerequisites,
# ensure_openshift_client, ensure_openshift_install) and the deployment
# targets (openshift, infrastructure, instance, clean-*) that this Makefile
# delegates to.
MULTI_RHOSO_REPO ?= https://github.com/rhos-vaf/multi-rhoso.git
MULTI_RHOSO_BRANCH ?= main
MULTI_RHOSO_DIR ?= out/multi-rhoso
# Instance configuration for multi-rhoso-instance / multi-rhoso-clean-instance:
# path to the instance config file. Example configurations live in
# config/multi-rhoso/; copy one to *.local.sh to customize it.
MULTI_RHOSO_INSTANCE_CONFIG ?=

# ============================================================================
# VALIDATION
# ============================================================================

.PHONY: check-var-%
# Generic required-variable guard. Variable-specific blocks must come
# BEFORE the generic empty check: they emit their own hint on the unset
# case, which the generic check would exit before reaching.
check-var-%:
	@if [ "$*" = "MULTI_RHOSO_INSTANCE_CONFIG" ] && [ ! -f "$($(*))" ]; then \
		echo "Error: MULTI_RHOSO_INSTANCE_CONFIG file not found: $($(*))"; \
		echo "Hint: example configurations are in config/multi-rhoso/"; \
		echo "      e.g. MULTI_RHOSO_INSTANCE_CONFIG=config/multi-rhoso/rhoso1.example.sh"; \
		exit 1; \
	fi
	@if [ -z "$($(*))" ]; then \
		echo "Error: $* is required but not set"; \
		exit 1; \
	fi
	@if [ "$*" = "PULL_SECRET" ] && [ ! -f "$($(*))" ]; then \
		echo "Error: PULL_SECRET file not found: $($(*))"; \
		echo "Hint: download it from https://console.redhat.com/openshift/create/local"; \
		echo "      or point PULL_SECRET at an existing file (default: ~/pull-secret)"; \
		exit 1; \
	fi

# ============================================================================
# HELP
# ============================================================================

.PHONY: help
help:
	@echo ""
	@echo "RHOSO Lab Deployment"
	@echo ""
	@echo "Prerequisites:"
	@echo "  Download pull secret: https://console.redhat.com/openshift/create/local"
	@echo ""
	@echo "Usage:"
	@echo "  make <target>"
	@echo ""
	@echo "Targets:"
	@printf "\033[1m1. OpenShift (CRC)\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" openshift "Deploy OpenShift (CRC) + dev tools (via multi-rhoso)"
	@printf "\n\033[1m2. Deploy\033[0m\n"
	@printf "  \033[2mcommunity: openstack-k8s-operators\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" deploy_openstack_k8s_controlplane "Deploy OpenStack operators + control plane with Cinder LVM and Swift backup"
	@printf "  \033[36m%-35s\033[0m %s\n" deploy_openstack_k8s_dataplane "Deploy EDPM compute VMs (CentOS Stream) and provision the dataplane"
	@printf "\n  \033[2mproductized: RHOSO\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" deploy_rhoso_controlplane "Deploy the productized (RHOSO) control plane from the redhat-operators catalog"
	@printf "  \033[36m%-35s\033[0m %s\n" deploy_rhoso_dataplane "Deploy the dataplane on the preprovisioned RHEL EDPM nodes"
	@printf "\n  \033[2mmulti-instance: multi-rhoso\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" multi-rhoso-infrastructure "Deploy shared infrastructure: operators, MetalLB, NMState, cinder MachineConfigs"
	@printf "  \033[36m%-35s\033[0m %s\n" multi-rhoso-instance "Deploy the multi-rhoso instance defined by MULTI_RHOSO_INSTANCE_CONFIG"
	@printf "\n\033[1m3. Verify\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" verify_openstack_controlplane "Verify CRC version, OpenShift version and control plane readiness"
	@printf "  \033[36m%-35s\033[0m %s\n" verify_openstack_dataplane "Verify dataplane deployment, nova computes, hypervisors and cinder services"
	@printf "\n\033[1m4. OpenStack\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" setup_openstack_clouds "Configure the local OpenStack CLI (credentials from the openstackclient pod)"
	@printf "\n\033[1m5. Teardown\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" clean_openstack_dataplane "Delete the EDPM nodes"
	@printf "  \033[36m%-35s\033[0m %s\n" clean_openstack_controlplane "Delete the OpenStack workload and the OCP host cluster"
	@printf "  \033[36m%-35s\033[0m %s\n" multi-rhoso-clean-instance "Remove the multi-rhoso instance defined by MULTI_RHOSO_INSTANCE_CONFIG"
	@printf "  \033[36m%-35s\033[0m %s\n" clean-openshift "Remove the OpenShift (CRC) VM"
	@printf "  \033[36m%-35s\033[0m %s\n" clean-all "Remove everything: all EDPM VMs and the CRC VM (ground zero)"
	@echo ""

.DEFAULT_GOAL := help

##@ PREREQUISITES
.PHONY: ensure_install_yamls
ensure_install_yamls: ## Clone or update the install_yamls repository
ifeq (,$(wildcard $(INSTALL_YAMLS_DIR)))
	@git clone -b $(INSTALL_YAMLS_BRANCH) $(INSTALL_YAMLS_REPO) $(INSTALL_YAMLS_DIR)
else
	@cd $(INSTALL_YAMLS_DIR) && git remote update && git checkout origin/$(INSTALL_YAMLS_BRANCH)
endif

.PHONY: ensure_multi-rhoso
ensure_multi-rhoso: ## Clone or update the multi-rhoso repository
ifeq (,$(wildcard $(MULTI_RHOSO_DIR)))
	@git clone -b $(MULTI_RHOSO_BRANCH) $(MULTI_RHOSO_REPO) $(MULTI_RHOSO_DIR)
else
	@cd $(MULTI_RHOSO_DIR) && git remote update && git checkout origin/$(MULTI_RHOSO_BRANCH)
endif

# Basic tooling and OpenShift clients live in multi-rhoso
.PHONY: prerequisites
prerequisites: ensure_multi-rhoso ## Install basic tools and download install_yamls devsetup tools
	@$(MAKE) -C $(MULTI_RHOSO_DIR) prerequisites

.PHONY: ensure_openshift_client
ensure_openshift_client: ensure_multi-rhoso ## Installs OpenShift Client if it doesn't exist in $PATH
	@$(MAKE) -C $(MULTI_RHOSO_DIR) ensure_openshift_client OPENSHIFT_RELEASE=$(OPENSHIFT_RELEASE)

.PHONY: ensure_openshift_install
ensure_openshift_install: ensure_multi-rhoso ## Installs OpenShift Installer if it doesn't exist in $PATH
	@$(MAKE) -C $(MULTI_RHOSO_DIR) ensure_openshift_install \
		OPENSHIFT_RELEASE=$(OPENSHIFT_RELEASE) PULL_SECRET="$$(realpath $(PULL_SECRET))"

# install_yamls' crc-setup.sh only downloads the CRC binary when 'crc' is not
# in PATH. Remove any binary whose version differs from CRC_VERSION so the
# pinned one actually gets installed.
.PHONY: ensure_crc_binary
ensure_crc_binary:
	@PATH="$(HOME)/bin:$$PATH"; \
	if command -v crc >/dev/null 2>&1; then \
		INSTALLED=$$(crc version 2>/dev/null | awk '/^CRC version/ {print $$3}' | cut -d+ -f1); \
		if [ "$$INSTALLED" != "$(CRC_VERSION)" ]; then \
			if [ -d "$(HOME)/.crc/machines/crc" ] && [ -n "$$(ls -A "$(HOME)/.crc/machines/crc" 2>/dev/null)" ]; then \
				echo "Error: an existing CRC instance (CRC $$INSTALLED) is present but CRC_VERSION=$(CRC_VERSION) is pinned."; \
				echo "Its bundle is incompatible with CRC $(CRC_VERSION): replace the binary would orphan it."; \
				echo "Either delete it first (irreversible): crc delete"; \
				echo "Or reuse it: make deploy_openstack_k8s_controlplane CRC_VERSION=$$INSTALLED"; \
				exit 1; \
			fi; \
			echo "Removing CRC $$INSTALLED (pinning $(CRC_VERSION))"; \
			sudo rm -f $$(readlink -f $$(command -v crc)) || { echo "Error: failed to remove the CRC binary (sudo rm failed)"; exit 1; }; \
			rm -f $(HOME)/bin/crc; \
		fi; \
	fi

##@ MULTI-RHOSO MODE
.PHONY: openshift
openshift: ensure_multi-rhoso check-var-PULL_SECRET ensure_crc_binary ## Deploy OpenShift (CRC) + dev tools
	@$(MAKE) -C $(MULTI_RHOSO_DIR) openshift \
		PULL_SECRET="$$(realpath $(PULL_SECRET))" CRC_VERSION=$(CRC_VERSION) \
		CPUS=$(CRC_CPUS) MEMORY=$(CRC_RAM) DISK=$(CRC_DISK)

.PHONY: multi-rhoso-infrastructure
multi-rhoso-infrastructure: ensure_multi-rhoso ## Deploy shared multi-rhoso infrastructure (operators, MetalLB, NMState, cinder MachineConfigs)
	@$(MAKE) -C $(MULTI_RHOSO_DIR) infrastructure

.PHONY: multi-rhoso-instance
multi-rhoso-instance: ensure_multi-rhoso check-var-MULTI_RHOSO_INSTANCE_CONFIG ## Deploy the multi-rhoso instance defined by MULTI_RHOSO_INSTANCE_CONFIG
	@cd $(MULTI_RHOSO_DIR) && \
		. $(CURDIR)/$(MULTI_RHOSO_INSTANCE_CONFIG) && \
		$(MAKE) instance

.PHONY: multi-rhoso-clean-instance
multi-rhoso-clean-instance: ensure_multi-rhoso check-var-MULTI_RHOSO_INSTANCE_CONFIG ## Remove the multi-rhoso instance defined by MULTI_RHOSO_INSTANCE_CONFIG
	@cd $(MULTI_RHOSO_DIR) && \
		. $(CURDIR)/$(MULTI_RHOSO_INSTANCE_CONFIG) && \
		$(MAKE) clean-instance

.PHONY: clean-openshift
clean-openshift: ensure_multi-rhoso ## Remove the OpenShift (CRC) VM deployed by multi-rhoso
	@$(MAKE) -C $(MULTI_RHOSO_DIR) clean-openshift

.PHONY: clean-all
clean-all: ensure_multi-rhoso ## Remove everything: all EDPM VMs and the CRC VM (ground zero)
	@$(MAKE) -C $(MULTI_RHOSO_DIR) clean-all

##@ OPENSTACK CLI
.PHONY: ensure_openstack_client
ensure_openstack_client: ## Install the OpenStack CLI (python-openstackclient) if not present
	@if command -v openstack >/dev/null 2>&1; then \
		echo "OpenStack CLI already installed: $$(openstack --version 2>/dev/null | head -1)"; \
	else \
		echo "Installing the OpenStack CLI (python-openstackclient)..."; \
		sudo dnf -y install python3-pip; \
		pip3 install python-openstackclient; \
	fi

.PHONY: setup_openstack_clouds
setup_openstack_clouds: ensure_openstack_client ## Configure the local OpenStack CLI (credentials from the openstackclient pod)
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	mkdir -p $(HOME)/.config/openstack && \
	oc cp -n $(NAMESPACE) openstackclient:.config/openstack/clouds.yaml $(HOME)/.config/openstack/clouds.yaml && \
	oc cp -n $(NAMESPACE) openstackclient:.config/openstack/secure.yaml $(HOME)/.config/openstack/secure.yaml && \
	oc get secret rootca-public -n $(NAMESPACE) -o json | jq -r '.data."ca.crt"' | base64 -d > $(HOME)/.config/openstack/rhoso.crt && \
	yq eval ".clouds.default |= ({\"cacert\": \"$$(realpath $(HOME)/.config/openstack/rhoso.crt)\"} + .)" -i $(HOME)/.config/openstack/clouds.yaml && \
	echo "" && \
	echo "OpenStack CLI configured (OS_CLOUD=default): try 'openstack token issue'"

##@ DEPLOY OPENSTACK CONTROL PLANE
# Deploy with: PULL_SECRET=~/pull-secret make deploy_openstack_k8s_controlplane
# Productized (RHOSO): PULL_SECRET=~/pull-secret make deploy_rhoso_controlplane
.PHONY: deploy_openstack_k8s_controlplane
deploy_openstack_k8s_controlplane: check-var-PULL_SECRET prerequisites ensure_install_yamls ensure_openshift_client ## Deploy RHOSO operators + control plane with Cinder LVM and Swift backup
	@PATH="$(HOME)/bin:$$PATH" make -C $(INSTALL_YAMLS_DIR) secrets
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	echo Deploying storage and secrets && \
	( make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) crc_storage || make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) crc_storage ) && \
	make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) input && \
	echo Deploying RHOSO operators && \
	REDHAT_OPERATORS=$(REDHAT_OPERATORS) make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack && \
	REDHAT_OPERATORS=$(REDHAT_OPERATORS) make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack_init && \
	echo Preparing Cinder LVM node label && \
	oc label node --all openstack.org/cinder-lvm= && \
	echo Rendering control plane CR from the cinder-operator LVM nvme-tcp sample && \
	mkdir -p $(LAB_OUTPUT_DIR)/ctlplane && \
	oc kustomize templates > $(LAB_OUTPUT_DIR)/openstack-deployment.yaml && \
	echo Deploying RHOSO control plane && \
	REDHAT_OPERATORS=$(REDHAT_OPERATORS) OPENSTACK_CR=$$(realpath $(LAB_OUTPUT_DIR)/openstack-deployment.yaml) \
		OPERATOR_BASE_DIR=$$(realpath $(LAB_OUTPUT_DIR)/operator) \
		make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack_deploy && \
	echo "NOTE: the cinder MachineConfigs reboot the labeled master; the wait below may pause during the reboot" && \
	echo Waiting for control plane to be ready && \
	attempt=1 && until oc wait openstackcontrolplane openstack --for=condition=Ready --timeout=$(CTRLPLANE_WAIT_TIMEOUT); do \
		attempt=$$((attempt+1)); if [ $$attempt -gt 3 ]; then echo "Control plane not ready after 3 attempts"; exit 1; fi; \
		echo "oc wait failed (attempt $$attempt/3), retrying in 60s - master may be rebooting due to cinder MachineConfigs"; sleep 60; \
	done && \
	echo "Control plane ready. Run 'eval \$$(crc oc-env)' to access the cluster with oc"

.PHONY: deploy_rhoso_controlplane
deploy_rhoso_controlplane: ## Deploy the productized (RHOSO) control plane from the redhat-operators catalog
	@$(MAKE) deploy_openstack_k8s_controlplane REDHAT_OPERATORS=true

##@ DEPLOY OPENSTACK DATA PLANE
.PHONY: deploy_openstack_k8s_dataplane
deploy_openstack_k8s_dataplane: ensure_install_yamls ensure_openshift_client ## Deploy EDPM compute VMs and provision the dataplane
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	if [ -n "$(CENTOS_STREAM_VERSION)" ]; then export CENTOS_STREAM_VERSION="$(CENTOS_STREAM_VERSION)"; fi && \
	echo Creating $(EDPM_TOTAL_NODES) EDPM compute VMs && \
	EDPM_TOTAL_NODES=$(EDPM_TOTAL_NODES) EDPM_COMPUTE_VCPUS=$(EDPM_CPUS) \
		EDPM_COMPUTE_RAM=$(EDPM_RAM) EDPM_COMPUTE_DISK_SIZE=$(EDPM_DISK) \
		make -C $(INSTALL_YAMLS_DIR)/devsetup edpm_compute && \
	echo Provisioning EDPM nodes && \
	DATAPLANE_TOTAL_NODES=$(EDPM_TOTAL_NODES) make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) edpm_deploy
	@$(MAKE) wait_dataplane

.PHONY: wait_dataplane
wait_dataplane: ## Wait for the EDPM dataplane with own timeout, then run nova host discovery
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc wait openstackdataplanenodeset/openstack-edpm-ipam --for=condition=Ready --timeout=$(DATAPLANE_WAIT_TIMEOUT) && \
	oc wait openstackdataplanedeployment/edpm-deployment --for=condition=Ready --timeout=$(DATAPLANE_WAIT_TIMEOUT) && \
	make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) edpm_nova_discover_hosts && \
	echo "Dataplane ready"

.PHONY: deploy_rhoso_edpm_compute
deploy_rhoso_edpm_compute: ensure_install_yamls ensure_openshift_client ## Create RHEL EDPM compute VMs (Image Builder + RHSM) for the productized control plane
	@PATH="$(HOME)/bin:$$PATH"; \
	mkdir -p "$(RHEL_IMAGE_CACHE_DIR)" && chmod 700 "$(RHEL_IMAGE_CACHE_DIR)"; \
	IMAGE="$(RHEL_IMAGE_CACHE_DIR)/$(RHEL_IMAGE_DISTRIBUTION).qcow2"; \
	if [ -f "$$IMAGE" ]; then \
		echo "$(RHEL_IMAGE_DISTRIBUTION) image already cached: $$IMAGE"; \
	else \
		if [ -z "$(REDHAT_OFFLINE_TOKEN)" ]; then \
			echo "Error: REDHAT_OFFLINE_TOKEN is required to build the $(RHEL_IMAGE_DISTRIBUTION) image"; \
			echo "Hint: get it from https://access.redhat.com/management/api/new"; \
			exit 1; \
		fi; \
		echo "Building $(RHEL_IMAGE_DISTRIBUTION) qcow2 via the Image Builder API"; \
		ACCESS_TOKEN=$$(printf 'grant_type=refresh_token&client_id=rhsm-api&refresh_token=%s' "$$REDHAT_OFFLINE_TOKEN" \
			| curl -sf https://sso.redhat.com/auth/realms/redhat-external/protocol/openid-connect/token \
			--data @- | jq -r '.access_token'); \
		if [ -z "$$ACCESS_TOKEN" ] || [ "$$ACCESS_TOKEN" = "null" ]; then \
			echo "Error: failed to exchange the offline token for an access token"; exit 1; \
		fi; \
		COMPOSE_ID=$$(curl -sf https://console.redhat.com/api/image-builder/v1/compose \
			-H "Authorization: Bearer $$ACCESS_TOKEN" -H "Content-Type: application/json" \
			-d "{\"distribution\": \"$(RHEL_IMAGE_DISTRIBUTION)\", \"image_name\": \"$(RHEL_IMAGE_DISTRIBUTION)-kvm\", \"image_requests\": [{\"architecture\": \"x86_64\", \"image_type\": \"guest-image\", \"upload_request\": {\"type\": \"aws.s3\", \"options\": {}}}]}" \
			| jq -r '.id'); \
		if [ -z "$$COMPOSE_ID" ] || [ "$$COMPOSE_ID" = "null" ]; then \
			echo "Error: Image Builder compose request failed"; exit 1; \
		fi; \
		echo "Compose $$COMPOSE_ID submitted, polling (retries: $(RHEL_IMAGE_BUILD_RETRIES) x $(RHEL_IMAGE_BUILD_DELAY)s)"; \
		status=""; n=0; resp=""; \
		while [ $$n -lt $(RHEL_IMAGE_BUILD_RETRIES) ]; do \
			resp=$$(curl -sf -H "Authorization: Bearer $$ACCESS_TOKEN" \
				https://console.redhat.com/api/image-builder/v1/composes/$$COMPOSE_ID) || { echo "Error: compose status poll failed"; exit 1; }; \
			status=$$(echo "$$resp" | jq -r '.image_status.status'); \
			if [ "$$status" = "success" ]; then break; fi; \
			if [ "$$status" = "failure" ]; then echo "Error: Image Builder compose failed"; exit 1; fi; \
			sleep $(RHEL_IMAGE_BUILD_DELAY); n=$$((n+1)); \
		done; \
		if [ "$$status" != "success" ]; then \
			echo "Error: compose did not finish within $(RHEL_IMAGE_BUILD_RETRIES) x $(RHEL_IMAGE_BUILD_DELAY)s (last status: $$status)"; exit 1; \
		fi; \
		curl -sf -o "$$IMAGE.tmp" "$$(echo "$$resp" | jq -r '.image_status.upload_status.options.url')" \
			|| { rm -f "$$IMAGE.tmp"; echo "Error: image download failed"; exit 1; }; \
		chmod 600 "$$IMAGE.tmp" && mv "$$IMAGE.tmp" "$$IMAGE" \
			|| { rm -f "$$IMAGE.tmp"; echo "Error: failed to publish the image"; exit 1; }; \
		echo "Image built: $$IMAGE"; \
	fi && \
	eval "$$(crc oc-env)" && \
	echo Creating $(EDPM_TOTAL_NODES) RHEL EDPM compute VMs && \
	EDPM_TOTAL_NODES=$(EDPM_TOTAL_NODES) EDPM_COMPUTE_VCPUS=$(EDPM_CPUS) \
		EDPM_COMPUTE_RAM=$(EDPM_RAM) EDPM_COMPUTE_DISK_SIZE=$(EDPM_DISK) \
		EDPM_IMAGE_URL="file://$$IMAGE" \
		make -C $(INSTALL_YAMLS_DIR)/devsetup edpm_compute && \
	if [ -n "$(RHSM_ACTIVATION_KEY)" ]; then \
		echo "Registering EDPM nodes with RHSM"; \
		SSH_KEY=$(INSTALL_YAMLS_DIR)/out/edpm/ansibleee-ssh-key-id_rsa; \
		i=0; while [ $$i -lt $(EDPM_TOTAL_NODES) ]; do \
			ip="192.168.122.$$((100+i))"; \
			echo "Registering edpm-compute-$$i ($$ip)"; \
			n=0; until ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
				-o ConnectTimeout=10 -o BatchMode=yes -i $$SSH_KEY root@$$ip true 2>/dev/null; do \
				n=$$((n+1)); if [ $$n -ge 30 ]; then echo "Error: cannot SSH to $$ip"; exit 1; fi; sleep 10; \
			done; \
			if ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $$SSH_KEY root@$$ip \
				subscription-manager identity >/dev/null 2>&1; then \
				echo "edpm-compute-$$i ($$ip) already registered with RHSM"; \
			else \
				printf 'subscription-manager register --org "%s" --activationkey "%s" %s\n' \
					"$$RHSM_ORG" "$$RHSM_ACTIVATION_KEY" \
					'$(if $(RHSM_RELEASE),--release "$(RHSM_RELEASE)")' \
					| ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $$SSH_KEY root@$$ip bash -s \
					|| { echo "Error: RHSM registration failed on $$ip"; exit 1; }; \
			fi; \
			if [ -n "$(RHSM_RELEASE)" ]; then \
				ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $$SSH_KEY root@$$ip \
					subscription-manager release --set "$(RHSM_RELEASE)" \
					|| { echo "Error: failed to set release $(RHSM_RELEASE) on $$ip"; exit 1; }; \
			fi; \
			ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i $$SSH_KEY root@$$ip \
				subscription-manager repos --disable="*" $(foreach repo,$(RHOSO_REPOS),--enable=$(repo)) \
				|| { echo "Error: failed to enable repositories on $$ip"; exit 1; }; \
			i=$$((i+1)); \
		done; \
	else \
		echo "RHSM_ACTIVATION_KEY not set: skipping node registration"; \
	fi && \
	echo "RHEL EDPM nodes ready. Continue with: make deploy_rhoso_dataplane"

.PHONY: deploy_rhoso_dataplane
deploy_rhoso_dataplane: ensure_install_yamls ensure_openshift_client ## Deploy the dataplane on the preprovisioned RHEL EDPM nodes (productized)
	@PATH="$(HOME)/bin:$$PATH"; \
	RHEL_VMS=true; i=0; \
	while [ $$i -lt $(EDPM_TOTAL_NODES) ]; do \
		if ! virsh domstate edpm-compute-$$i 2>/dev/null | grep -q running \
			|| ! qemu-img info -U --backing-chain "$(HOME)/.crc/machines/crc/edpm-compute-$$i.qcow2" 2>/dev/null \
				| grep -q "$(RHEL_IMAGE_DISTRIBUTION).qcow2"; then \
			RHEL_VMS=false; \
		fi; \
		i=$$((i+1)); \
	done; \
	if [ "$$RHEL_VMS" = "false" ]; then \
		echo "RHEL EDPM VMs not present: creating them first (deploy_rhoso_edpm_compute)"; \
		$(MAKE) deploy_rhoso_edpm_compute; \
	fi && \
	eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	SECRETS="" && \
	if [ -n "$(RHSM_ORG)" ] && [ -n "$(RHSM_ACTIVATION_KEY)" ]; then \
		oc create secret generic subscription-manager -n openstack --dry-run=client -o yaml \
			--from-literal org="$$RHSM_ORG" \
			--from-literal activationkey="$$RHSM_ACTIVATION_KEY" \
			| oc apply -f - && SECRETS="subscription-manager"; \
	fi && \
	if [ -n "$(REDHAT_REGISTRY_USERNAME)" ]; then \
		REG_USER="$$REDHAT_REGISTRY_USERNAME"; REG_PASS="$$REDHAT_REGISTRY_PASSWORD"; \
	elif [ -f "$(PULL_SECRET)" ] && jq -e '.auths["registry.redhat.io"].auth' "$(PULL_SECRET)" >/dev/null 2>&1; then \
		REG_AUTH=$$(jq -r '.auths["registry.redhat.io"].auth' "$(PULL_SECRET)" | base64 -d); \
		REG_USER="$${REG_AUTH%%:*}"; REG_PASS="$${REG_AUTH#*:}"; \
	else \
		REG_USER=""; \
	fi && \
	if [ -n "$$REG_USER" ]; then \
		REG_LOGINS=$$(jq -nc --arg user "$$REG_USER" --arg pass "$$REG_PASS" \
			'{ "registry.redhat.io": { ($user): $pass } }') && \
		oc create secret generic redhat-registry -n openstack --dry-run=client -o yaml \
			--from-literal edpm_container_registry_logins="$$REG_LOGINS" \
			| oc apply -f - && SECRETS="$$SECRETS redhat-registry"; \
	fi && \
	RHOSO_REPOS="$(RHOSO_REPOS)" RHSM_RELEASE="$(RHSM_RELEASE)" \
	bash scripts/gen-preprovisioned-nodeset.sh $(EDPM_TOTAL_NODES) $(EDPM_ANSIBLE_USER) \
		$(LAB_OUTPUT_DIR)/preprovisioned $$SECRETS && \
	echo "Deploying RHEL dataplane" && \
	oc apply -n openstack -f $(LAB_OUTPUT_DIR)/preprovisioned/nodeset.yaml && \
	oc delete openstackdataplanedeployment edpm-deployment-rhel -n openstack --ignore-not-found && \
	oc apply -n openstack -f $(LAB_OUTPUT_DIR)/preprovisioned/deployment.yaml && \
	echo "Waiting for the RHEL dataplane (timeout: $(DATAPLANE_WAIT_TIMEOUT))" && \
	oc wait openstackdataplanenodeset/openstack-edpm-rhel -n openstack --for=condition=Ready --timeout=$(DATAPLANE_WAIT_TIMEOUT) && \
	oc wait openstackdataplanedeployment/edpm-deployment-rhel -n openstack --for=condition=Ready --timeout=$(DATAPLANE_WAIT_TIMEOUT) && \
	make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) edpm_nova_discover_hosts && \
	echo "RHEL dataplane ready"

##@ VERIFICATION
.PHONY: verify_openstack_controlplane
verify_openstack_controlplane: ## Verify CRC version, OpenShift version and control plane readiness
	@PATH="$(HOME)/bin:$$PATH" crc version
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc get clusterversion && \
	oc get openstackcontrolplane -A

.PHONY: verify_openstack_dataplane
verify_openstack_dataplane: ## Verify dataplane deployment, nova computes, hypervisors and cinder services
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	if oc get openstackdataplanenodeset openstack-edpm-rhel -n openstack >/dev/null 2>&1; then \
		NODESET=openstack-edpm-rhel; DEPLOYMENT=edpm-deployment-rhel; \
	else \
		NODESET=openstack-edpm-ipam; DEPLOYMENT=edpm-deployment; \
	fi && \
	echo "Dataplane: $$DEPLOYMENT / $$NODESET" && \
	oc get openstackdataplanedeployment $$DEPLOYMENT -n openstack && \
	oc get openstackdataplanenodeset $$NODESET -n openstack -o jsonpath='{.status.conditions}' | jq && \
	( oc get pods -n openstack | grep ansibleee || echo "no ansibleee pods running (expected when idle)" ) && \
	oc -n openstack rsh openstackclient openstack compute service list && \
	oc -n openstack rsh openstackclient openstack hypervisor list && \
	oc -n openstack rsh openstackclient openstack volume service list

##@ CLEAN OPENSTACK DATA PLANE
.PHONY: clean_openstack_dataplane
clean_openstack_dataplane: ensure_install_yamls ensure_openshift_client ## Delete the EDPM nodes (community and RHEL dataplanes)
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	( make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) edpm_deploy_cleanup || true ) && \
	( oc delete openstackdataplanedeployment edpm-deployment-rhel -n openstack --ignore-not-found || true ) && \
	( oc delete openstackdataplanenodeset openstack-edpm-rhel -n openstack --ignore-not-found || true ) && \
	EDPM_TOTAL_NODES=$(EDPM_TOTAL_NODES) make -C $(INSTALL_YAMLS_DIR)/devsetup edpm_compute_cleanup

##@ CLEAN OPENSTACK CONTROL PLANE
.PHONY: clean_openstack_controlplane
clean_openstack_controlplane: ensure_install_yamls ensure_openshift_client ## Delete the OpenStack workload and the OCP host cluster
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack_cleanup || true
	@PATH="$(HOME)/bin:$$PATH" make -C $(INSTALL_YAMLS_DIR)/devsetup crc_attach_default_interface_cleanup crc_cleanup
