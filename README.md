# Aeron Matching Engine

A limit-order matching engine in Java. The matching core is plain Java with no messaging dependencies. It runs as a replicated state machine on [Aeron Cluster](https://github.com/aeron-io/aeron), with messages encoded in Simple Binary Encoding (SBE).

## Features

- Price-time priority matching with partial fills, and order cancellation
- Deterministic execution: same commands in, same events and book hash out
- SBE message encoding and decoding
- Replicated execution on a three-node Aeron Cluster, with snapshots
- Seeded verifying client, golden-hash test and a scripted failover run

## Roadmap

| Stage                                                                | Tag      | Status  |
| -------------------------------------------------------------------- | -------- | ------- |
| Order book: limit orders, price-time priority, partial fills, cancel | `v1.0`   | Done    |
| SBE schema, generated codecs, engine adapter                         | `v2.0`   | Done    |
| Single-node Aeron Cluster service                                    | `v3.0`   | Done    |
| Three-node cluster with leader election                              | `v3.1`   | Done    |
| Snapshots, state hash, replay determinism, benchmark baseline        | `v4.0`   | Done    |
| Verification evidence, README, log-line fix                          | `v4.0.1` | Done    |
| Golden-hash test, verifying client, scripted failover run            | `v4.0.2` | Done    |
| Permanent order IDs in snapshots and state hash                      | `v4.1`   | Planned |
| Sorted output order for IDs                                          | `v4.2`   | Planned |
| Allocation reduction, measured against baseline                      | `v4.3`   | Planned |
| Market orders                                                        | Later    | Planned |

## Architecture

```text
cluster   Aeron: ClusterNode, MatchingService, OrderClient, VerifyingClient
   |
codec     SBE schema, generated codecs, EngineAdapter, BookSnapshot
   |
engine    OrderBook, Order, Level, Event, NewOrder, Side
```

Dependencies point downward only. `engine` has no Aeron or SBE imports, so the matching logic is tested with plain JUnit. The engine is deterministic (no clock, no randomness, integer math), so every node produces the same events from the same log.

One order, end to end:

```text
OrderClient -> cluster ingress -> MatchingService -> EngineAdapter (decode)
  -> OrderBook.submit -> List<Event> -> EngineAdapter (encode) -> cluster egress -> OrderClient
```

Design decisions: integer prices and quantities (no floating point); invalid input produces a `REJECTED` event, not an exception; `Event` maps field for field onto the SBE `ExecutionReport`.

## Build and Test

Requires JDK 21 and Gradle 9.x (Aeron 1.46.0, SBE 1.33.0, Agrona 1.23.0).

```bash
gradle build
```

## Run the Cluster

Delete `cluster/cluster-data` for a clean book, then start three nodes, each in its own terminal, within a few seconds of each other:

```bash
gradle :cluster:runNode -Pnode=0
gradle :cluster:runNode -Pnode=1
gradle :cluster:runNode -Pnode=2
```

Add `-Plog=true` to print each applied command with the node's book hash. Then send orders:

```bash
gradle :cluster:runClient
```

The book belongs to the cluster, not the client, so a second run matches against the first run's leftovers.

Take a snapshot on the leader with `gradle :cluster:snapshot -Pnode=N`. Restarting a node with the same `runNode` command loads it.

After a force-kill, wait longer than the media driver timeout (10 s) before restarting a node in the same data directory. Starting sooner fails with `active driver detected`.

## Verification

- **Normal run** (`runNode` x3, `runClient`): three nodes elect a leader, replicate every order, and end on the same book hash.
- **Failover run** (`run-failover.ps1`): the same cluster, with failures added: force-kill the leader, rejoin it, snapshot, restart everything. Every reply is checked against a local reference book, and every node's hash against the reference hash.

`gradle :cluster:runVerify -Pseed=7 -Pfrom=0 -Pto=1000` sends a seeded stream of orders and cancels and checks every reply against a local reference book. `ClusterScenarioGoldenTest` checks the recorded book hashes on every build.

`docs/evidence/run-failover.ps1` runs the failover scenario in one terminal: baseline, force-kill the leader, rejoin, snapshot on the new leader, full restart. Logs are in `docs/evidence/failover/`.

### Reproduce the failover run

Windows PowerShell, from the repository root, with nothing else using ports 9000 to 9300:

```powershell
gradle build
powershell -ExecutionPolicy Bypass -File .\docs\evidence\run-failover.ps1
```

It prints PASS or FAIL per check and ends with `ALL 24 CHECKS PASSED` on success. Warning: it force-kills JVMs running `engine.cluster.ClusterNode`, deletes `cluster/cluster-data`, and moves any existing `docs/evidence/failover` to `failover-old-<timestamp>`. Close other Gradle builds and your IDE's Java activity first. The run takes several minutes. The script is Windows-only.

Observed: the script ran three times. Baseline, leader kill, rejoin and snapshot passed all three times, with a new leader after 11.5 s, 11.8 s and 11.5 s. The full restart passed on the third run; the first two attempts failed because of the test harness (a broken Gradle build state, then a restart inside the driver timeout).

Not shown: a leader killed during client traffic, network partitions, or behavior on more than one machine.

## Known Limitations

- The order book allocates on every call.
- Order IDs can be reused once an order has been filled or cancelled.
- Limit orders only. Cancel is O(n) within a price level.
- Snapshots are triggered manually.
- The state hash is a fingerprint, not a cryptographic digest.
- Cluster behavior is checked by a script run by hand on one machine, not by automated cluster tests.
- Benchmark numbers (`gradle :bench:runBench`) are not yet backed by saved run logs.