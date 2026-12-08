# Makefile for a RHOSO lab deployment on a single host (CRC + EDPM VMs).
#
# This is a wrapper of:
#   - OpenShift via CRC (pinned version, OpenShift 4.20.5)
#     https://github.com/openstack-k8s-operators/install_yamls.git (devsetup)
#   - RHOSO control plane with Cinder (LVM/nvme-tcp) + Swift-backed
#     cinderBackup, from the cinder-operator sample chain:
#     https://github.com/openstack-k8s-operators/cinder-operator/config/samples/backends/lvm/nvme-tcp
#   - EDPM dataplane as libvirt VMs (install_yamls devsetup)

# ============================================================================
# CONFIGURATION VARIABLES
# ============================================================================
# Configuration can be provided via:
# 1. Environment variables: export PULL_SECRET=~/pull-secret
# 2. Command-line parameters: make deploy_rhoso_controlplane PULL_SECRET=~/pull-secret

# Pull secret (https://console.redhat.com/openshift/create/local)
PULL_SECRET ?= $(HOME)/pull-secret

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
# (currently 10). Defaults to 9 automatically when the control plane was
# deployed with REDHAT_OPERATORS=true: productized RHOSO 18.0 supports RHEL
# 9.2/9.4/9.6 data plane nodes (CentOS Stream is unsupported but works as a
# dev stand-in).
CENTOS_STREAM_VERSION ?=
# Custom EDPM node OS image (e.g. a RHEL 9.6 qcow2); optional, overrides the
# CentOS Stream image derived from CENTOS_STREAM_VERSION.
EDPM_IMAGE_URL ?=

# Use the productized operator from the redhat-operators catalog
# (channel stable-v1.0) instead of the quay.io community index.
# Pass on EVERY openstack* target invocation: REDHAT_OPERATORS=true make ...
REDHAT_OPERATORS ?= false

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

# ============================================================================
# VALIDATION
# ============================================================================

.PHONY: check-var-%
check-var-%:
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
	@echo "Setup:"
	@echo "  Download pull secret: https://console.redhat.com/openshift/create/local"
	@echo ""
	@echo "Usage:"
	@echo "  make <target>"
	@echo ""
	@echo "Targets:"
	@printf "\033[1m1. Deployment Workflow\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" deploy_rhoso_controlplane "Deploy OCP (CRC) + RHOSO operators + control plane with Cinder LVM and Swift backup"
	@printf "  \033[36m%-35s\033[0m %s\n" deploy_rhoso_dataplane "Deploy EDPM compute VMs and provision the dataplane"
	@printf "\n\033[1m2. Teardown Workflow\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" clean_rhoso_dataplane "Delete the RHOSO EDPM nodes"
	@printf "  \033[36m%-35s\033[0m %s\n" clean_rhoso_controlplane "Delete the RHOSO workload and the OCP host cluster"
	@printf "\n\033[1m3. Verification\033[0m\n"
	@printf "  \033[36m%-35s\033[0m %s\n" verify_controlplane "Verify CRC version, OpenShift version and control plane readiness"
	@printf "  \033[36m%-35s\033[0m %s\n" verify_dataplane "Verify dataplane deployment, nova computes, hypervisors and cinder services"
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

.PHONY: prerequisites
prerequisites: ensure_install_yamls ## Install basic tools and download install_yamls devsetup tools
	@sudo dnf -y install gcc-c++ zip git make pciutils squid wget curl python tar yq kustomize ansible
	@make -C $(INSTALL_YAMLS_DIR)/devsetup download_tools

.PHONY: ensure_openshift_client
ensure_openshift_client: ## Installs OpenShift Client if it doesn't exist in $PATH
ifeq (,$(shell which oc 2>/dev/null))
	$(info Downloading the OpenShift Client $(OPENSHIFT_RELEASE))
	@mkdir -p $(HOME)/bin
	@wget https://mirror.openshift.com/pub/openshift-v4/clients/ocp/$(OPENSHIFT_RELEASE)/openshift-client-linux.tar.gz || { \
		echo "Error: Failed to download openshift-client-linux.tar.gz" >&2; \
		echo "Be sure to set a valid OPENSHIFT_RELEASE, see https://mirror.openshift.com/pub/openshift-v4/clients/ocp/" >&2; \
		exit 1; \
	}
	@tar -xzf openshift-client-linux.tar.gz -C $(HOME)/bin oc
	@rm -f openshift-client-linux.tar.gz
endif

.PHONY: ensure_openshift_install
ensure_openshift_install: ensure_openshift_client ## Installs OpenShift Installer if it doesn't exist in $PATH
ifeq (,$(shell which openshift-install 2>/dev/null))
	$(info Downloading the OpenShift Installer $(OPENSHIFT_RELEASE))
	@RELEASE_IMAGE=$$(curl -s https://mirror.openshift.com/pub/openshift-v4/x86_64/clients/ocp/$(OPENSHIFT_RELEASE)/release.txt | grep 'Pull From: quay.io' | awk -F ' ' '{print $$3}'); \
	if [ -z "$$RELEASE_IMAGE" ]; then \
		echo "Error: Failed to retrieve RELEASE_IMAGE from OpenShift mirror" >&2; \
		exit 1; \
	fi; \
	$(OPENSHIFT_CLIENT) adm release extract --registry-config "$(PULL_SECRET)" --command=openshift-install --to "$(HOME)/bin/" $$RELEASE_IMAGE
endif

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
				echo "Or reuse it: make deploy_rhoso_controlplane CRC_VERSION=$$INSTALLED"; \
				exit 1; \
			fi; \
			echo "Removing CRC $$INSTALLED (pinning $(CRC_VERSION))"; \
			sudo rm -f $$(readlink -f $$(command -v crc)) || { echo "Error: failed to remove the CRC binary (sudo rm failed)"; exit 1; }; \
			rm -f $(HOME)/bin/crc; \
		fi; \
	fi

##@ DEPLOY RHOSO CONTROL PLANE
# Deploy with: PULL_SECRET=~/pull-secret make deploy_rhoso_controlplane
# Productized operators: PULL_SECRET=~/pull-secret REDHAT_OPERATORS=true make deploy_rhoso_controlplane
.PHONY: deploy_rhoso_controlplane
deploy_rhoso_controlplane: check-var-PULL_SECRET prerequisites ensure_crc_binary ## Deploy OCP (CRC) + RHOSO operators + control plane with Cinder LVM and Swift backup
	@echo Deploying OCP using CRC $(CRC_VERSION)
	@PATH="$(HOME)/bin:$$PATH" \
		make -C $(INSTALL_YAMLS_DIR)/devsetup PULL_SECRET=$$(realpath $(PULL_SECRET)) CRC_VERSION=$(CRC_VERSION) CPUS=$(CRC_CPUS) MEMORY=$(CRC_RAM) DISK=$(CRC_DISK) crc crc_attach_default_interface
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	echo Deploying storage and secrets && \
	( make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) crc_storage || make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) crc_storage ) && \
	make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) input && \
	echo Deploying RHOSO operators && \
	REDHAT_OPERATORS=$(REDHAT_OPERATORS) make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack && \
	REDHAT_OPERATORS=$(REDHAT_OPERATORS) make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack_init && \
	mkdir -p $(LAB_OUTPUT_DIR) && echo $(REDHAT_OPERATORS) > $(LAB_OUTPUT_DIR)/redhat-operators && \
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

##@ DEPLOY RHOSO DATA PLANE
.PHONY: deploy_rhoso_dataplane
deploy_rhoso_dataplane: ensure_install_yamls ensure_openshift_client ## Deploy EDPM compute VMs and provision the dataplane
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	CS="$(CENTOS_STREAM_VERSION)" && \
	if [ -z "$$CS" ] && [ "$$(cat $(LAB_OUTPUT_DIR)/redhat-operators 2>/dev/null)" = "true" ]; then \
		echo "Productized operator detected (out/redhat-operators): defaulting EDPM node image to CentOS Stream 9"; \
		CS=9; \
	fi && \
	if [ -n "$$CS" ]; then export CENTOS_STREAM_VERSION="$$CS"; fi && \
	if [ -n "$(EDPM_IMAGE_URL)" ]; then export EDPM_IMAGE_URL="$(EDPM_IMAGE_URL)"; fi && \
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

##@ VERIFICATION
.PHONY: verify_controlplane
verify_controlplane: ## Verify CRC version, OpenShift version and control plane readiness
	@PATH="$(HOME)/bin:$$PATH" crc version
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc get clusterversion && \
	oc get openstackcontrolplane -A

.PHONY: verify_dataplane
verify_dataplane: ## Verify dataplane deployment, nova computes, hypervisors and cinder services
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc get openstackdataplanedeployment edpm-deployment && \
	oc get openstackdataplanenodeset openstack-edpm-ipam -o jsonpath='{.status.conditions}' | jq && \
	( oc get pods -n openstack | grep ansibleee || echo "no ansibleee pods running (expected when idle)" ) && \
	oc -n openstack rsh openstackclient openstack compute service list && \
	oc -n openstack rsh openstackclient openstack hypervisor list && \
	oc -n openstack rsh openstackclient openstack volume service list

##@ CLEAN RHOSO DATA PLANE
.PHONY: clean_rhoso_dataplane
clean_rhoso_dataplane: ensure_install_yamls ensure_openshift_client ## Delete the RHOSO EDPM nodes
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	( make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) edpm_deploy_cleanup || true ) && \
	EDPM_TOTAL_NODES=$(EDPM_TOTAL_NODES) make -C $(INSTALL_YAMLS_DIR)/devsetup edpm_compute_cleanup

##@ CLEAN RHOSO CONTROL PLANE
.PHONY: clean_rhoso_controlplane
clean_rhoso_controlplane: ensure_install_yamls ensure_openshift_client ## Delete the RHOSO workload and the OCP host cluster
	@PATH="$(HOME)/bin:$$PATH"; eval "$$(crc oc-env)" && \
	oc login -u kubeadmin -p $$(grep KUBEADMIN_PWD $(INSTALL_YAMLS_DIR)/.secrets.env | sed 's/.*?= *//') https://api.crc.testing:6443 && \
	make -C $(INSTALL_YAMLS_DIR) OUT=$(abspath $(INSTALL_YAMLS_DIR)/out) openstack_cleanup || true
	@PATH="$(HOME)/bin:$$PATH" make -C $(INSTALL_YAMLS_DIR)/devsetup crc_attach_default_interface_cleanup crc_cleanup
