> ## This is the `architecture` lab branch
>
> The lab guide lives in **[GUIDE.md](GUIDE.md)** — start there.

# RHOSO Lab

Automated deployment toolkit for an OpenStack on OpenShift lab on a single host — community (openstack-k8s-operators) or productized (RHOSO): OpenShift via CRC, an OpenStack control plane with Cinder (LVM/nvme-tcp) and Swift-backed cinderBackup, and EDPM compute nodes as libvirt VMs.

This is a wrapper of:

- **OpenShift via CRC** — pinned CRC version (OpenShift 4.20.5), deployed by
  [multi-rhoso](https://github.com/rhos-vaf/multi-rhoso), which wraps the
  [install_yamls](https://github.com/openstack-k8s-operators/install_yamls.git)
  devsetup.
- **OpenStack operators and control plane** — deployed via the install_yamls
  operator targets; the control plane CR is rendered from the cinder-operator
  [LVM nvme-tcp sample](https://github.com/openstack-k8s-operators/cinder-operator/tree/main/config/samples/backends/lvm/nvme-tcp)
  (includes Swift-backed cinderBackup and the LVM/nvme MachineConfigs).
- **EDPM dataplane** — libvirt VMs provisioned via install_yamls devsetup
  (`edpm_deploy` + own wait, then nova host discovery).

## Quick Start

### 1. Prerequisites

`git` and `make` must already be installed on the host before you start:

```bash
sudo dnf -y install git make
```

All configuration is via environment variables or command line; the Makefile
has sane defaults for everything except the pull secret — download it from
<https://console.redhat.com/openshift/create/local> (defaults to
`PULL_SECRET=~/pull-secret`). See
[Configuration](#configuration) for the full variable reference.

### 2. Deploy

By default the dataplane targets deploy two EDPM compute nodes;
customize with `EDPM_TOTAL_NODES`.

**OpenShift (CRC)**

```bash
PULL_SECRET=~/pull-secret make openshift     # CRC (via multi-rhoso)
```

**Community (openstack-k8s-operators)**

```bash
make deploy_openstack_k8s_controlplane       # operators + control plane
make deploy_openstack_k8s_dataplane          # EDPM VMs + dataplane
```

**Productized (RHOSO)**

```bash
make deploy_rhoso_controlplane
```

RHOSO 18.0 supports RHEL 9.2/9.4/9.6 data plane nodes only; deploy the
RHEL dataplane with:

```bash
# Builds a RHEL qcow2 via the Image Builder API, creates the VMs,
# registers them with RHSM, then deploys the preprovisioned NodeSet
# (RH secrets, no community repo-setup):
REDHAT_OFFLINE_TOKEN=<token> RHSM_ORG=<org-id> RHSM_ACTIVATION_KEY=<key> \
  make deploy_rhoso_dataplane
```

### 3. Verify

```bash
make verify_openstack_controlplane   # CRC/OpenShift version, control plane readiness
make verify_openstack_dataplane      # dataplane CRs, nova computes, hypervisors, cinder services
```

### 4. Teardown

```bash
make clean_openstack_dataplane    # Delete the EDPM nodes
make clean_openstack_controlplane # Delete the OpenStack workload and the OCP host cluster
```

## Configuration

**Essential variables:**
- `PULL_SECRET` - Path to the OpenShift pull secret (default: `~/pull-secret`)

**CRC / OpenShift:**
- `CRC_VERSION` - CRC version, pinned so OpenShift stays at 4.20.5 (default: `2.57.0`)
- `CRC_CPUS`, `CRC_RAM`, `CRC_DISK` - CRC VM sizing, vCPUs / MB / GB (defaults: `12`, `25600`, `100`)

**EDPM nodes:**
- `EDPM_TOTAL_NODES` - Number of EDPM compute VMs (default: `2`)
- `EDPM_CPUS` - vCPUs per EDPM compute VM (default: `8`)
- `EDPM_RAM` - Memory (GiB) per EDPM compute VM (default: `20`)
- `EDPM_DISK` - Disk (GB) per EDPM compute VM (default: `70`)
- `CENTOS_STREAM_VERSION` - Node OS CentOS Stream version (default:
  install_yamls, currently `10`)

**RHEL EDPM nodes (productized):**
- `REDHAT_OFFLINE_TOKEN` - Red Hat offline token for the Image Builder API
  (https://access.redhat.com/management/api/new); required to build the
  image, not needed when it is already cached
- `RHEL_IMAGE_DISTRIBUTION` - Distribution to build (default: `rhel-9.6`)
- `RHEL_IMAGE_BUILD_RETRIES`, `RHEL_IMAGE_BUILD_DELAY` - Compose poll
  settings; retries * delay must stay under the ~15 min token life
  (defaults: `40`, `20`)
- `RHEL_IMAGE_CACHE_DIR` - Private dir staging the built image (default:
  `~/.cache/rhoso-lab`)
- `RHSM_ORG`, `RHSM_ACTIVATION_KEY` - RHSM registration of the VMs;
  registration is skipped when the activation key is empty
- `EDPM_ANSIBLE_USER` - Ansible SSH user on the RHEL nodes (default: `root`)
- `REDHAT_REGISTRY_USERNAME`, `REDHAT_REGISTRY_PASSWORD` - registry.redhat.io
  credentials for the `redhat-registry` secret; when empty, extracted from
  the pull secret
- `RHSM_RELEASE` - RHEL release pin for RHSM, derived from
  `RHEL_IMAGE_DISTRIBUTION`; set manually and quoted for 9.5 and below
  (e.g. `"9.4"`)
- `RHOSO_REPOS` - Repositories enabled on the RHEL nodes (rendered into
  `edpm_bootstrap_command` and `rhc_repositories`); EUS by default:
  `rhel-9-for-x86_64-baseos-eus-rpms`,
  `rhel-9-for-x86_64-appstream-eus-rpms`,
  `rhel-9-for-x86_64-highavailability-eus-rpms`,
  `fast-datapath-for-rhel-9-x86_64-rpms`,
  `rhoso-18.0-for-rhel-9-x86_64-rpms`,
  `rhceph-7-tools-for-rhel-9-x86_64-rpms`

**Timeouts:**
- `CTRLPLANE_WAIT_TIMEOUT` - Control plane readiness wait (default: `30m`)
- `DATAPLANE_WAIT_TIMEOUT` - Dataplane readiness wait (default: `2h`)

## Command reference

Run `make help` for the target reference.

## Multiple RHOSO instances

To deploy more than one isolated RHOSO instance on the same host, see
[MULTI_RHOSO.md](MULTI_RHOSO.md).
