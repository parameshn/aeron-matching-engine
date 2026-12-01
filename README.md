# Aeron Matching Engine

A limit-order matching engine in Java. The matching core is plain Java with no messaging dependencies. It runs as a replicated state machine on [Aeron Cluster](https://github.com/aeron-io/aeron), and its messages are encoded with Simple Binary Encoding (SBE).

## Features

- Price-time priority matching with partial fills
- Order cancellation
- Deterministic execution
- SBE message encoding and decoding
- Replicated execution on a three-node Aeron Cluster
- Book snapshots
- Latency benchmark (HdrHistogram)
- Unit, codec round-trip, adapter and replay determinism tests

## Architecture

```text
cluster   Aeron: ClusterNode, MatchingService, OrderClient
   |
   v
codec     SBE schema, generated encoders/decoders, EngineAdapter, BookSnapshot
   |
   v
engine    OrderBook, Order, Level, Event, NewOrder, Side
```

Dependencies point downward only. `engine` has no Aeron or SBE imports, so the matching logic is tested with plain JUnit.

One order, end to end:

```text
OrderClient → cluster ingress → MatchingService → EngineAdapter (decode)
    → OrderBook.submit → List<Event> → EngineAdapter (encode)
    → cluster egress → OrderClient
```

## Replicated State Machine

| Rule                                        | Where                                                                     |
| ------------------------------------------- | ------------------------------------------------------------------------- |
| State is encoded internally                 | `OrderBook` owns all state; snapshot and restore via `BookSnapshot`       |
| Each command addresses one method           | `EngineAdapter` maps `NewOrder` to `submit` and `CancelOrder` to `cancel` |
| Methods are deterministic                   | No clock or randomness, integer math, replay determinism tests            |
| Commands mutate state and/or produce events | `List<Event>` encoded as `ExecutionReport`                                |

## Requirements

- JDK 21
- Gradle 9.x
- Aeron 1.46.0, SBE 1.33.0, Agrona 1.23.0 (upgrade together)

## Build and Test

```bash
gradle build
```

## Run the Cluster

Delete `cluster/cluster-data` first for a clean book. Start three nodes, each in its own terminal, within a few seconds of each other:

```bash
gradle :cluster:runNode -Pnode=0
gradle :cluster:runNode -Pnode=1
gradle :cluster:runNode -Pnode=2
```

Two of three nodes must be up to elect a leader. When each prints `Node N running`:

```bash
gradle :cluster:runClient
```

Expected output on an empty book:

```text
ACCEPTED  order=1 counterparty=0 price=100 qty=5
TRADE     order=2 counterparty=1 price=100 qty=3
TRADE     order=3 counterparty=1 price=100 qty=2
ACCEPTED  order=3 counterparty=0 price=105 qty=2
```

The book belongs to the cluster, not the client. Running the client again without clearing `cluster-data` matches against the leftover orders.

### Logging and Snapshots

Add `-Plog=true` to a `runNode` command to print each applied command with the node's book hash.

Snapshot on the leader (`-Pnode=N`, where N is the leader; a non-leader replies with the leader's ID):

```bash
gradle :cluster:snapshot -Pnode=0
```

Restart a node with the same `runNode` command to load the snapshot.

### Replication Logs

Identical on nodes 0, 1 and 2 (`docs/evidence/`):

| Log position | Resting | Book hash          |
| -----------: | ------: | ------------------ |
|          352 |       1 | `5e03fffffe8409a6` |
|          480 |       1 | `5e03fffffe8409a3` |
|          608 |       1 | `5e03fffffe84ef3b` |
|          960 |       1 | `5e03fffffe8409a4` |
|         1088 |       0 | `0003ffffffffffe5` |
|         1216 |       1 | `5e03fffffe84ef3d` |
|         1664 |       1 | `5e03fffffe8409a2` |
|         1792 |       1 | `5e03fffffe847adc` |
|         1920 |       2 | `bc03eb1bdfd516b4` |

Snapshot written by all three nodes after position 1216 (`hash=5e03fffffe84ef3d`).

Node 2 restarted, loaded the snapshot, applied only positions 1664, 1792 and 1920, and ended at `bc03eb1bdfd516b4`.

## Benchmark

Run the benchmark:

```bash
gradle :bench:runBench
```

`OrderBook.submit`, one thread, in-process, synthetic crossing-heavy workload. AMD Ryzen 7 7840HS, Temurin 21.0.11, 1 GB heap. Timer overhead is included.

| Metric              |           Run 1 |           Run 2 |
| ------------------- | --------------: | --------------: |
| Throughput (approx) | 3,208,361 ops/s | 3,300,099 ops/s |
| p50                 |          200 ns |          200 ns |
| p99                 |          700 ns |          700 ns |
| p99.9               |        3,001 ns |        1,900 ns |
| p99.99              |       37,023 ns |       14,807 ns |
| Max                 |   43,712,511 ns |   41,811,967 ns |
| Allocated per op    |       338 bytes |       338 bytes |
| GC collections      |      7 (167 ms) |      8 (188 ms) |

## Design Decisions

- **Deterministic engine:** No clock or randomness, so every node produces the same events from the same log.
- **Integer prices and quantities:** No floating point.
- **Bad input becomes an event:** Invalid orders produce `REJECTED`, not an exception.
- **Flat event shape:** `Event` maps field for field onto the SBE `ExecutionReport`.
- **Reused codec objects:** `EngineAdapter` creates its encoders and decoders once.

## Known Limitations

- The order book allocates on every call (events, orders, boxed keys).
- Order IDs can be reused once an order has been filled or cancelled.
- Limit orders only: no market orders or order modification.
- Cancel is O(n) within a price level.
- Snapshots are triggered manually.
- Failover and snapshot restart were checked manually with saved logs, not automated cluster tests.
- The recorded evidence has node 0 as leader throughout; failover behavior is not yet verified.

Run logs, node comparison output, snapshot evidence and benchmark results are in `docs/evidence/`.

## Roadmap

| Stage                                                                      | Tag      | Status      |
| -------------------------------------------------------------------------- | -------- | ----------- |
| Order book: limit orders, price-time priority, partial fills, cancellation | `v1.0`   | Done        |
| SBE schema, generated codecs, engine adapter                               | `v2.0`   | Done        |
| Single-node Aeron Cluster service                                          | `v3.0`   | Done        |
| Three-node cluster with leader election                                    | `v3.1`   | Done        |
| Snapshots, state hash, replay determinism, benchmark baseline              | `v4.0`   | Done        |
| Verification evidence, README, log-line fix                                | `v4.0.1` | In progress |
| Permanent order IDs in snapshots and state hash                            | `v4.1`   | Planned     |
| Sorted output order for IDs                                                | `v4.2`   | Planned     |
| Allocation reduction, measured against baseline                            | `v4.3`   | Planned     |
| Recorded failover verification, market orders                              | Later    | Planned     |