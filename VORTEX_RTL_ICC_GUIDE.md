# Vortex GPU RTL and intra-cluster coalescing

**Start at `VX_cluster.sv`.** The proposed ICC hook is between the memory outputs of the sockets and the input ports of their shared L2. The ICC starter contains a generic RTL coalescer and a Vortex bus adapter. The cluster connection described here is the next integration step. [ICC starter README](README.md#interface-contract-and-placement)

The source links below follow this workspace layout, with `icc_rtl/` beside `vortex-gpu/`. The local Vortex revision is `0b099b863`. Its `VX_cluster.sv` and `VX_mem_bus_if.sv` match the revision pinned by the starter. [Pinned Vortex revision](https://github.com/vortexgpgpu/vortex/tree/26e042b4f41d7f66dcb0f8beaba24fdc45381889)

**ICC reading order** → `VX_cluster` → `VX_mem_bus_if` and `VX_gpu_pkg` → `VX_socket` and `VX_mem_bus_arb` → `icc_vortex_read_link` → `icc_read_coalescer`. Use `VX_cache_mshr` when reasoning about downstream fill counts.

## 1. The RTL hierarchy

```mermaid
flowchart TB
    GPU["Vortex · GPU top level"]
    C["VX_cluster · group of sockets"]
    S0["VX_socket 0"]
    S1["VX_socket 1"]
    K0["VX_core instance(s)"]
    K1["VX_core instance(s)"]
    L10["Socket 0 L1 instruction and data caches"]
    L11["Socket 1 L1 instruction and data caches"]
    L2["Cluster L2 cache wrapper"]
    L3["Device L3 cache wrapper"]

    GPU --> C
    GPU --> L3
    C --> S0
    C --> S1
    C --> L2
    S0 --> K0
    S0 --> L10
    S1 --> K1
    S1 --> L11
```

The arrows in this diagram show which RTL block owns each instance. The top level can instantiate multiple clusters. Each cluster instantiates multiple sockets, and each socket instantiates its configured number of cores.

| Block | Job | Source |
| --- | --- | --- |
| `Vortex` | Instantiates clusters, device-wide services such as the kernel management unit, and the L3 wrapper. Exposes external memory ports. `Vortex_axi` wraps this top level for AXI. | [Vortex.sv](../vortex-gpu/hw/rtl/Vortex.sv), [Vortex_axi.sv](../vortex-gpu/hw/rtl/Vortex_axi.sv) |
| `VX_cluster` | Instantiates sockets and one shared L2 wrapper. Connects the socket ports to L2 and forwards the L2 memory ports to the device level. | [VX_cluster.sv](../vortex-gpu/hw/rtl/VX_cluster.sv) |
| `VX_socket` | Instantiates cores, socket-resident L1 instruction and data caches, and a memory arbiter. When virtual memory is enabled, its instruction and data MMUs translate core cache requests. | [VX_socket.sv](../vortex-gpu/hw/rtl/VX_socket.sv) |
| `VX_core` | Holds the warp scheduler and instruction pipeline. A warp shares an instruction and program counter across lanes. A thread mask selects the active lanes. | [VX_core.sv](../vortex-gpu/hw/rtl/core/VX_core.sv), [Microarchitecture guide](../vortex-gpu/docs/designs/microarchitecture.md) |

The logical instruction flow is **schedule → fetch → decode → issue → execute → commit**. The scheduler picks an eligible warp, fetch reads instructions through the I-cache, decode identifies the operation, and issue checks operand dependencies. Execute dispatches work to units such as the integer ALU, FPU, and load/store unit (LSU). Commit handles retirement and register writeback. `VX_core` chooses among compute slices, backend slices, and stage-sliced layouts based on configured fetch, issue, and execution widths. The memory ports are the main point of interest for ICC. [Core partitioning guide](../vortex-gpu/docs/designs/core_partitioning.md)

### Follow one global load

```mermaid
flowchart LR
    A["Warp load in VX_core"] --> B["VX_lsu_mem_path"]
    B -->|"Local address"| M["Local scratchpad"]
    B -->|"Global address"| C["VX_mem_unit / core D-cache ports"]
    C --> D["Socket L1 D-cache"]
    D -->|"Miss generates a downstream read"| E["Socket-to-L2 link"]
    E --> F["Cluster L2"]
    F -->|"Miss generates a fill request"| G["Device L3 wrapper"]
    G --> H["External memory path"]
```

1. The LSU produces memory addresses for active lanes. `VX_lsu_mem_path` schedules requests and splits local scratchpad traffic from global traffic. When the width configuration calls for it, `VX_mem_coalescer` groups lane accesses into D-cache words. `VX_lsu_adapter` converts the lane bundle into scalar cache bus requests and gathers lane responses. [VX_lsu_mem_path.sv](../vortex-gpu/hw/rtl/core/VX_lsu_mem_path.sv), [VX_mem_coalescer.sv](../vortex-gpu/hw/rtl/libs/VX_mem_coalescer.sv), [VX_lsu_adapter.sv](../vortex-gpu/hw/rtl/mem/VX_lsu_adapter.sv)
2. `VX_mem_unit` owns the core's local-memory plumbing and routes global requests through its D-cache ports. The socket connects those ports to its L1 D-cache, with optional translation and link buffering. An L1 hit returns data to the core. A normal L1 read miss sends a fill request out of the socket. [VX_mem_unit.sv](../vortex-gpu/hw/rtl/core/VX_mem_unit.sv), [VX_socket.sv](../vortex-gpu/hw/rtl/VX_socket.sv)
3. After the ICC hook, L2 looks up the requested beat. An L2 hit can satisfy the request locally. An L2 miss can cause traffic farther downstream through L3 and the external memory path. Disabled L2 and L3 levels elaborate their wrappers in pass-through mode. [VX_cache_wrap.sv](../vortex-gpu/hw/rtl/cache/VX_cache_wrap.sv), [Cache hierarchy](../vortex-gpu/docs/designs/cache_subsystem.md#1-where-each-level-lives)

`VX_lsu_sched_if` and `VX_lsu_mem_if` both have request and response handshakes. The request `mask` selects participating lanes, and the response `mask` identifies the lanes returned. `addr`, `data`, and `byteen` are per-lane request fields, while `rw` and `tag` apply to the packet. The scheduler interface calls its per-lane request attributes `attr` and marks the first and last response packets with `sop` and `eop`. The lane memory interface carries per-lane attributes in `user`. At the socket-to-L2 hook, `VX_mem_bus_if` carries one beat per request, with one address, one tag, and a byte-enable mask. [Scheduler interface](../vortex-gpu/hw/rtl/interfaces/VX_lsu_sched_if.sv), [Scheduler payload types](../vortex-gpu/hw/rtl/VX_gpu_pkg.sv), [Lane memory interface](../vortex-gpu/hw/rtl/mem/VX_lsu_mem_if.sv)

## 2. The exact socket-to-L2 link

```text
VX_socket[s].mem_bus_if[p]
  socket_mem_bus_if[s * L1_MEM_PORTS + p]
    g_socket_l2 → l2_link_bus_if[i]
      g_l2_link → per_socket_mem_bus_if[i]
        l2cache.core_bus_if[i]             L2 request input / response output

  l2cache.mem_bus_if[q] → l2_mem_bus_if[q] → VX_cluster.mem_bus_if[q]
                                           L2 request output / response input
```

Read the first chain from top to bottom for requests and from bottom to top for replies. `i` is the flattened socket/port index. `g_socket_l2` connects the socket trunk directly in the ordinary configuration. With the output merger enabled, the graphics block steers its aperture traffic before passing the remaining trunk traffic into `l2_link_bus_if`. When `VX_CFG_L2_LINK_LATENCY` is zero, `g_l2_link` uses `VX_mem_bus_connect` to wire the channels directly. Otherwise `VX_mem_bus_delay` pipelines both directions and reports `empty` when both pipelines are drained. [Cluster wiring](../vortex-gpu/hw/rtl/VX_cluster.sv), [Direct connection](../vortex-gpu/hw/rtl/mem/VX_mem_bus_connect.sv), [Bus delay](../vortex-gpu/hw/rtl/mem/VX_mem_bus_delay.sv)

Inside `VX_socket`, memory port 0 arbitrates between I-cache and D-cache traffic and any enabled texture, ray-tracing, or async-copy clients. Additional ports carry D-cache traffic. In a many-to-few connection, `VX_mem_bus_arb` inserts a source-selection field in the outgoing tag and uses that field to select the reply destination. This is why ICC saves the **entire** tag seen on each socket bus. Once ICC returns it, upstream routing can recover the original requester. [Socket memory ports](../vortex-gpu/hw/rtl/VX_socket.sv), [Bus arbitration and tag routing](../vortex-gpu/hw/rtl/mem/VX_mem_bus_arb.sv)

| Configuration symbol | Meaning at the hook |
| --- | --- |
| `VX_CFG_NUM_CLUSTERS` | Number of clusters in `Vortex`. |
| `VX_CFG_NUM_CORES`, `VX_CFG_SOCKET_SIZE`, `NUM_SOCKETS` | Cores per cluster, cores instantiated per socket, and the derived number of sockets in a cluster. A two-core cluster with socket size one gives two independent socket L1 instances. |
| `L1_MEM_PORTS`, `L2_SOCKET_REQS` | Memory outputs per socket and the total socket-origin ports into L2. `L2_SOCKET_REQS = NUM_SOCKETS * L1_MEM_PORTS`. |
| `L2_CACHE_REQS`, `L2_MEM_PORTS` | All L2 ingress ports, including any enabled non-socket clients, and the number of memory-side output ports. Graphics, page-table walker, and command-processor clients can occupy extra ingress slots, depending on configuration. |
| `L2_WORD_SIZE`, `L2_TAG_WIDTH` | Bytes per L2 **input** beat and the full tag width on that interface. `L2_WORD_SIZE` is the configured L1 line size. |
| `L2_SECTOR_SIZE`, `L2_MEM_TAG_WIDTH` | Bytes per L2 **memory-side** beat and the full tag width on that interface. Use the ingress geometry for an ICC bridge attached upstream of L2. |

The parameters are derived from [`VX_config.toml`](../vortex-gpu/VX_config.toml) and [`VX_gpu_pkg.sv`](../vortex-gpu/hw/rtl/VX_gpu_pkg.sv). The checked-in defaults have one cluster, one core, and L2 disabled. The introductory two-socket GPU configuration uses `VX_CFG_NUM_CLUSTERS = 1`, `VX_CFG_NUM_CORES = 2`, `VX_CFG_SOCKET_SIZE = 1`, and `VX_CFG_L2_ENABLE = true`. L3 can stay disabled for this experiment.

## 3. `VX_mem_bus_if` signal contract

A SystemVerilog `interface` groups the two channels. A `modport` describes which signals an endpoint drives. The **master** issues requests and receives responses. The **slave** receives requests and issues responses. A physical interface instance connects the two viewpoints. `socket_if` is a slave port from the bridge's viewpoint, and `l2_if` is a master port. [VX_mem_bus_if.sv](../vortex-gpu/hw/rtl/mem/VX_mem_bus_if.sv)

```text
                            master                         slave
            req_valid, req_data  ────────────────────────────▶
                      req_ready  ◀────────────────────────────
            rsp_valid, rsp_data  ◀────────────────────────────
                      rsp_ready  ────────────────────────────▶
```

| Signal | Driven by | Meaning |
| --- | --- | --- |
| `req_valid` | Master | The master is presenting a request. |
| `req_ready` | Slave | The slave can accept that request on the sampling edge. |
| `req_data.rw` | Master | `0` selects a read and `1` selects a write on the ordinary path. `attr` separately carries special operations. |
| `req_data.addr` | Master | Beat index at the interface's `DATA_SIZE` granularity. The socket-to-L2 address is physical. |
| `req_data.data` | Master | Request payload of `DATA_SIZE * 8` bits. Carries write data for a write. ICC emits zero here for its reads. |
| `req_data.byteen` | Master | One bit per byte. The bridge requires every bit high for a full-beat read. |
| `req_data.attr` | Master | `mem_bus_attr_t` bits. They include flush/fence, I/O, local address, output merger, atomic, and no-allocate information. The ICC side path accepts all-zero attributes. |
| `req_data.tag.uuid` | Master | UUID field, often used for tracing. The socket reply must preserve it. |
| `req_data.tag.value` | Master | Transaction label used by the requesting logic. Its meaning varies by hop and can include routing or queue-index bits. |
| `rsp_valid` | Slave | The slave is presenting a response. |
| `rsp_ready` | Master | The master can accept that response on the sampling edge. |
| `rsp_data.data` | Slave | Returned data beat for a read. |
| `rsp_data.tag` | Slave | Tag for the completed request on this interface, with both `uuid` and `value`. |

The request and response channels are independent. On a rising edge, `req_valid && req_ready` accepts one request, and `rsp_valid && rsp_ready` accepts one response. A producer that is stalled (`valid = 1`, `ready = 0`) holds `valid` and its payload until transfer. `ready = 1` with `valid = 0` is availability alone. For the ICC adapter, the per-input `read_mergeable` sideband must remain associated with the stalled request as well.

### Beat address versus cache line

The default bus address width is `VX_CFG_MEM_ADDR_WIDTH - $clog2(DATA_SIZE)`. On a 64-byte socket-to-L2 bus, byte address `0x1200` is beat index `0x48`. The next 64-byte block, at `0x1240`, is beat index `0x49`. With a 128-byte L2 line containing two 64-byte sectors, these are two beats of the same L2 line. ICC compares `0x48` and `0x49` as distinct keys. Pass the existing `req_data.addr` to ICC directly, since the bus already removed the byte offset. [Bus address definition](../vortex-gpu/hw/rtl/mem/VX_mem_bus_if.sv), [Cache geometry](../vortex-gpu/VX_config.toml)

## 4. The Vortex adapter

`icc_vortex_read_link` accepts multiple `socket_if[]` inputs and exposes one `l2_if` output. It translates between `VX_mem_bus_if` and the generic coalescer's flat signals. [icc_vortex_read_link.sv](rtl/icc_vortex_read_link.sv)

| Adapter port | Direction | How it works |
| --- | --- | --- |
| `clk`, `reset` | In | Rising-edge clock and active-high synchronous state reset. Reset clears grants, transaction state, and counters. |
| `socket_if[p]` | Slave | Receives requests from input `p` and returns tagged responses to that input. |
| `read_mergeable[p]` | In | Permission to coalesce an ordinary read on port `p`. The producer must ensure the physical line stays immutable while the reads are outstanding and that the requesters can observe the same beat. A qualified ordinary read with this bit clear is forwarded individually through the core's bypass pool. |
| `l2_if` | Master | Sends a full-beat read with a bridge ID and receives the associated data and ID from the L2-facing path. |
| `idle` | Out | All accepted work has drained from the generic core, including the reply fanout and bypass slots. A request waiting at an upstream interface for its first handshake is owned by that upstream path. |
| `stat_merges` | Out | Number of accepted follower reads. |
| `stat_cross_port_merges` | Out | Number of accepted followers whose input port differs from their leader's port. With multiple bus ports per socket, use the port-to-socket mapping to interpret this count. |
| `stat_mem_reads` | Out | Number of requests that handshook on `l2_if`. This measures bridge egress traffic at L2 ingress. |

1. **Qualify the format.** `socket_is_read[p]` requires `!rw`, `attr == '0`, and all `byteen` bits high. `socket_valid[p]` combines this check with `socket_if[p].req_valid`. A request classifier outside the adapter steers writes, atomics, fences, MMIO, and partial requests along the native path. The adapter checks its input contract in simulation.
2. **Choose one input.** `next_port` is the round-robin starting point. `grant_valid` and `grant_port` identify the selected input. Only that input gets the core's `req_ready`. `held_port` and `grant_held` lock a stalled selection until it transfers. The round-robin pointer advances when the request handshakes.
3. **Issue a tagged read.** The selected port becomes `req_src` and its full original tag becomes `req_tag`. The coalescer chooses `mem_req_id`. The adapter writes the ID to `l2_if.req_data.tag.value`, sets the outbound UUID to zero, and uses the returned `rsp_data.tag.value` to recover the ID. It uses a constant zero attribute for the generic core because the bus input has already been qualified.
4. **Return to the original requester.** `rsp_src` selects which `socket_if[p].rsp_valid` is asserted. The selected port's `rsp_ready` becomes the core's `rsp_ready`. `rsp_tag` supplies the exact original packed tag, and `rsp_data` supplies the returned beat.

`NUM_INPUTS` sets the number of selected socket ports. `DATA_BYTES` and `LINE_ADDR_W` match the connected bus beat and address widths. `INPUT_TAG_W` and `OUTPUT_TAG_W` include the UUID field. The usable downstream ID field is `OUTPUT_TAG_W - UUID_WIDTH` bits. It needs at least `$clog2(ENTRIES + BYPASS_ENTRIES)` bits. With the default depths of eight tracked and eight bypass slots, four value bits encode the 16 bridge IDs. [Adapter parameter and width checks](rtl/icc_vortex_read_link.sv)

## 5. The generic read coalescer

`icc_read_coalescer` keeps a bounded table of outstanding reads. Its key is `(req_line, req_attr)`. Each tracked entry saves a list of `(source, original tag)` pairs, including the leader at index zero. The list lets one downstream beat satisfy multiple original requests. This is the same sharing opportunity targeted by the ICC paper, applied here at Vortex's socket-to-L2 boundary. [Core RTL](rtl/icc_read_coalescer.sv), [Wang et al., *Intra-Cluster Coalescing to Reduce GPU NoC Pressure*](https://users.elis.ugent.be/~leeckhou/papers/ipdps18.pdf)

### Flat ports

All directions in this table are from the coalescer's viewpoint.

| Channel | Inputs | Outputs | Transfer and payload |
| --- | --- | --- | --- |
| Upstream request | `req_valid`, `req_line`, `req_attr`, `req_src`, `req_tag`, `req_mergeable` | `req_ready` | On `req_valid && req_ready`, classify and save one read. `req_line` is the physical beat index, `req_attr` is part of the match key, `req_src` is the return port, `req_tag` labels the original read, and `req_mergeable` allows sharing. |
| Downstream command | `mem_req_ready` | `mem_req_valid`, `mem_req_line`, `mem_req_attr`, `mem_req_id` | On `mem_req_valid && mem_req_ready`, downstream accepts one leader or bypass read. A command register holds its address, attributes, and allocated ID through a stall. |
| Downstream response | `mem_rsp_valid`, `mem_rsp_id`, `mem_rsp_data` | `mem_rsp_ready` | On `mem_rsp_valid && mem_rsp_ready`, buffer one beat and close the matching entry to further merges. Downstream returns exactly one response per accepted command with the same ID. Different IDs can complete out of order. |
| Upstream reply | `rsp_ready` | `rsp_valid`, `rsp_src`, `rsp_tag`, `rsp_data` | On `rsp_valid && rsp_ready`, satisfy one saved reader. Send the buffered beat with that reader's source and original tag. |
| Control and status | `clk`, `reset` | `idle`, `stat_*` | `idle` requires both buffers and both slot pools to be empty. Reset clears live state and counter values. Counter meanings are listed below. |

### Admission and table state

`ENTRIES` sets the number of tracked entries. `READERS_PER_ENTRY` includes the leader. `BYPASS_ENTRIES` is a separate pool for individual forwarded reads. The combinational lookup searches tracked entries for a `pending` match and searches both pools for space.

| Incoming read | Condition | Action on the input handshake |
| --- | --- | --- |
| Follower | `req_mergeable` is high, a pending key matches, and its reader list has space. | Append source and tag. No additional L2-facing command is needed. This can succeed with a full tracked table or a stalled command buffer. |
| Leader | `req_mergeable` is high, no pending key matches, and a tracked slot is free. | Reserve the tracked entry, store the first reader, and enqueue one downstream command when the command register is available. |
| Bypass | `req_mergeable` is clear, the matching reader list is full, or no tracked entry is free for a new key. | Reserve a bypass slot, save one source/tag pair, and enqueue a separate command. A full matching reader list takes this path even when another tracked slot is free. |

When a leader or bypass command is needed, `can_load_mem_req` is true if the command register is empty or its current command is being accepted. Bypass also requires its own free slot. When the needed resources are unavailable, `req_ready` goes low. This is flow control and the input producer continues holding the read. Tracked IDs run from `0` through `ENTRIES - 1`. Bypass IDs start at `ENTRIES`. [Admission and ID allocation](rtl/icc_read_coalescer.sv)

```mermaid
stateDiagram-v2
    state "Free · used=0" as Free
    state "Waiting for data · used=1, pending=1" as Pending
    state "Sending replies · used=1, pending=0" as Fanout
    [*] --> Free
    Free --> Pending: Accept leader and queue command
    Pending --> Pending: Accept matching follower with room
    Pending --> Fanout: Accept downstream beat
    Fanout --> Fanout: Accept a reply with more readers to serve
    Fanout --> Free: Accept final reader reply
```

The waiting state includes a leader whose command is still queued. A follower can merge on the **same edge** as the downstream response handshake. After that edge, `pending` is clear, so a later read can start a new transaction for the same address if resources permit. A bypass slot follows the same reserve → receive → release lifetime with a single-reader reply. The slot ID becomes reusable after its final upstream reply is accepted. [State updates and reply fanout](rtl/icc_read_coalescer.sv)

### Backpressure and reply routing

- A **stalled command** holds `mem_req_valid`, `mem_req_line`, `mem_req_attr`, and `mem_req_id` stable. A follower can still join a pending entry because it uses only a reader slot.
- The core buffers **one returned beat**. `mem_rsp_ready` goes low while the reply buffer is occupied. When the buffer is empty, a valid incoming response must identify a live pending slot. Downstream can return a command's response on the command acceptance edge or later.
- A **stalled reader** holds `rsp_valid`, `rsp_src`, `rsp_tag`, and `rsp_data` stable. `reply_reader_index` advances only when that reader handshakes. A stalled reader delays later readers of the same beat and holds the buffer needed by other downstream responses.
- `used` and `bypass_used` describe allocated slots. `pending` and `bypass_pending` describe slots waiting for downstream data. This distinction matters after `mem_rsp_valid && mem_rsp_ready`, when the bridge still owes one or more replies.

## 6. Two sockets, one read

In this example, socket A and socket B request the same beat address (`0x123`) with different original tags. A starts with `rsp_ready = 0` and B starts ready. The bridge grants A first and accepts B on a later edge. L2 returns the downstream tag it observed. [Read adapter](rtl/icc_vortex_read_link.sv)

```mermaid
sequenceDiagram
    participant A as Socket A
    participant B as Socket B
    participant I as ICC bridge
    participant L as L2

    A->>I: Accept read for beat 0x123 with tag A
    par Upstream request
        B->>I: Accept same beat with tag B and append follower
    and Downstream command
        I->>L: One read command with bridge ID
    end
    L-->>I: One data beat with the same bridge ID
    Note over A,I: A stalls. Bridge keeps the first reply stable.
    I-->>A: Accept reply with tag A when A becomes ready
    I-->>B: Accept reply with tag B on a later edge
```

In this example, the acceptance of B's read and the transfer of the queued leader command occur on the same edge. The table shows the relevant rising edges and skips the idle edge before the L2 response.

| Edge | Socket side | L2 side | State after the edge |
| --- | --- | --- | --- |
| 0 | A's `req_valid && req_ready` accepts tag A. B holds its request. | The leader command is loaded into the command register. | One pending entry with reader A. |
| 1 | B's request handshakes and adds tag B. | `mem_req_valid && mem_req_ready` sends the leader command. | One pending entry with readers A and B. |
| 3 | The reader list stays allocated. | A response handshakes with that command's ID. | `pending` clears. The reply buffer holds the data. |
| 4–6 | A sees `rsp_valid = 1` and keeps `rsp_ready = 0`. B's reply waits. | `mem_rsp_ready = 0` while the buffer is occupied. | Tag A and its data stay stable. |
| 7 | A raises `rsp_ready` and accepts its reply. | The buffer stays occupied. | The next reader is B. |
| 8 | B accepts its reply with tag B. | The single downstream read is fully served. | ICC frees the slot and can assert `idle`. |

With merging disabled, A and B each receive a downstream ID from the bypass pool. The two cases deliver the same data and original tags to both sockets.

| Example case | Socket requests accepted | L2-facing reads accepted | Socket replies accepted |
| --- | ---: | ---: | ---: |
| Merge enabled | 2 | 1 | 2 |
| Merge disabled | 2 | 2 | 2 |

## 7. Where the other coalescing happens

| Mechanism | Where it runs | Work it can save |
| --- | --- | --- |
| `VX_mem_coalescer` | LSU path inside a core, upstream of L1 | D-cache word requests generated from compatible lane accesses. |
| `VX_cache_mshr` | Inside each enabled cache bank | Lower-level fills for compatible requests that miss the same line and sector. |
| `icc_read_coalescer` | Proposed socket-to-L2 read path inside a cluster | Duplicate read transactions reaching L2 from outstanding requests that share a physical beat. |

`VX_cache_cluster` connects a socket's client ports to its L1 cache wrappers. `VX_cache_wrap` selects the enabled cache and handles the bypass path, including pass-through configurations. `VX_cache` distributes requests across `VX_cache_bank` instances. On a miss, a bank uses its miss status holding register (`VX_cache_mshr`) to track requests awaiting a fill. Compatible same-line, same-sector misses can form a chain and replay from one fill. The L2 wrapper uses this same cache machinery. [L1 cache cluster](../vortex-gpu/hw/rtl/cache/VX_cache_cluster.sv), [Cache wrapper](../vortex-gpu/hw/rtl/cache/VX_cache_wrap.sv), [Banked cache](../vortex-gpu/hw/rtl/cache/VX_cache.sv), [Cache bank](../vortex-gpu/hw/rtl/cache/VX_cache_bank.sv), [MSHR and replay](../vortex-gpu/docs/designs/cache_subsystem.md#45-mshr-and-same-line-chaining)

When tracing an ordinary read in the MSHR, start with `allocate_valid` and `allocate_ready`. `allocate_id` identifies the new slot. `allocate_pending` and `allocate_previd` indicate a matching pending request and its slot. The bank's `finalize_*` signals release a hit's slot or retain and link a pending miss. `fill_valid` and `fill_id` identify the incoming fill and the slot that originated it. `dequeue_valid` and `dequeue_ready` then coordinate consumption of saved requests on the bank's fill-forward or replay path. [VX_cache_mshr.sv](../vortex-gpu/hw/rtl/cache/VX_cache_mshr.sv)

For a read that would hit in L2, ICC can save an L2 input transaction while external fills stay at zero. For two overlapping L2 misses, the native L2 MSHR may already serve both from one fill. Count the socket-to-L2 read handshakes and the L2 memory-side fill requests at their separate observation points.

## 8. Full-GPU integration signals

```mermaid
flowchart LR
    S["Socket ports"] --> Q{"Request format and routing"}
    Q -->|"Selected ordinary reads"| I["ICC adapter"]
    Q -->|"Other traffic"| N["Native path"]
    I --> L["L2 ingress"]
    N --> L
    L -.-> R{"L2 reply route"}
    R -.->|"ICC ID"| I
    R -.->|"Native tag"| N
    I -.-> M["Per-socket response mux"]
    N -.-> M
    M -.-> S
```

This is an integration sketch. Solid arrows are requests, dashed arrows are responses. The cluster must return each response on the path that issued its request. A dedicated L2 input can identify the ICC path by port. A shared input requires an unambiguous routing discriminator and enough tag space to preserve both request namespaces. Each socket's response mux arbitrates between native and ICC replies, holds the selected payload through stalls, and returns `rsp_ready` only to the selected producer.

| Signal or contract | Why it matters |
| --- | --- |
| `l2_link_empty[i]`, `l2_link_busy` | `l2_link_empty[i]` describes occupancy of the native delayed link in both directions. The direct-link branch ties it high. `l2_link_busy` is high if any such link has a buffered transfer. |
| `l2_req_empty` | The L2 wrapper's `req_empty` reports its request-path accounting, including the bypass/memory-side arbitration path where applicable. The coalescer can still owe replies even after its L2-facing read has completed. |
| `per_socket_busy`, `busy` | The cluster combines socket activity, link and wrapper occupancy, and control activity. Include `!idle` from ICC, along with occupancy in any new mux or steering buffers, in drain/busy accounting. |
| `VX_dcr_flush_if.req`, `.done` | The control interface requests a flush and reports completion. `VX_dcr_flush` injects a tagged memory-bus operation with `attr.is_flush` set and holds `done` until `req` drops. Flush ordering must account for earlier reads still queued or awaiting fanout on the ICC path. |
| `reset` | Reset clears ICC IDs and saved readers. Coordinate reset across the participating endpoints or drain first so outstanding downstream replies cannot arrive after their IDs have been cleared or reused. |
| `read_mergeable[p]` | Format qualification is a hardware test. Safe sharing is a separate system policy. Start with a physical beat of immutable input data whose writers are excluded for the duration of the outstanding reads. |

Busy and flush both need visibility into outstanding bridge work. Preserve the native ordering of fences and writes when splitting traffic, including the relative order at any shared port. [Cluster busy reduction](../vortex-gpu/hw/rtl/VX_cluster.sv), [Wrapper request accounting](../vortex-gpu/hw/rtl/cache/VX_cache_bypass.sv), [Flush interface](../vortex-gpu/hw/rtl/interfaces/VX_dcr_flush_if.sv), [Flush injector](../vortex-gpu/hw/rtl/core/VX_dcr_flush.sv), [Cache flush sequence](../vortex-gpu/docs/designs/cache_subsystem.md#6-flush-architecture)

## 9. Counters and verification

| Generic core counter | Event counted |
| --- | --- |
| `stat_leaders` | Acceptance of a read that allocates a tracked entry. |
| `stat_merges`, `stat_cross_src_merges` | Acceptance of a follower, and the subset whose source differs from its leader's source. The adapter exports the subset as `stat_cross_port_merges`. |
| `stat_full_bypass` | Acceptance of a mergeable read routed to bypass because the tracked table is full and a new tracked slot is needed. |
| `stat_reader_bypass` | Acceptance of a mergeable read routed to bypass because the matching pending entry's reader list is full. |
| `stat_nonmergeable` | Acceptance of an ordinary read with merging permission clear. |
| `stat_mem_reads`, `stat_replies` | Downstream command handshakes and upstream reply handshakes. |
| `stat_peak_entries` | Highest observed occupancy of tracked slots, including slots still sending replies. |

After a full drain, ignoring counter wrap, the generic core's accounting is

```text
accepted reads = leaders + merges + full-table bypasses
                 + reader-limit bypasses + nonmergeable reads
L2-facing reads = accepted reads - merges
socket replies  = accepted reads
```

From `icc_rtl/`, `make test` runs the standalone coalescer test with Verilator. It exercises full-table hits, reader-limit bypass, out-of-order replies, a merge on the same edge as a reply, and bypass-credit recovery. [Makefile](Makefile) · [Standalone testbench](tb/tb_icc_read_coalescer.sv)

The formal harness exercises the standalone ICC coalescer. Its scoreboard observes handshakes and maintains its own model of accepted reads and outstanding IDs. It checks unique ID ownership, correct destination and tag, data fanout, payload stability during stalls, and accounting. The bounded drain property assumes an interval with no new reads, ready consumers, and a downstream model serving owed replies. [Core harness](formal/icc_core_formal.sv), [Formal scoreboard](formal/icc_formal_scoreboard.sv), [Formal profiles and results](formal/VERIFICATION.md)

For the first full-GPU comparison, keep the arbitration, ingress port count, and outstanding-read budget the same across runs. Compare immutable shared input against a disjoint-beat control, and record both the L2-facing traffic and the lower-level fills. [Experiment plan in the starter](README.md#interface-contract-and-placement)
