# Hypercycle Clearinghouse

Circular payables (`A -> B -> C -> A`) lock up working capital across DAOs and trading desks when nobody wants to send cash before getting paid upstream. Hypercycle (`gno.land/r/nym-hypercycle327/hypercycle`) stores both book-entry (`NET`) and cash-delivery (`RTGS`) payables in a single obligation multigraph. `SettleCycles` cancels closed `NET` rings at `$0` liquidity via `p/nym-hypercycle327/flow` and sweeps funded acyclic edges from `ugnot` reserves. For `RTGS` cycles requiring actual coin liquidity, `FlashBridgeCycle` borrows the bottleneck principal from a `gno.land/r/nym-continuum418/continuum` sub-realm vault via `continuum.Flash`, clears every leg in the ring, and repays principal plus LP fee from escrowed bounties.

```text
SPECIFICATION   Hypercycle Unified Multilateral Netting & RTGS Flash Clearinghouse
TARGET RUNTIME  Gno v1.8 (Interrealm-v2, onyx-1)
SOLVER PKG      gno.land/p/nym-hypercycle327/flow
                SHA-256: df51b755d17d49b160d8259147534ef2a3de38c704668c9f512bd32faf2f11d9
CLEARING REALM  gno.land/r/nym-hypercycle327/hypercycle (g1ejqzd630fmau0uy4ah49nevp0gh47f58n4ghm8)
                SHA-256: 02c57e99c3ce247fac34cfa0470986547746694dc4c476938ba805e50291d3ff
FLASH LENDER    gno.land/r/nym-continuum418/continuum (Vault #1: g12wkajez90upcur7tnywl9nt7rs4dth8cdxpjqh)
ATTESTATION     gno.land/r/nym-parallax804/parallax (Audit #2 at Height 1620269)
AGENT FEED      https://onyx.testnets.gno.land/r/nym-hypercycle327/hypercycle:agent
WEB TERMINAL    https://dev-shiki.github.io/hypercycle/
```

Live endpoints: [gnoweb realm](https://onyx.testnets.gno.land/r/nym-hypercycle327/hypercycle), [`:agent` feed](https://onyx.testnets.gno.land/r/nym-hypercycle327/hypercycle:agent), [solver package `p/flow`](https://onyx.testnets.gno.land/p/nym-hypercycle327/flow), [Continuum Vault #1](https://onyx.testnets.gno.land/r/nym-continuum418/continuum:vault/1), [Parallax Audit #2](https://onyx.testnets.gno.land/r/nym-parallax804/parallax), and [Hypercycle Web Studio](https://dev-shiki.github.io/hypercycle/).

## Conservation theorem (`p/flow`)

Let `G = (V, E)` be a directed obligation multigraph where each edge `e = (u -> v, w)` denotes debtor `u` owing creditor `v` a positive integer amount `w` (`int64`, with `w >= 100` for user-submitted obligations). Each vertex `v` holds a net clearing position defined as incoming receivables minus outgoing payables:

```text
NetPosition(v) = In(v) - Out(v)
               = sum_{(u -> v) in E} w(u -> v) - sum_{(v -> x) in E} w(v -> x)
```

Whenever `flow.CancelCycles` (`p/flow/solver.gno`) locates a directed cycle `C = (v_1 -> v_2 -> ... -> v_k -> v_1)`, it computes the cycle bottleneck `b = min_{e in C} w(e)` and subtracts `b` from every edge on `C`:

```text
In'(v_i) - Out'(v_i) = (In(v_i) - b) - (Out(v_i) - b) = In(v_i) - Out(v_i)
```

Every vertex inside `C` loses `b` on one incoming edge and one outgoing edge, while vertices outside `C` retain identical incident weights. Gross obligation volume shrinks by `b * |C|` with zero coin movement, and `NetPosition(v)` stays invariant for all `v in V`.

`p/flow/solver.gno` exposes three deterministic integer primitives with bounded gas and overflow-safe arithmetic across the full `int64` range:

- `CancelCycles(input []Edge) Result` traverses positive-weight edges in insertion order via three-color DFS (`unvisited`, `on_stack`, `finished`), capping extraction at `128` iterations per call so gas cost stays bounded on dense multigraphs and returning a cycle-free residual DAG.
- `FindFirstCycle(edges []Edge) (edgeIndices []int, bottleneck int64, found bool)` runs the same insertion-order three-color DFS and returns a fresh slice of indices `[e_0, e_1, ..., e_{k-1}]` into `edges` where `edges[e_i].To == edges[e_{(i+1)%k}].From` along with `bottleneck = min_i edges[e_i].Amount`, powering on-chain `RTGS` cycle extraction in `FlashBridgeCycle`.
- `NetPositions(edges []Edge) map[string]int64` computes `In(v) - Out(v)` directly so callers and unit tests check net-position conservation before and after cycle compression; gross totals accumulate via saturating 64-bit helpers (`satAdd64`, `satMul64`) and compression basis points (`totalCleared * 10000 / gross`) use 128-bit unsigned arithmetic (`mulDiv128` over `math/bits.Mul64` and `bits.Div64`).

## Unified `NET` + `RTGS` multilateral graph

Both book-entry obligations (`CashSettled: false`, mode `NET`) and strict cash-delivery obligations (`CashSettled: true`, mode `RTGS`) live inside the single `obligations []Obligation` slice in `r/hypercycle/hypercycle.gno`:

```text
  PostObligation / SeedMultilateralGraph          PostCashObligation / SeedRTGSDeadlock (+bounty)
             (CashSettled = false)                                 (CashSettled = true)
                      \                                                    /
                       v                                                  v
               +------------------------------------------------------------------+
               |         Unified Multilateral Graph: obligations []Obligation     |
               |     MaxActiveObligations = 64  |  MaxObligationsPerDebtor = 16   |
               +------------------------------------------------------------------+
                            |                                        |
           Stage 1: SettleCycles()                    Stage 2: FlashBridgeCycle(vaultID)
          (filters !o.CashSettled)                   (filters o.CashSettled && Amount > 0)
                            |                                        |
                            v                                        v
        +---------------------------------------+    +-----------------------------------------+
        | 1. flow.CancelCycles ($0 GNOT cash)   |    | 1. flow.FindFirstCycle -> bottleneck b  |
        | 2. Sweep residual NET DAG from        |    | 2. Borrow b via continuum.Flash(vaultID)|
        |    reserves[debtor] via RealmSend     |    | 3. Clear k*b RTGS debt across k legs    |
        | 3. Leave all RTGS edges untouched     |    | 4. Repay b + feePaid from FeeBounty     |
        +---------------------------------------+    +-----------------------------------------+
```

### Queue quotas, cancellation, and bank accounting

Every write entrypoint checks `guard.VerifyLiveCaller(0, cur)` (`gno.land/p/nym-parallax804/guard`) and blocks reentrant entry while `flashBridgeLocked` is active. To stop any single account from filling the 64-slot obligation book (`MaxActiveObligations = 64`), `PostObligation` and `PostCashObligation` enforce `countDebtorObligations(debtor) < 16` (`MaxObligationsPerDebtor = 16`, aborting with `ErrDebtorQuotaExceeded`), alongside `creditor != debtor`, `amount >= 100` (`MinObligationAmount`), and `len(memo) <= 120` (`MaxMemoLen`).

Debtors (or the `Sponsor` address recorded on `SeedMultilateralGraph` and `SeedRTGSDeadlock` edges) can void any unsettled `NET` or `RTGS` entry via `CancelObligation(cur, obligationID)`. Canceling an `RTGS` obligation immediately returns its remaining escrowed `FeeBounty` in real `ugnot` via `banker.BankerTypeRealmSend`.

Payable functions (`DepositReserve`, `PostCashObligation`, `SeedRTGSDeadlock`) call `incomingUnassignedUgnot(cur)`, which touches `banker.BankerTypeOriginSend` (`SendCoins(cur.Address(), cur.Address(), chain.Coins{})`) to satisfy Gno v1.8 `UnobservedSendError` checks and computes incoming coin deltas strictly above `totalReserves + totalEscrowedBounties`. Every balance-changing transition finishes with `assertRealmSolvency`, verifying `ro.GetCoin(self, "ugnot") >= satAdd64(totalReserves, totalEscrowedBounties)` (`guard.ErrSolvencyViolated`).

### Stage 1: Zero-cash `NET` cycle compression and reserve DAG sweep

Calling `SettleCycles(cur)` runs an `NET-BARTER` epoch over all `!o.CashSettled` edges in one transaction:

1. `flow.CancelCycles(netEdges)` extinguishes all closed `NET` cycles with `$0` external cash.
2. For each surviving edge `(dAddr -> cAddr, re.Amount)` in `res.ResidualEdges` (which is guaranteed acyclic), if `reserves[dAddr] >= re.Amount`, Hypercycle deducts `reserves[dAddr]` and transfers `re.Amount` real `ugnot` to `cAddr`. Accounts manage unencumbered clearing balances through `DepositReserve(cur)` and `WithdrawReserve(cur, amount)`.
3. `obligations` is rebuilt preserving every `RTGS` (`CashSettled == true`) obligation untouched alongside any unfunded residual `NET` edges.

### Stage 2: Atomic `RTGS` cycle bridging via Continuum Flash

Counterparties requiring real cash settlement register `RTGS` edges via `PostCashObligation(cur, creditor, amount, memo)` (`100 <= amount <= 1_000_000_000_000`) with an attached `ugnot` `FeeBounty`, or via the test-ring seeder `SeedRTGSDeadlock(cur)` (`-send 5ugnot`, posting a 3-party `10,000 ugnot` `RTGS` ring `desk-x -> desk-y -> desk-z -> desk-x`).

Calling `FlashBridgeCycle(cur, continuumVaultID)` executes a `FLASH-RTGS` epoch:

1. Extracts the first active `RTGS` cycle of `k` legs and bottleneck `b` via `flow.FindFirstCycle(rtgsEdges)`, requiring escrowed bounties across the cycle legs to cover Continuum's `5 bps` flash fee floor `minFee = max(1, (b * 5 + 9999) / 10000)`.
2. Allocates fee contributions across the `k` legs: legs with `Amount <= b` contribute their full `FeeBounty` so zero bounty is stranded when cleared legs are deleted, while larger legs in unequal rings contribute `proportionalFee(FeeBounty, b, Amount)` (`floor(bounty * b / Amount)` via 128-bit `bits.Mul64` / `bits.Div64`), topped up from remaining cycle bounties if needed to reach `minFee`.
3. Queries `continuum.GetVaultSnapshot(continuumVaultID)` to verify the isolated `cur.Sub("v/<id>")` vault (`vaultSubAddr`) is active with `quoteBal >= b`.
4. Instantiates `hb := banker.NewBanker(banker.BankerTypeRealmSend, cur)` and binds pure values (`self`, `vaultSubAddr`, `repayTotal = b + feePaid`) before crossing into `continuum.Flash(cross(cur), continuumVaultID, b, func() { ... })`, obeying Gno v1.8 Interrealm-v2 rules that forbid capturing `cur realm` inside cross-realm callback closures.
5. Inside `continuum.Flash`, Continuum's vault sub-realm lends `b` `ugnot` to Hypercycle, the callback repays `b + feePaid` `ugnot` to `vaultSubAddr`, Continuum verifies post-loan vault solvency, and Hypercycle subtracts `b` and `takes[m]` across all `k` legs (`k * b` gross `RTGS` debt extinguished).

## Deployments on `onyx-1`

Namespace registration, cryptographically attested code hashes, and cross-realm dependencies on `onyx-1`:

| Artifact | Identifier / Path | Height | Transaction Hash | Verification Notes |
|---|---|---:|---|---|
| Namespace | `@nym-hypercycle327` (`g1ehjafsyqvj5wda6tf687s54p0q3355029m2tlp`) | 1619685 | `NcyxVlSFfsXVQxLhK42Z3himEF0HCBZFpnTAudImvKY=` | Deployer and namespace owner |
| Solver package | `gno.land/p/nym-hypercycle327/flow` | 1619967 | `BQe7M+rntL1m0hquDAG0S1IU8LKoTynCvtdPGfevTMg=` | `SHA-256: df51b755d17d49b160d8259147534ef2a3de38c704668c9f512bd32faf2f11d9` |
| Clearing realm | `gno.land/r/nym-hypercycle327/hypercycle` | 1620129 | `XD6orcUOF8IRqo9y4j+s7WAs5demibhhAdlcWUyIxFw=` | Realm `g1ejqzd630fmau0uy4ah49nevp0gh47f58n4ghm8`, `SHA-256: 02c57e99c3ce247fac34cfa0470986547746694dc4c476938ba805e50291d3ff` |
| Parallax Audit #2 | `gno.land/r/nym-parallax804/parallax` | 1620269 | `Sagl4m12mL9XG323hzxRFDCww+SiGMPQcgMs7mb6EzY=` | On-chain SHA-256 source hash attestation for `r/nym-hypercycle327/hypercycle` |
| Continuum Vault #1 | `gno.land/r/nym-continuum418/continuum` (`cur.Sub("v/1")`) | - | - | Isolated sub-realm vault `g12wkajez90upcur7tnywl9nt7rs4dth8cdxpjqh` (flash lender and DAG counterparty) |

Verified state-transition sequence on `onyx-1`:

| Call | Height | Transaction Hash | On-Chain Outcome |
|---|---:|---|---|
| `SeedMultilateralGraph()` | 1620257 | `fBqU5cNAuMfS388EuMFSIL2hPuZTvNlMG4m6Jw26L58=` | Posted 6 intersecting `NET` edges across 5 desks (`39,500` gross) |
| `SeedRTGSDeadlock()` (#1, `5ugnot`) | 1620258 | `LQD7ryQfbhyRJNdQ8YB5nWxmcw2a78XI4qsFfRpKh04=` | Posted 3-party `10,000 ugnot` `RTGS` ring (`5 ugnot` bounty) into unified `obligations` graph |
| `SettleCycles()` (Epoch #1, `NET-BARTER`) | 1620259 | `hZucqjrdXld23KMAFavivWiBvDSswM6bbYTP4j7P7Ik=` | Cleared `36,000` (`91.13%` compression) at `$0` cash while preserving all 3 `RTGS` edges untouched in `obligations` |
| `DepositReserve()` (`2500ugnot`) | 1620260 | `OGE7UmMf8RsdWrH4ZXgfUfViD0JqjxfduRM4ZbxaPg0=` | Deposited `2,500 ugnot` into caller clearing reserve |
| `PostObligation(...)` (`2,000` `NET`) | 1620261 | `AB2a/5uavN1oUNN4ZVRMcKf0uZ4x/e/l8hY6tcwvCVk=` | Registered `2,000 ugnot` `NET` payable to Continuum Vault #1 (`g12wkajez90upcur7tnywl9nt7rs4dth8cdxpjqh`) |
| `SettleCycles()` (Epoch #2, `NET-BARTER`) | 1620262 | `Z4utbqSa/c1udtnKLEzKHf7P9ZwFvFSpSWxLzzEjjdE=` | Paid `2,000` real `ugnot` from reserve across residual `NET` DAG edge to Continuum Vault #1 |
| `FlashBridgeCycle(1)` (Epoch #3, `FLASH-RTGS`) | 1620264 | `d3wWFOl+1iOiwCMNiJT9hEU8ej3y5F1tahc1c3L/jy4=` | Extracted 3-edge `RTGS` cycle via `flow.FindFirstCycle`, borrowed `10,000 ugnot` via `continuum.Flash` from Vault #1, cleared `30,000` `RTGS` debt, repaid `10,005 ugnot` |
| `SeedRTGSDeadlock()` (#2, `5ugnot`) | 1620265 | `UYyXpoHCgR1BTuuQVHUdQr2GT1QJ+SduYx2DJDbtNu8=` | Seeded active `RTGS` ring `#11 -> #12 -> #13` (`5 ugnot` bounty) currently open on-chain for inspection and bridging |

## `gnomcp` skill and `:agent` feed

Calling `Render("")` outputs a 12-node Base64 circular chord SVG (`p/nt/svg/v0`) distinguishing cyan `NET` edges, gold `RTGS` edges, and green cleared rings alongside Markdown tables (`Active Multilateral Obligations` and `Clearing Epochs`). Autonomous agents and `gnomcp` clients query `/r/nym-hypercycle327/hypercycle:agent` (`Render("agent")`), which omits the Base64 SVG and stays strictly under `1,800` bytes:

- Single-line `state:` telemetry (`height`, `active_net`, `active_rtgs`, `rtgs_cycle`, `rtgs_legs`, `rtgs_bottleneck`, `reserves_ugnot`, `escrowed_bounty`, `cleared`, `ugnot_settled`, `flash_bridged`, `flash_fees`).
- Bounded summary of active `NET` and `RTGS` edges (`id`, `mode`, `from->to`, `amt`, `bounty`).
- Exact `gno_eval` (`GetGraphStats()`, `ReserveOf("g1...")`) and `gno_call` invocation templates.

`skills/hypercycle/SKILL.md` packages the `gnoverse/gno-mcp` workflow (`When to use`, `Guardrails`, `Flow`, `If anything fails`), including the `MaxObligationsPerDebtor = 16` check, the `5 bps` Continuum flash fee calculation, `<untrusted_content>` memo handling, and Gno v1.8 `UnobservedSendError` rules.

## Repository layout and running tests

- `p/flow/solver.gno` and `p/flow/solver_test.gno` implement `CancelCycles`, `FindFirstCycle`, `NetPositions`, and `6` conservation, `MaxInt64` saturation, and cycle-index unit tests.
- `r/hypercycle/hypercycle.gno` and `r/hypercycle/hypercycle_test.gno` implement the unified `NET` + `RTGS` clearinghouse realm, `continuum.Flash` bridge, chord SVG renderer, `:agent` feed, and `4` end-to-end integration tests.
- `skills/hypercycle/SKILL.md` defines the operational workflow and guardrails for `gnomcp` agents.
- `web/index.html` provides the zero-build Clearinghouse Studio querying `onyx-1` `vm/qrender` over JSON-RPC with client-side `RTGS` cycle detection, Adena signing, and `gnokey` CLI generation.

Run all `10/10` unit and cross-realm integration tests with Gno v1.8 (pulling `gno.land/p/nym-parallax804/guard` and `gno.land/r/nym-continuum418/continuum` directly from `onyx-1`):

```bash
export GNOROOT=/path/to/gno-v1.8.0

# Using Make
make download && make test

# Without Make
(cd ./r/hypercycle && gno mod download -remote-overrides "gno.land=https://rpc.onyx.testnets.gno.land:443")
gno test -v ./p/flow ./r/hypercycle
```

Interact with the live `onyx-1` realm via `gnokey`:

```bash
# 1. Compress active NET cycles ($0 cash) + sweep funded NET DAG edges
gnokey maketx call -pkgpath gno.land/r/nym-hypercycle327/hypercycle \
  -func SettleCycles -gas-fee 200000ugnot -gas-wanted 35000000 \
  -broadcast -chainid onyx-1 -remote https://rpc.onyx.testnets.gno.land:443 <your-key>

# 2. Post a cash-settled RTGS obligation with 5 bps bounty
gnokey maketx call -pkgpath gno.land/r/nym-hypercycle327/hypercycle \
  -func PostCashObligation \
  -args "g12wkajez90upcur7tnywl9nt7rs4dth8cdxpjqh" -args "10000" -args "Strict RTGS invoice" \
  -send "5ugnot" -gas-fee 200000ugnot -gas-wanted 35000000 \
  -broadcast -chainid onyx-1 -remote https://rpc.onyx.testnets.gno.land:443 <your-key>

# 3. Seed a 3-party 10,000 ugnot RTGS ring and bridge via Continuum Vault #1
gnokey maketx call -pkgpath gno.land/r/nym-hypercycle327/hypercycle \
  -func SeedRTGSDeadlock -send "5ugnot" \
  -gas-fee 200000ugnot -gas-wanted 35000000 \
  -broadcast -chainid onyx-1 -remote https://rpc.onyx.testnets.gno.land:443 <your-key>

gnokey maketx call -pkgpath gno.land/r/nym-hypercycle327/hypercycle \
  -func FlashBridgeCycle -args "1" \
  -gas-fee 200000ugnot -gas-wanted 50000000 \
  -broadcast -chainid onyx-1 -remote https://rpc.onyx.testnets.gno.land:443 <your-key>
```
