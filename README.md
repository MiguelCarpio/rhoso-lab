# RHOSO Lab

Automated deployment toolkit for a Red Hat OpenStack Services on OpenShift (RHOSO) lab on a single host: OpenShift via CRC, RHOSO control plane with Cinder (LVM/nvme-tcp) and Swift-backed cinderBackup, and EDPM compute nodes as libvirt VMs.

This is a wrapper of:

- **OpenShift via CRC** — pinned CRC version (OpenShift 4.20.5), using the
  devsetup from [install_yamls](https://github.com/openstack-k8s-operators/install_yamls.git).
- **RHOSO control plane with Cinder** — from the cinder-operator
  [LVM nvme-tcp sample](https://github.com/openstack-k8s-operators/cinder-operator/tree/main/config/samples/backends/lvm/nvme-tcp)
  (includes Swift-backed cinderBackup and the LVM/nvme MachineConfigs).
- **EDPM dataplane** — libvirt VMs provisioned via install_yamls devsetup
  (`edpm_deploy` + own wait, then nova host discovery).

## Quick Start

### 1. Configure Deployment

```bash
# Download the pull secret (defaults to ~/pull-secret):
#   https://console.redhat.com/openshift/create/local
```

All configuration is via environment variables or command line; the Makefile
has sane defaults for everything except `PULL_SECRET`.

### 2. Deploy

```bash
PULL_SECRET=~/pull-secret make deploy_rhoso_controlplane   # CRC + operators + control plane
make deploy_rhoso_dataplane                                 # EDPM VMs + dataplane
```

Productized operators from the redhat-operators catalog instead of the
quay.io community index. The dataplane then defaults to CentOS Stream 9
automatically (RHOSO 18.0 supports RHEL 9.2/9.4/9.6 data plane nodes):

```bash
PULL_SECRET=~/pull-secret REDHAT_OPERATORS=true make deploy_rhoso_controlplane
make deploy_rhoso_dataplane
```

### 3. Verify

```bash
make verify_controlplane   # CRC/OpenShift version, control plane readiness
make verify_dataplane      # dataplane CRs, nova computes, hypervisors, cinder services
```

### 4. Teardown

```bash
make clean_rhoso_dataplane    # Delete the EDPM nodes
make clean_rhoso_controlplane # Delete the RHOSO workload and the OCP host cluster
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
  install_yamls, currently `10`; `9` after a `REDHAT_OPERATORS=true`
  control-plane deployment, since RHOSO 18.0 supports RHEL 9.2/9.4/9.6
  data plane nodes)
- `EDPM_IMAGE_URL` - Custom node OS qcow2 (e.g. a RHEL 9.6 image),
  overrides the CentOS Stream image derived from `CENTOS_STREAM_VERSION`

**Operators:**
- `REDHAT_OPERATORS` - `true` installs the productized operator from the
  redhat-operators catalog (channel stable-v1.0) instead of the quay.io
  community index (default: `false`)

**Timeouts:**
- `CTRLPLANE_WAIT_TIMEOUT` - Control plane readiness wait (default: `30m`)
- `DATAPLANE_WAIT_TIMEOUT` - Dataplane readiness wait (default: `2h`)

## Documentation

Run `make help` for command reference.
