# Multi-RHOSO Lab

Alternative deployment mode for this lab: instead of a single OpenStack
instance, deploy **multiple isolated RHOSO instances** (namespaces, VLANs,
EDPM compute nodes) on one host, driven by
[multi-rhoso](https://github.com/rhos-vaf/multi-rhoso).

This mode wraps a checkout of multi-rhoso the same way the default mode
wraps install_yamls:

- **OpenShift via CRC** — shared by all instances (deployed once).
- **Shared infrastructure** — MetalLB, NMState, cert-manager, OpenStack
  operators (deployed once).
- **Per-instance control plane + dataplane** — each `make instance` deploys a
  full OpenStack control plane in its own namespace and its own EDPM compute
  VMs, with pre-sliced non-overlapping networks. The first instance run also
  applies the shared cinder LVM/nvme MachineConfigs (they must land after the
  first NNCP claims the NIC, so they ride the instance chain; the node reboots
  once).

## Quick Start

```bash
# 1. OpenShift (CRC) + development tools
PULL_SECRET=~/pull-secret make openshift

# 2. Shared infrastructure (MetalLB, NMState, operators)
make multi-rhoso-infrastructure

# 3. First RHOSO instance, with two EDPM compute nodes
make multi-rhoso-instance MULTI_RHOSO_INSTANCE=1 EDPM_TOTAL_NODES=2

# 4. Second RHOSO instance, with two EDPM compute nodes
make multi-rhoso-instance MULTI_RHOSO_INSTANCE=2 EDPM_TOTAL_NODES=2
```

The wrapper clones [multi-rhoso](https://github.com/rhos-vaf/multi-rhoso)
into `out/multi-rhoso` on first use and delegates every target to it. Each
instance is selected by `MULTI_RHOSO_INSTANCE` — the wrapper sources
`config/rhoso<N>.local.sh` (preferred) or `config/rhoso<N>.example.sh` from
the multi-rhoso checkout, which exports the namespace, subnets, MetalLB pool
and EDPM node addresses that identify the instance.

`make openshift` is shared with the single-instance mode: it deploys the CRC
cluster via multi-rhoso's `openshift` target, and the single-instance
control-plane targets (`deploy_openstack_k8s_controlplane`, …) run on top of
the same cluster.

## Adaptable parameters

The CRC / OpenShift variables (`CRC_VERSION`, `CRC_CPUS`, `CRC_RAM`,
`CRC_DISK`, `PULL_SECRET`) are the same as the single-instance mode — see the
[Configuration](README.md#configuration) reference in the main README.

**EDPM (compute VMs), per instance:**
- `MULTI_RHOSO_INSTANCE` - Instance number; sources
  `config/rhoso<N>.local.sh` or `config/rhoso<N>.example.sh` (default: `1`)
- `EDPM_TOTAL_NODES` - Number of EDPM compute VMs for this instance
  (default: `2`)

Per-VM sizing (`EDPM_VCPUS`, `EDPM_RAM`, `EDPM_DISK`, `EDPM_DNS_SERVER`) is
set in the instance config file (multi-rhoso defaults: 8 vCPUs / 20 GiB /
70 GB), not exposed on the command line.

**Cinder (LVM/nvme-tcp):**
- `CINDER_VG_SIZE` - Shared cinder-volumes loopback VG size, all instances
  share it (default: `80G`); set it on the first `make multi-rhoso-instance` —
  the MachineConfigs are applied on the first run only, so growing it
  afterwards means growing the loopback file, refreshing the loop device
  (`losetup -c`) and `pvresize`. The loopback file lives in the CRC VM's root
  filesystem, so keep it within `CRC_DISK`

## Network configuration

The network layout is **not exposed as adaptable variables**: it comes
pre-sliced, per instance, in the config files (`config/rhoso1.example.sh`,
`config/rhoso2.example.sh`):

- Ctlplane: shared `192.168.122.0/24`, sliced per instance (anchors, MetalLB
  VIP pools, EDPM address blocks).
- Instance VLANs: `172.[16+N].X.0/24` — instance 1 uses `172.17.X`,
  instance 2 uses `172.18.X`, across VLANs 20–26.

The example config files form a consistent pair with non-overlapping subnets
and pools by construction — use them as-is for a two-instance lab. Adding a
third instance means writing a `rhoso3.example.sh` following the same
allocation pattern; see multi-rhoso's CONFIGURATION.md for the full
allocation table.

## Teardown

```bash
# Per instance (reverse order of deployment)
make multi-rhoso-clean-instance MULTI_RHOSO_INSTANCE=2
make multi-rhoso-clean-instance MULTI_RHOSO_INSTANCE=1

# Everything: all EDPM VMs, host rules and the CRC VM (ground zero)
make clean-all
```
