# Milestone 0 — Data-source validation findings

Status: **complete, exit criteria met** · 2026-07-11
Machine: Apple Silicon, macOS 26 SDK, Command Line Tools, Swift 6.3.3

M0's job (design §8) was to prove — with reusable, tested code, not a
throwaway prototype — whether macOS can give NetPeek per-process/per-flow
network byte counts unprivileged. **It can, via ntstat.** All claims below
are backed by passing tests in `NetPeekCore` (`Scripts/run-tests.sh`).

## Verdict

| Question | Answer | Evidence |
|---|---|---|
| Per-process byte counts from public API? | **No** | `proc_pid_rusage` has no network fields (all rusage_info_v0–v6); `PROC_PIDFDSOCKETINFO` has no cumulative bytes (design §3.1) |
| System-wide rates, public + wrap-safe? | **Yes** | `InterfaceSampler` (sysctl NET_RT_IFLIST2 → if_data64); test moves counters by a known loopback payload |
| Connection enumeration per PID, public? | **Yes** | `ConnectionEnumerator` (libproc); test finds our own loopback TCP connection with correct ports |
| Per-flow bytes + PID, unprivileged? | **Yes, via ntstat** | `NTStatClient`; live test finds our loopback flow by port, confirms pid attribution, and reads **tx = exactly the bytes we sent** |
| ntstat entitlement-gated on macOS 26? | **No** | Rejections were EINVAL/ENOENT (layout), never EPERM/EACCES — access is unprivileged |

## Wire-protocol facts pinned during M0

These were **wrong in the headers I reconstructed from memory** and only the
live spike caught them. All are now encoded in `CNetPeek.h` /
`NTStatClient.swift` with the reasoning inline.

- **`ADD_ALL_SRCS` (type 1002)**: provider field is at **offset 32**, total
  length **56 bytes**: `{ hdr(16), filter u64 @16, events u64 @24,
  provider u32 @32, pid s32 @36, uuid[16] @40 }`. Found by sweeping the
  provider offset until the kernel returned SUCCESS + SRC_ADDED instead of
  EINVAL/ENOENT.
- **`SRC_ADDED` (type 10001)**: **srcref first** — `srcref u64 @16,
  provider u32 @24`, 32 bytes total. (My initial guess had provider first;
  a raw dump showed srcrefs incrementing 1,2,3,… at offset 16.)
- **`SRC_COUNTS` (type 10004)**: `srcref @16`, then counts block at offset
  **32** when length ≥ 144 (an 8-byte `event_flags` precedes it) or **24**
  when length 136; within the block `rxbytes @+8`, `txbytes @+24`. Verified
  tx == payload exactly.
- **`SRC_DESC` (type 10003)**: `srcref @16`, descriptor payload from offset
  24 (384 bytes for TCP). Contains remote/local sockaddrs and the owning
  pid.
- **Request/response model**:
  - `SRC_ADDED` broadcasts carry `context = 0`.
  - Subscribe's `SUCCESS` echoes the request context but arrives **after**
    the whole SRC_ADDED burst — so consume until SUCCESS(context).
  - `QUERY_SRC(ALL)` and `GET_SRC_DESC(ALL)` return every source's
    counts/descriptor then a `SUCCESS(context)` terminator — **fast, one
    round trip**.
  - **Per-source `GET_SRC_DESC` has no SUCCESS ack** — waiting for one costs
    a full timeout per source (this turned a 0.4 s test into 326 s before
    switching to the bulk wildcard form). Production must use bulk requests.

## Consequences for the plan

- **Distribution**: ntstat is a private interface and unavailable under the
  App Sandbox → **direct distribution (notarized DMG)** is the default, which
  also matches the post-v1 blocking feature. Revisit at M4 (design §3.3).
- **Layout-drift guard**: send-side structs are pinned in C (compiler-checked
  ABI); receive-side parsing is adaptive (offsets keyed off message length).
  The live tests are the regression oracle — if a future macOS changes a
  layout, `Scripts/run-tests.sh` fails loudly.
- **M1 cadence**: flow data is push-based; the SRC_ADDED/SRC_REMOVED stream
  drives a `DispatchSource`, and counts are pulled with a single
  `QUERY_SRC(ALL)` per UI tick — no per-flow polling, protecting the wakeup
  and CPU budgets (design §7).

## Toolchain note

`swift test` can't run here (SwiftPM's test runner needs XCTest, absent from
Command Line Tools). `Scripts/run-tests.sh` compiles the same swift-testing
files against the CLT-bundled `Testing.framework` + macro plugin and runs
them. **Full Xcode is still required before M1** (app target, signing,
MenuBarExtra). Once installed, plain `swift test` also works.
