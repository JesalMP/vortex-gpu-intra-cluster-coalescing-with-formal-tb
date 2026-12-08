# ICC formal verification

## Reproduce the runs

Run from the repository root with JasperGold on your `PATH`. The formal runner analyzes `rtl/icc_read_coalescer.sv` and its two local verification files.

```sh
make formal
make formal FORMAL_PROFILE=odd
```

| Profile | Coalescer configuration |
|---|---|
| `min` | One tracked entry, one reader per entry, one bypass entry |
| `small` | Default proof profile with two entries, two readers per entry, and two bypass entries |
| `odd` | Three entries, three readers per entry, and two bypass entries |
| `rtl` | Coalescer RTL defaults, including 512-bit data and 32-bit counters |

The runner writes `build/formal/<profile>/icc_<profile>.rpt`. The report distinguishes unbounded proofs, counterexamples, undetermined assertions, and reachable covers.

## What the harness proves

The scoreboard reconstructs accepted reads from ready/valid handshakes. It tracks logical groups independently of the DUT ID allocator, associates each group with its observed downstream ID, and checks that replies preserve each requester's source, full tag, and data. [Core harness](icc_core_formal.sv) · [Scoreboard](icc_formal_scoreboard.sv)

The environment assumes upstream requests and memory responses stay stable while stalled. Every memory response corresponds to a command accepted that cycle or earlier and carries its original ID. Memory can reorder responses and return at most one per command. Backpressure is unrestricted in the safety properties. The bounded drain check applies during a service window with no new requests, ready sinks, and a memory peer that offers a response whenever it owes one.

Cover goals exercise full-table and reader-limit bypass, credit recovery, same-cycle merge and fill, out-of-order fills, stalls, reset while occupied, and counter wrap in the narrow-counter profiles.

## JasperGold result on Olympus

| Profile | Tool | Assertions | Cover goals | Proof run |
|---|---|---:|---:|---:|
| `small` | JasperGold 2024.09 | 23 proven unbounded | 45 reached | About 105 s |

The initial `small` run left `a_drained_accounting` undetermined at the 900-second limit. The revised scoreboard proves command conservation from the command buffer occupancy, reply conservation from a handshake credit ledger, and agreement between that ledger and the remaining reader lists. These three invariants imply the original accounting equations at idle. The completed run above used the revised properties.
