# Lab — Architecture: OpenStack on OpenShift

The hands-on part of the architecture module of the
*OpenStack: operation and diagnostics* course.

## Your environment

The lab environment is a running OpenStack cloud: the control plane runs
as pods on an OpenShift (CRC) cluster, and the data plane is 2 EDPM
compute nodes hosting the hypervisors. It may have been deployed through
any of this repository's modes (single-instance community or RHOSO, or
multi-instance).

**Namespace convention:** the commands in this guide use the
single-instance default `-n openstack`. If your cloud is a multi-instance
deployment, your control plane runs in its own namespace — substitute
`-n rhosoN` everywhere you see `-n openstack`.

**The cloud arrives pre-provisioned** (cirros image, flavor, external
network and a demo project) — today nothing is deployed: today we
**observe**.

## Goals

By the end you can (1) say which component runs on which layer and which
CLI inspects it, (2) read the service catalog and correlate it with
OpenShift routes, and (3) trace a VM boot across both layers.

> RHOSO 18.0 documentation to verify what you do in this lab:
>
> - [Access the cloud](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/install-assembly_accessing_the_rhoso_cloud) —
>   access with the `openstackclient` pod and the Dashboard (Blocks 0 and 2)
> - [Learn about the platform](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/discover-con_learn_about_rhoso) —
>   service operators and the general architecture (Block 1)
> - [Control plane and data plane security controls](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/secure-assembly_security_enhancements) —
>   "control plane services run as pods in the `openstack` namespace";
>   public APIs via routes/MetalLB (Blocks 1 and 3)
> - [Create and deploy the data plane](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/install-assembly_creating_the_distributed_data_plane) —
>   EDPM nodes, secrets and NodeSets (Block 2)
> - [OpenStackDataPlaneNodeSet CR properties](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/install-ref_openstackdataplanenodeset_cr_properties) —
>   data plane CR reference (Block 2)

---

## Block 0 — Access the environment

Goal: two shells, two layers.

On the host, bring up the OpenShift layer (control plane):

```bash
eval $(crc oc-env)
oc login -u kubeadmin https://api.crc.testing:6443
oc whoami                                # verify you are in
```

Then bring up the OpenStack layer (cloud resources). There are three
equivalent ways to run OpenStack commands — use whichever you prefer
throughout the lab.

Interactive remote shell in the `openstackclient` pod:

```bash
oc rsh -n openstack openstackclient
openstack token issue                    # who am I? (token scope)
openstack project show <project_id>      # name and details of your project
                                         # (project_id comes from the token above)
```

One-shot, without entering the pod:

```bash
oc -n openstack rsh openstackclient openstack token issue
```

Local `openstack` CLI on the host, after the one-time setup
`make setup_openstack_clouds` (installs the CLI if missing; copies the
cloud credentials) — for multi-rhoso clouds, pass the instance namespace:
`NAMESPACE=<rhosoN> make setup_openstack_clouds`:

```bash
openstack token issue
```

> [Access the cloud — official RHOSO procedure](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/install-assembly_accessing_the_rhoso_cloud)
> documents the `openstackclient` remote shell, and the OpenStack `admin`
> user's password for Horizon login, which lives in the `osp-secret` secret
> (`oc get secret osp-secret -o jsonpath='{.data.AdminPassword}' | base64 -d`).
> It is not needed for this lab.

---

## Block 1 — Map the control plane with `oc`

Goal: map the whole architecture — how a declaration becomes pods, and who
reconciles it — so you can trace any service from its operator down to its
processes.

Walk the chain, top to bottom:

```bash
# The declaration: the CR describing the WHOLE control plane
oc get openstackcontrolplane openstack -n openstack -o yaml

# The operators: OLM installed one — the OpenStack Operator (the CSV)...
oc get csv -n openstack-operators
# ...which deploys the rest as plain deployments — each deployment
# reconciles the CRs of one API group (nova-operator-controller-manager
# watches everything in nova.openstack.org):
oc get deployments -n openstack-operators

# The vocabulary: one API group per service, one CRD kind per
# component. Match each group to the deployment that reconciles it
# (most are 1:1 — one operator covers several groups):
oc api-resources | grep openstack.org
# zoom into one service:
oc api-resources --api-group=nova.openstack.org

# The live declarations: the CRs the operators reconcile (Nova as example)
oc get nova,novacells -n openstack

# The result: the pods, and their shapes
oc get pods -n openstack
oc get statefulsets,deployments -n openstack
```

How a declaration becomes a pod — every command above inspects one
layer of this flow:

```mermaid
flowchart TD
    A["OpenStackControlPlane CR<br/>(the declaration — service configuration)"]
    I["OpenStack CR<br/>(installation)"]
    B["OpenStack Operator — the meta-operator<br/>(the operators' operator)"]
    C["service operators<br/>nova-operator-controller-manager ↔<br/>API group nova.openstack.org<br/>keystone-operator-controller-manager ↔<br/>API group keystone.openstack.org"]
    R["service CRs<br/>nova, keystone, cinder, ..."]
    CH["component CRs<br/>novacells — created from nova<br/>novaconductors — created from novacells"]
    E["pods / statefulsets<br/>nova-api-0, nova-scheduler-0, ..."]

    A -->|read by| B
    I -->|read by| B
    B -->|deploys| C
    B -->|creates each service's CR| R
    R -->|reconciled by| C
    C -->|creates component CRs<br/>from the service CR| CH
    R -.->|components of| CH
    CH -->|reconciled into| E
```

Both tiers follow the same pattern — an operator and the CRs it reconciles:
the meta tier pairs the OpenStack Operator with its two CRs (the
OpenStack CR and the OpenStackControlPlane CR); each service tier pairs
a service operator with its service CRs.

One verb runs the whole flow: to **reconcile** is to make the cluster
match what a CR declares — the operator watches the CR and creates,
updates, or deletes resources until reality equals the spec, and repeats
whenever either side drifts. You will see the word in every operator log.

Two rules keep the map readable:

- **CRDs are vocabulary, CRs are instances.** The CRD kinds are registered
  cluster-wide for *every* service — enabled or not. `designateapis` exists
  as a kind even though your cloud runs no designate pods: there is no CR.
  A deployed service = CRDs + CRs + pods; a disabled service = CRDs only
  (and an idle controller).
- **Namespaces separate the layers.** `openstack` holds the services
  themselves (the operands); `openstack-operators` holds the controllers
  that manage them (the operators):

| | `-n openstack` | `-n openstack-operators` |
|---|---|---|
| **What lives there** | The OpenStack services — the workloads | The controllers that manage those workloads |
| **Deployments** | keystone, neutron, heat-api, placement… (stateless APIs) | keystone-operator-controller-manager, nova-operator-controller-manager… |
| **StatefulSets** | nova-api, galera, rabbitmq, ovn, swift-storage… | none — controllers are stateless |

> [Learn about the platform](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/discover-con_learn_about_rhoso)
> documents the OpenStack Operator and the per-service Operators it deploys.

**Worked example — Nova.** One operator, eight CRD kinds, one CR per
component, one pod family per CR:

```bash
oc api-resources --api-group=nova.openstack.org
#   nova → novas, novaapis → nova-api-0, novaschedulers → nova-scheduler-0,
#   novacells → nova-cell0 / nova-cell1 → novaconductors →
#     nova-cell0-conductor-0 / nova-cell1-conductor-0,
#   novametadata → nova-metadata-0, novanovncproxies → nova-cell1-novncproxy-0,
#   novacomputes → (no CR in this cloud — see exercise 2)

oc get nova,novacells,novaconductors -n openstack
```

**Exercises:**
1. Pick two services and trace each through the full chain — operator
   deployment → API group → CRD kinds → CRs → pods — writing one line per
   hop (Nova above is the template; pick any others, e.g. Cinder, Neutron,
   Heat, Swift).

   Self-check: every pod you reached belongs to a CR, every CR to an
   operator, every operator to the meta-operator's deployment list.
2. The Nova group has a kind with no CR in this cloud: `novacomputes`.
   So where does your `nova-compute` actually run, and which CR declares
   it? *(Hint: it is not a Nova kind — try
   `oc get openstackdataplanenodesets,openstackdataplanedeployments -n openstack`.)*
3. Some controllers cover more than one API group. Which operator owns
   memcached and dnsmasq? *(Hint: neither pod's CR is in the same group —
   find the groups with `oc get crd | grep openstack.org`, then the
   ownerReferences of the `memcached` statefulset.)*
4. Find a service with CRDs but no CRs (and therefore no pods). What
   does its absence tell you about where the enabled/disabled decision
   lives? *(The OpenStackControlPlane CR — `enabled: true|false`.)*
5. `oc describe pod -n openstack -l service=nova-api` — find the container
   image, environment variables, and which OpenShift node the pod is on.

---

## Block 2 — Map the cloud with `openstack`

Goal: the same architecture, seen from the OpenStack API.

```bash
openstack service list                    # catalog: one service per line
openstack endpoint list                   # these URLs are OpenShift routes!

# Pre-seeded resources that already exist:
openstack image list
openstack flavor list
openstack network list && openstack subnet list
openstack server list                     # (empty: today we boot the first one)
openstack hypervisor list                 # the 2 EDPM compute nodes
openstack compute service list            # nova-compute on each EDPM
```

**Exercises:**
1. With `openstack hypervisor show <id>`, note the vCPUs/RAM of each EDPM
   node and compare with the `EDPM_CPUS`/`EDPM_RAM` the VMs were created
   with.
2. `openstack network agent list` — identify which agents run on the
   control plane (OVN Controller on CRC) and which on the EDPM nodes.

**Check:** draw your cloud: 1 control plane (OpenShift) + 2 hypervisors
(EDPM) + agents per layer.

---

## Block 3 — Correlate the two layers

Goal: understand that **the OpenStack API is published by OpenShift** —
the cross-cutting point of the course (calendar section 8).

```bash
# On the host shell (OpenShift layer): the routes publishing the API
oc get routes -n openstack

# OpenStack layer: the same names as endpoints — public interface only,
# one URL per service, ready to match against the routes
openstack endpoint list --interface public
```

**Exercise:** match each public `endpoint`
(`https://nova-public-openstack.apps-crc.testing/...`) with its OpenShift
`route`. Verify the route host resolves; then compare with the full
`openstack catalog list` — the internal endpoints use a different URL
shape entirely. Why do those not appear in the route list, and how does
anything outside the cluster reach them? Two asymmetries to find while
matching: a route with no endpoint, and a URL with two service entries.

> Verification: [Control plane and data plane security controls —
> Restricting external access to OpenStack APIs](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/secure-assembly_security_enhancements)
> documents how public APIs are exposed via **OpenShift routes** or
> **MetalLB** services, and internal interfaces via network attachments
> (Multus) — exactly the correspondence you just matched.

**Check:** you can answer: *"the Nova API is not responding, which layer do
I check first?"* → the OpenShift route/ingress, then the pod.

---

## Block 4 — Trace a VM boot across the layers

The core goal of the lab: **correlate** `openstack server ...` with
`oc logs`, following the theoretical flow (request → Keystone →
Nova/Placement → Neutron/Glance → hypervisor).

### 4.1 Create the instance

With the OpenStack CLI (the RHOSO documentation pattern):

```bash
openstack server create --flavor m1.tiny --image cirros \
  --network <demo-network> --wait lab1-vm
```

> The `openstack server create --image ... --flavor ... --network
> ... --wait` pattern is the one from the official examples, e.g.
> [Tune performance for NFV — Create an instance](https://docs.redhat.com/en/documentation/red_hat_openstack_services_on_openshift/18.0/install-assembly_netnfv_tune_rhoso_nfv_env).

> Virtualization is nested (EDPM nodes are VMs): booting takes longer than
> on bare metal. While you wait, open a third terminal and get ready to
> capture events.

### 4.2 Read the story from OpenStack

```bash
openstack server show lab1-vm          # state, network, chosen hypervisor
openstack server event list lab1-vm    # sequence: schedule → build → spawn
```

Note: which EDPM node did it land on? Which steps appear in `event list`
and in what order?

### 4.3 Read the same story from OpenShift

On the host shell, during/after the boot:

```bash
# Where was placement decided? Follow the scheduler and the conductor:
oc logs -n openstack deployment/nova-scheduler --tail=50 | grep -i lab1
oc logs -n openstack statefulset/nova-conductor --tail=50 | grep -i lab1

# OpenShift events of the namespace (port creation, etc.)
oc get events -n openstack --sort-by=.lastTimestamp | tail -20
```

**Correlation exercise (deliverable):** a table mapping the
`event list` ↔ `oc logs` flow, like:

| OpenStack event (`server event list`) | Evidence in OpenShift (`oc logs`) |
|---|---|
| `compute__do_schedule_and_build` | `nova-scheduler`: `Selected host edpm-compute-0` |
| `network__vif_plug` … | `oc get events`: port created |

**Check:** delete the VM (`openstack server delete lab1-vm`) and repeat the
creation while watching the scheduler's `oc logs -f` **live**.

---

## Block 5 — Recap and key points

- Two layers, two CLIs: `openstack` for cloud resources; `oc -n openstack`
  for the control plane; the EDPM node for the hypervisor.
- The OpenStack API travels over OpenShift routes.
- `server event list` + `oc logs` of the scheduler/conductor tell the same
  story in two languages — that is the method we will use every day.

**Success criteria:**
1. Service→pod mapping identified (Block 1).
2. Cloud drawing with hypervisors and agents per layer (Block 2).
3. Event↔logs correlation table (Block 4.3, deliverable).

---

## Appendix — Command cheat sheet

```bash
# Access
eval $(crc oc-env) && oc login -u kubeadmin https://api.crc.testing:6443
oc rsh -n openstack openstackclient

# OpenShift layer
oc get pods -n openstack
oc get statefulsets,deployments -n openstack
oc get csv -n openstack-operators
oc get openstackcontrolplane openstack -n openstack -o yaml
oc get routes -n openstack
oc logs -n openstack deployment/nova-scheduler --tail=50
oc get events -n openstack --sort-by=.lastTimestamp

# OpenStack layer (in openstackclient)
openstack service list / endpoint list / catalog list
openstack hypervisor list / compute service list / network agent list
openstack server create --flavor m1.tiny --image cirros --network <net> --wait <name>
openstack server show <name> / server event list <name>
openstack server delete <name>
```
