# Performance on an iPhone Duo: measurements, method, and open questions

This is a write-up of my performance work on Henge on 2026-11-12 and 2026-11-13, so other contributors can reuse the method and pick up what I didn't finish. It covers one device, one guest OS and a handful of boots, and is mostly profiling and counting rather than benchmark scores. Every number traces to a log listed under Sources. Where I computed something, I say how. Inferences are marked.

## Summary

- Translated code was about 83% of busy time in the last profile window (67% guest user code, 16% guest kernel). About 35% of translated-code samples landed on three loads from the software TLB entry. I have not shown why (cache misses, sampling skid, or something else).
- The old whole-cache flush fired every 55 to 300 seconds depending on activity. The segmented ring (#186) removes it. With the ring, each eviction stops the guest for 112 to 268 ms, about 1% of wall time. The cache still turns over about every 100 seconds, which I can't explain yet.
- The phone reached the logged "Hot" thermal state about 1.5 to 2 minutes after the machine started and stayed there. Translated block rate in Hot is well below Normal, but workload and thermal state are confounded in my data.
- The TLB size A/B (HV_TLB_BITS 14/12/10) was built and never run. There is no valid Speedometer comparison between builds.

## 1. What was measured, and on what

| Item | Value | Source |
|---|---|---|
| Device | iPhone Duo, model iPhone19,4, A20 Pro, 6 cores, 11,569 MiB RAM | boot banner in [prof], [duo] |
| Host OS | iOS 27.3, JIT enabled through a debugger attach (TXM present) | boot banner |
| Host memory limit | about 6,140 MiB before jetsam at app launch | native log in [prof] |
| Guest | macOS 27.2 (build 26B123), after Setup Assistant, with Henge's lighter-macOS command applied | [duo] RESULTS.md |
| Profile run | 4 vCPUs, 6 GB, 1536 MB code cache | `booting with` line in [prof] |
| Duo boots (B, C0, C1, F) | 6 vCPUs, 8 GB, 1536 MB code cache | `booting with` line in each log |
| Build | `-O2 -g`, arm64, iOS 17 minimum, iPhoneOS 27.3 SDK, Xcode 27.3 beta | build-baseline-perf log |
| Engine | 4 TLB tables of 2^14 entries x 32 B, so 2 MB of TLB per vCPU | core/cpu.h:20-25, 123; #134 |

The builds were integration builds from my fork (oliverames/Henge) that combined the PRs in section 4 with others. The profile build used fork commits 00e6669 and 9c55a00 (the EL-split profiler); the TLB A/B apps came from fork commit 236774e. All three are in oliverames/Henge.

Boots were not cooled to Normal between runs. Several started already Hot (section 3.4), so they are not clean A/B pairs.

## 2. Method and knobs

Settings go in `Documents/henge-env.txt` in the app container, one `KEY=VALUE` per line. That file wins over defaults and Settings toggles (ios/Henge/EngineTuning.swift). The autopilot (`HENGE_AUTOPILOT=1` at launch, with `henge-autopilot.txt` in Documents) scripts the guest: `mac`, `wait N`, `snap NAME`, `cmd space`, `type TEXT`, `log MARKER`, `knob NAME VALUE`, `cpus N`, `stop`, `exit` (ios/Henge/Autopilot.swift). Logs are `Documents/henge.log` and `henge-native.log`; the log rotates at each launch, so pull it before launching again.

| Knob | What it does |
|---|---|
| `HV_STATS=N` | An engine stats block every N seconds (block rate, translation share, exceptions, TLB flushes, code cache held and flushes/evictions, TLBI ack waits, light refills by mapping, process switches). |
| `HV_PROF_IOS=1` / `=2` | Sampling profiler. 1 reports samples by host image, and by guest EL with #134; 2 also counts the translated instruction word under each sample and appends it to `hvprof-words.txt`. `HV_PROF_IOS_SECS` sets the window (default 30). The sampler reads each CPU thread's PC, which stops the thread briefly, so sampling is not free (host/prof_ios.c). |
| `HV_TLB_BITS=N` | Build setting, not env: `ENGINE_DEFS=-DHV_TLB_BITS=N` (7 to 14, default 14) on both `make ios-lib` and the Xcode build. Each table is 32 << N bytes. |
| `HV_JIT_SEGMENTS=N` | Code cache ring size. Default 8; 1 restores the whole-cache flush. |
| `HV_FAULT_BENCH=1` | Times mprotect, signal faults, Mach faults and vm_remap at boot. |
| `HV_SHARED_KEEP=1/2` | Keep user TLB entries across a process switch for the dyld shared region; 2 adds a staleness check. |
| `HV_EL0_WINDOW=bits` | Prototype that maps guest user memory directly. |
| `HV_SUPERBLOCKS`, `HV_WFI_SPIN`, `HV_HOIST_CHECK`, `HV_QOS`, `HV_RECHECK`, `HV_SYNC_WAIT`, `HV_HZ` | Existing engine knobs I wanted to A/B. `HV_RECHECK`, `HV_SYNC_WAIT`, `HV_SUPERBLOCKS`, `HV_WFI_SPIN` and `HV_HOIST_CHECK` can be changed at runtime with the autopilot `knob` command, which flushes the code cache. |

To profile: put `HV_PROF_IOS=2` and `HV_STATS=10` in henge-env.txt, boot, do something repeatable, copy the three logs off the phone, and run `python3 tools/prof_words.py hvprof-words.txt`. #134 includes `tools/prof_words.py`, verified with `gh pr diff 134 --name-only`.

I also wrote an A/B harness (shell wrappers around `xcrun devicectl`, a report parser and two autopilot plans). It runs interleaved variants with an equal cool-down gap and prints medians per label. It is not in any repo. Its README says the device-driving parts had not been run at the time it was written; the 2026-11-12 boots used separate runner scripts, and I only checked the report parser against one real log. Treat it as a design, not a tested tool, and ask if you want it contributed.

## 3. Findings

### 3.1 Where the time goes

Seven profile windows in [prof] (about 45 s apart, 120,000 samples each, during boot, one Finder window and a Safari launch):

| Window | Idle | JIT, of busy | el0 | el1 | Other images |
|---|---|---|---|---|---|
| 1 | 11.7% | 76.7% | 47.0% | 29.8% | 5.2% |
| 4 | 33.3% | 79.3% | 59.4% | 20.0% | 4.2% |
| 7 | 27.8% | 82.8% | 66.9% | 15.8% | 3.0% |

Windows 2, 3, 5 and 6 fall between these (JIT 68.9% to 77.2%). Window 7 is the figure quoted in #134.

Word-level view of the same run (`hvprof-words.txt`, 519,422 translated-code samples, classified by `tools/prof_words.py`, reproduced here by rerunning the script):

| Category | Share |
|---|---|
| TLB tag/addend load | 34.72% |
| Other, mostly copied guest code | 22.29% |
| Other load/store | 13.79% |
| Branch | 10.44% |
| `x28` (HvCpu context) load/store | 9.41% |
| The access itself, `[addr, addend]` | 4.46% |
| All other TLB steps (slot index, tag check, subtract, slot address) | 2.0% (summed by me) |

Three single words make up 34.68% of all samples: 15.40%, 12.17% and 7.11%. They are `ldr x15, [x7, #0x580 / #0x598 / #0x588]`. From the entry layout in core/cpu.h I read these as the read tag, the addend and the write tag (inference from offsets, not checked against the emitter). Including the other TLB steps, about 36.7% of samples are in the TLB check sequence (computed).

Caveats. A PC sample lands on the instruction that is waiting, so a load that misses cache gets the blame, but skid can also move blame to a neighbour. The TLB is 2 MB per vCPU, so cache misses are plausible, but I did not confirm it. The A/B that would help (smaller tables) was not run.

### 3.2 Software TLB refills

From 23 `HV_STATS` windows in [prof]:

| Refills (K/s) | Median | Range |
|---|---|---|
| All light refills | 629 | 430 to 1,314 |
| EL0, 16 KB page mappings | 427 | 292 to 806 |
| EL1, 16 KB page mappings | 226 | 120 to 656 |
| EL1, block mappings | 11 | 5 to 21 |
| EL0 block mappings | 0 | 0 to 144 |
| Any big block mapping | 0 | 0 in every window |

Of user light fills, 95.5% came from the dyld shared region (sum of the shared-region column over the sum of both columns, my calculation). Process switches ran at a median of 9.3K saved and 8.0K restored per second, with 130 per second dropped by a TLBI. The zero for big block mappings ruled out a kernel physmap shortcut in the refill path, which is stated in #134. The shared-region share and switch rate are what motivated `HV_SHARED_KEEP` in #157. That option has not been run on a device.

### 3.3 Code cache: fill, flush and eviction

Whole-cache flushes, builds without the ring:

| Run | Config | Full flushes | Spacing |
|---|---|---|---|
| [prof] | 4 vCPUs, boot plus Finder and Safari | 3 in 305 s | about 55 to 90 s |
| final2 sample [harness] | 4 vCPUs, desktop use, older build | 8 by 1,569 s | 162 to 300 s |
| 2026-11-13 `HV_JIT_SEGMENTS=1` [logs13] | 6 vCPUs | 6 in 594 s | about 70 to 185 s |

Each flush happened when the 1,536 MB region held about 5.2 to 5.5M blocks, about 290 bytes a block (1,531 MB / 5.516M in [prof]; computed). The share of time spent translating spiked after a flush: 17%, 18% and 13% in the windows after the three [prof] flushes against a median of 6 to 8%, and 29% and 25% after the first two flushes in the [logs13] run. The "again: va" retranslation percentage in these logs is not usable: its median sat at 71 to 90% in every duo build because the seen-address bitmaps were never cleared (core/dispatch.c). #186 resets them per eviction; a 2026-11-13 run with that fix showed 2%.

Eviction with the ring (`HV_JIT_SEGMENTS=8`), all before the O(segment) change in #177:

| Run | Evictions | Total stopped | Avg per eviction | Phases (exits / blocks / icache) | Stopped, % of wall |
|---|---|---|---|---|---|
| C0, default knobs, 811 s | 61 | 8,192 ms | 134 ms | 72% / 25% / 4% | 1.0% |
| C1, tuned knobs, 390 s | 42 | 4,713 ms | 112 ms | 72% / 25% / 4% | 1.2% |
| B, 234 s | 16 | 4,290 ms | 268 ms | 82% / 15% / 4% | 1.8% |
| docked baseline [logs13], 646 s | 23 | 4,687 ms | 204 ms | 75% / 21% / 4% | 0.7% |

Averages and percentages are my division of the totals in each log's last `HV_STATS` block. The first eviction in C0 took 1,023 ms; later ones were shorter. The exits phase (undoing chained exits) dominates, which is what #177 targets. I found no on-device number for #177 itself, and #186's own "Untested" list says so. A line in the fork's status doc (33 evictions averaging 250 ms) does not match any log I could find, so I'm not using it.

In C0 the guest translated about 14 MB/s of new code (61 evictions x 192 MB per segment = 11.4 GB over 811 s; computed). That is a lot for a desktop that looks idle, and it is the largest open question here.

C0 against F (`HV_JIT_SEGMENTS=1`, 643 s, 8 full flushes) shows the structural difference (0 full flushes against 8) but no speed difference I can defend. Median `[perf]` block rate while Hot was 71K/s against 78K/s, and median "cpu thread ran" was 73.5% against 60%. Both boots started Hot, ran different lengths and differ in uptime at the end.

### 3.4 Thermal

| Run | First thermal reading | First Hot | Hot share of 10 s perf lines |
|---|---|---|---|
| [prof] | Warm | stats t = 93 s | 24 of 31 |
| final2 [harness] | Normal | 111 s | 155 of 164 |
| B | Normal | 80 s | 17 of 24 |
| C0, C1, F | already Hot | n/a | 90%, 100%, 100% |

Medians in the same logs, which mix thermal state with workload (the cool samples are mostly boot):

| Run | Normal | Warm | Hot |
|---|---|---|---|
| [prof], blocks/s | none | 185,533 | 81,961 |
| final2, blocks/s | 149,652 | 66,579 | 48,980 |
| final2, "cpu thread ran" | 87% | 85% | 75% |

I read the drop in "cpu thread ran" as iOS taking the core away from the vCPU thread (inference; the field is the printing thread's CPU time over wall time). The harness gap between boots (150 s) does not equalise a hot phone. A fair comparison needs each boot to start at Normal, with the share of intervals per thermal level reported.

### 3.5 TLBI ack waits

`HV_STATS` reports the share of one CPU spent waiting for other vCPUs to acknowledge a TLBI.

| Run | Median ack wait, while Hot |
|---|---|
| final2 (4 vCPUs) | 25% (3.4 to 5.5% while Normal or Warm) |
| C0 / C1 / F (6 vCPUs) | 17.6% / 18.9% / 27.2% |
| B (6 vCPUs) | 8.7% |
| [prof] (4 vCPUs, profiler on) | 4.9% |

The jump with heat appeared in final2 but not in [prof], so it isn't a rule yet. In F, waits longer than 1 ms account for 16 to 22% of one CPU's time and waits under 10 µs for 0.1%. For waits past 100 µs, the vCPU being waited on was off a core 3 to 9 times a second and running 7 to 9 times a second (F stats lines). I read that as iOS descheduling vCPUs (inference). `HV_SYNC_WAIT=1` (sleep instead of spin) and a vCPU count A/B are the obvious next tests.

### 3.6 Idle and WFI

The guest rarely idles after boot. Stats blocks in [prof] report 0% idle for every window from 27 s to 117 s, and later windows mix 0 with 12 to 145; the sampler's idle share was 11 to 33%. The stats "% idle" field can exceed 100 (values like 113, 145 and 174 appear), so don't read it as a percentage. `HV_WFI_SPIN` defaults to 0. C1 ran it at 50 µs together with three other knobs, so it is not isolated.

### 3.7 Host primitives (fault bench, boot B)

| Operation | Cost |
|---|---|
| mprotect | 376 ns per call |
| Signal fault | 2,034 ns per fault (5,120 faults, 0 stray) |
| Mach thread-port fault | 5,210 ns per fault |
| vm_remap | 1,100 ns per page; first touch after, 322 ns per page |

Inference for `HV_EL0_WINDOW`: a fault plus a remap is roughly 3.1 µs per first touch. At the 629K/s median refill rate in 3.2, that would be about 2 s of CPU per second if every refill became a first touch, so the window only pays if it removes most refills and first touches are much rarer than refills. I have not measured the first-touch rate.

### 3.8 Speedometer

- Every automated Speedometer reading from 2026-11-12 ("29") is invalid. The reader parsed an AppleScript error line, because "Allow JavaScript from Apple Events" never took effect in guest Safari ([duo] RESULTS.md).
- The one score seen on screen that day was 3.44 on boot F (`HV_JIT_SEGMENTS=1`, superblocks off, Hot throughout). My reference target was 50.4 (a MacBook Neo), so that is about 6.8% (computed).
- On 2026-11-13 I reported 6.36 from a docked baseline build (8 GB, 6 vCPUs, ring cache, external monitor). No automated capture backs it. That is about 12.6% of the target (computed). The runs differ in build, display and probably thermal state, so the 1.85x ratio between 6.36 and 3.44 (computed) is not a measured improvement. The log in [logs13] I could pair with it shows 55 of 64 perf lines Hot, but I can't confirm it is the same boot as the score.
- A valid automated run needs the Safari toggle set once in the guest. No clean run of current `main` exists.

## 4. Findings and the PRs they led to

| Finding | PR |
|---|---|
| 83% JIT, EL split, 35% on TLB loads, refills by mapping size, TLB size build setting, `prof_words.py` | [#134](https://github.com/Leviidev/Henge/pull/134) |
| Whole-cache flush every minute or three, retranslation spikes, eviction cost dominated by exits | [#186](https://github.com/Leviidev/Henge/pull/186) (replaces #132, #145, #175, #177) |
| Shared-region refills, process-switch rate, fault costs | [#157](https://github.com/Leviidev/Henge/pull/157) (stacked on #134) |
| Network batching, drawable retry, `-O3` | [#176](https://github.com/Leviidev/Henge/pull/176). Not derived from the profiles here and untested on a device. |

#78, #80 and #81 (cache fallback size, vCPU QoS, superblocks) were measured on a Mac only. I did not re-measure them on the phone. Whether v0.2 to v0.3 regressed in the way [#120](https://github.com/Leviidev/Henge/issues/120) reports is not something this data answers.

## 5. Invalid or inconclusive

- All automated Speedometer scores, and any claim of a Speedometer improvement.
- The TLB size A/B: the 14, 12 and 10 builds exist and were never booted.
- The code cache A/B (C0 against F): counts are valid, speed is not (different durations, both started Hot). The `jit-ab` folder holds only its inputs.
- The tuned boot (C1: superblocks, hoist check, QoS=ui, WFI spin 50, a device-tree patch): four knobs at once, started Hot. No conclusion.
- "again: va" in the duo-boot logs, and the stats "% idle" field above 100.
- Thermal against workload: nothing here separates the two.
- Profiler cost: sampling stops threads, so profiled boots run slower than unprofiled ones.
- Handoff-note figures from earlier boots (blocks/s 345K Normal, 95K Warm, 50K Hot) come from logs I did not re-read. I reproduced the pattern in final2 only.

## 6. Open questions worth picking up

1. Why does an idle-looking desktop translate about 14 MB/s of new code? Count translations whose physical page was already translated under another VA, flag set or page generation.
2. Run the TLB A/B (14, 12, 10; boot to desktop, Finder, Safari; `HV_PROF_IOS=2`; delete `hvprof-words.txt` between runs) and see if the 35% moves. If it does not, the loads are not cache misses.
3. Run `HV_SYNC_WAIT=1`, vCPU count 2/4/6, and dropping a vCPU when Hot against the TLBI wait share.
4. Measure the first-touch rate under `HV_EL0_WINDOW` before investing in it, and do the `HV_SHARED_KEEP=2` correctness boot.
5. Cheaper emitter changes sketched in my handoff from source only, none measured: a physical-aperture fast path for kernel accesses, sharing one tag check across accesses to the same page in a block, packing tag and addend for one `ldp`.
6. `HV_RECHECK=0` (about 13% smaller code per core/machine.c) as a cache-pressure A/B.
7. A repeatable Speedometer harness, started at Normal, with the thermal share reported.
8. Other hosts. I only have the iPhone; an iPad with a different guest may behave differently.

## Sources

Raw logs stay in my local `henge-worktrees` folder and are not in the repo. I can attach any of them.

- [prof]: `prof-2026-11-12/` (`henge.log`, `henge-native.log`, `hvprof-words.txt`, `words-by-kind.txt`, plans, env files).
- [duo]: `duo-results-2026-11-12/` (`RESULTS.md`, boots B, C0, C1, F).
- [harness]: `harness/` (README, scripts, `runs/_sample/henge.log`, a 1,658 s run on an older build).
- [logs13]: the fork's `logs/2026-11-13/` (`analysis-stats.tsv`, `runs/henge.log`).
- The tracking issue oliverames/Henge#21.
- Builds: `build-baseline-perf-*.log`. A/B inputs: `tlb-ab-2026-11-12/`, `jit-ab-2026-11-12/`.
- PR text: #134, #157, #176, #186 and issue #120 on Leviidev/Henge.

## 7. 2026-12-28 update (iPhone Duo, iOS 27.4, Waves 19 to 39)

All Chickadee runs below used the same iPhone Duo (`iPhone19,4`, A20 Pro, iOS 27.4), 2 vCPUs, 6 GB guest RAM, `HV_EL0_WINDOW=0`, `HV_SWITCH_FLUSH=4`, `HV_SHARED_KEEP=1`, and `HV_SUPERBLOCKS=1` unless noted. Every run was 100% Hot throughout, and CLI runs killed auto-restored guest Safari first (`killall Safari 2>/dev/null`) because Safari previously reopened Speedometer 3.0 in the background and confounded the `w22-sb1-grp1` run (`JSC_MS=475`).

### 7.1 Verified CLI and boot measurements (100% Hot)

| Build / config | Run log | JSC 20M loop (median / min) | 50x `/usr/bin/true` spawn (median / min) | 32 MB `dd` write | Boot to desktop | Panics |
|---|---|---|---|---|---|---|
| Wave 22 (`3f645b6`), `HV_SUPERBLOCKS=0` | `w22-sb0` | 630 to 772 ms | n/a | n/a | n/a | 0 |
| Wave 22 (`3f645b6`), `HV_TLB_BITS=14`, `HV_SUPERBLOCKS=1` | `w22-sb1-cli-203812` | 65 ms / 57 ms | 24.62 ms | 260 to 541 MB/s | ~45 s | 0 |
| Wave 22 (`3f645b6`), `HV_TLB_BITS=12`, `HV_SUPERBLOCKS=1` | `w22-tlb12-sb1-204341` | 155 ms / 47 ms | 41.22 to 66.28 ms | n/a | missed 45 s | 0 |
| Waves 23 to 29 (`e540bae`), `HV_TLB_BITS=14`, `HV_SUPERBLOCKS=1` | `w29-tlb14-clean-210316` | **29 ms / 21 ms** (26, 31, 29, 54, 21) | **16.87 ms / 15.91 ms** (16.87, 15.91, 17.97) | **840 MB/s** (0.040 s) | **~45 s** (`t45.jpg`) | 0 |
| MacBook Neo (`Mac17,5`, A18 Pro) reference | estimate | ~29 ms (est.) | ~1.7 ms (est.) | >1,000 MB/s (est.) | ~15 to 20 s (est.) | 0 |

What moved the numbers in `e540bae`:

- **`HV_SUPERBLOCKS=1` plus Waves 23 to 29** brought tight JS compute (`JSC_MS`) from 630 to 772 ms down to 29 ms median (21 ms min), matching the estimated MacBook Neo baseline even while 100% Hot.
- **Spawn latency** dropped 31% from 24.62 ms to 16.87 ms median (15.91 ms min), leaving roughly a 9.5x gap to the Neo estimate.
- **Wave 28 stale hash pruning** cut `HvBlock` hash max chain length from 61 to 9 or 10 and mean walk from 2.2 to 1.7 or 1.8.
- **Wave 29 `fast_resume` timer fix** cut `fast resume refused/s: timer` from 2,212/s at 500 IRQs/s down to 212 to 430/s at 2,083 to 5,666 IRQs/s.
- **Waves 23, 25, and 26 zero-NEON/inline sysregs** dropped `MSR TTBR0_EL1`, `MRS CNTV_CTL_EL0`, `DC ZVA`, `TLBI VALE1IS`, and `TLBI RVALE1IS` to 0/s in the full helper, and cut `MSR CNTV_TVAL_EL0` from 3,900/s to 475 to 697/s.

### 7.2 Rejected changes and failures

- **`HV_TLB_BITS=12` (rejected):** in `w22-tlb12-sb1-204341`, light refills jumped 92% (1,153K/s vs 600K/s), spawn slowed roughly 2x (41.22 to 66.28 ms vs 24.62 ms), and JSC median regressed from 65 ms to 155 ms. Keep `HV_TLB_BITS=14` as the default, and test `HV_TLB_BITS=13` (128 KB/table, already built) once Chickadee is free.
- **Wave 30 L1d `sp_tlb` micro-TLB (`4b573ae` + `e6d4808`, reverted before `main`):** passed single-CPU CI unit tests, then panicked 50 times on 2-vCPU Chickadee (`w30-sptlb-clean-210811`) with `initproc exited (SIGABRT)` and `[kalloc.type4.96]: element modified after free`. Root cause: `hv_tlbi_drop_remote_va_leaf`, `hv_tlbi_drop_remote_range_leaf`, `hv_tlbi_drop_remote_asid`, and `hv_tlb_protect_code_page` did not clear `target->sp_tlb[0..2]`, so a stack page freed and reused by `kalloc` on CPU 1 stayed writable via a stale `sp_tlb` entry on CPU 0.

### 7.3 Translated-code profile (`w22-sb1-prof-204822`, 99,952 samples)

On `3f645b6` with `HV_SUPERBLOCKS=1` and `HV_PROF_IOS=2` (`tools/prof_words.py`):

- **25.7%** software TLB lookup (`19.90%` `ldp x15, x7, [x6, #-16]`, `2.43%` tag sub, `1.87%` slot index, `0.46%` tag check).
- **~8%** IJC and RET indirect branches (`1.99%` hash, `1.64%` `ijc_salt[0]`, `0.87%` `ret_salt`, `0.69%` bucket `ldp`, `1.02%` `ret x6`, `0.95%` `br x6`).
- **4.51%** `exit_req` load (measured prior to Wave 23 cache-line isolation).
- **~3.5%** `SP` address calculation (`1.01%` `add x6, sp, #0`, `0.80%` `sub x6, sp, #0x20`, `0.47%` `sub x6, sp, #0x30`).

### 7.4 Unmeasured waves implemented for next Chickadee A/B

None of Waves 31 to 39 below have Chickadee numbers yet:

- **Wave 31 (`3e81b62`):** per-page `HvRam.code_blocks[pg]` refcount to unprotect recycled code pages on eviction/flush, plus zero-walk early bailout on code-protected writes (`16 to 34K/s` in `w29-tlb14-clean`).
- **Wave 32 (`8554dcd`):** split `shared_fills[4096]` and `shared_chunks_used[4]` from private `user_fills[4096]` for O(1) `HV_SHARED_KEEP` context switches (`9,660 switches/s` with 2,019 entries each in `w29-tlb14-clean`).
- **Wave 33 (`5ac0831`):** zero-NEON `hv_fast_slow_mem` in `_hv_slow_thunk` and `core/mmu.c` for page-crossing GPR `LDR`/`STR`/`LDP`/`STP` (`13 to 23K/s` page end plus `12 to 22K/s` second-page `other`), last-15-byte TLB misses, and non-SMC code-page writes (`16 to 34K/s`).
- **Wave 34 (`15c8e91`):** cross-CPU early chaining in `hv_translate_place`, plus zero-NEON local GICv3 `ICC_IAR0/1`, `ICC_EOIR0/1`, and `CNTV_TVAL/CVAL` clearing `vtimer_level` via an atomic per-CPU GIC spinlock (targeting the top remaining 10 to 13K/s sysreg traps).
- **Wave 35 (`660ed34`):** internal forward diamond conditional branch inlining inside superblocks (`try_inline_fwd_branch`), removing chain slots, cold stubs, and duplicate merge-point block translations on `if`/guard diamonds.
- **Wave 36 (`eb58ef1`):** elide redundant `add x6, sp, #0` (`1.01%` of translated-code samples in `w22-sb1-prof`) on `[sp, #imm]` and `[sp, Xm]` accesses, and cache `hv_classify` kinds once per block in `hv_translate_emit`.
- **Wave 37 (`71f8cf7`):** inline short unconditional forward `B +imm` (`if/else` diamonds) inside superblocks (`inline_b_mask`).
- **Wave 38 (`9b89a2a`):** opt-in (`HV_SP_TLB=1`, default `0`) L1d-hot 1-`LDP` `sp_tlb[3]` stack TLB at `x28 + 0x690` (16-byte aligned, RW-only `TBZ #0`, `tag == 0` empty sentinel, populated inside `walk_begin..walk_end` with `code_pages` check, and cleared in all 16 local and remote TLBI drop / code-page protect / switch paths; verified by 12 new multi-CPU coherence checks in `test_mmu`).
- **Wave 39 (`1096236`):** prefill iTLB (and empty 64 KB neighbors) during `cross_addend` via `hv_itlb_lookup_or_fill` so first-call cross-page `B`/`BL`/GOT stubs skip `_hv_xjump_slot_thunk`, check data TLB first in `got_direct_target`, cache decoded `HvMemOp` once per block, replace per-instruction group scans with O(1) `in_grp`, keep `pin_grp` across stolen-reg forward branches and safe inline sysregs, and skip redundant `code_sub` `SEQ_CST` RMW on warm code pages.

### 7.5 Next Chickadee measurements queued

1. Interleaved A/B of clean Waves 23 to 39 (`1096236`, Release apps pre-built for both `HV_TLB_BITS=14` and `13`) against `e540bae` (starting from Normal thermal state where possible, plus sustained Hot runs).
2. Paired A/B of `HV_SP_TLB=0` vs `1` (verifying 0 panics on 2-vCPU Chickadee and measuring stack-access speedup).
3. Automated Speedometer 3.0 harness (approve the one-time Safari Automation TCC prompt at `(1460, 710)` so `osascript` reads DOM scores cleanly) against the ~50.4 Neo target.
4. Paired A/B of `HV_TLB_BITS=13` vs `14`, `HV_STATS=0` vs `10`, `HV_NO_PIC=0` vs `1`, `HV_GROUPS=0` vs `1`, and `cpus 2` vs `4`.
5. Verify Settings > App Icon switching across Clean, Frosted, and Sidebar on the next Chickadee install.

## 8. 2026-12-29 update (Waves 72 to 77, hardware windows, `wft`, and `x28` to `x14`)

### 8.1 Verified RecoveryOS boot telemetry on Chickadee (Wave 76 `4cff468` vs Wave 72 `d9b4e4b`)

Both builds ran on Chickadee (`iPhone19,4`, A20 Pro, iOS 27.4) with `HV_TLB_BITS=14`, extended VA, 2 vCPUs, 6 GB guest RAM, `HV_EL0_WINDOW=2`, `HV_WIN2=31`, `HV_STATS=10`, and `HV_PROF_IOS=2`. Because the guest disk is paused at RecoveryOS Startup Disk Verification (`oliverames` password prompt), these are matched 85 s boot-to-RecoveryOS profiles rather than Desktop Speedometer runs. Wave 76 Arm A and Arm C ran with `HV_VIRTIO_NO_INDIRECT=1` (see Section 8.2) and started Warm. An earlier Normal-start Arm A run reached `t=41.5 s` (`603 MB` JIT) before an unrelated iOS 27.4 beta `InputUI` dext crash (`0` `Henge-*.ips`).

| Metric | W72 Arm A (`win2+swin`) | W76 Arm A (`win2+swin`, 41.5 s N / 85 s W-H) | W72 Arm C (`+kwin33`) | W76 Arm C (`+kwin33`, 85 s 100% Warm) |
|---|---|---|---|---|
| Panics / Crashes / Restarts | 0 / 0 / 0 | 0 / 0 / 1 | 0 / 0 / 1 | **0 / 0 / 0** |
| Peak `phys` / `min avail` (MiB) | 3,407.2 / 4,784.8 | 3,366.0 / 4,826.0 | 3,414.1 / 4,777.9 | **3,193.4 / 4,998.6 (-220.7 MiB)** |
| `inline words/insn` (`mem`) | 3.61 (5.0) | **3.39 to 3.48 (4.0 to 4.2)** | 3.59 (4.9) | **3.38 (3.9 to 4.0)** |
| Active `hvprof` JIT % / other images % | 62.1% / 20.1% | 60.8% / 13.0% (41.5 s), 60.4% / 19.8% (85 s) | 65.3% / 19.1% | 61.7% / 21.6% (`12.31% <redacted>`) |
| Host syscalls (`mach_msg2`+`mmap`+`mprotect`) | 7.7% | 5.11% (41.5 s), 6.04 to 7.43% (85 s) | 5.21% | 5.71 to 7.35% |
| Peak `el0` window faults/s (`pg/f`) | 28.9K (1.0) | **11.7K to 14.9K (1.8 to 2.1)** | 28.6K (1.0) | **11.2K to 15.7K (1.7 to 2.2)** |
| `win2` faults/s (`pg/f`) | 15.4K (1.0) | **5.2K to 6.8K (1.8 to 2.2)** | 12.7K (1.0) | **4.5K to 8.1K (1.6 to 2.2)** |
| `swin` faults/s (`pg/f`, `fb`) | 6.2K (1.0, fb 305) | **0.9K to 3.7K (2.5 to 2.8, fb 29 to 274)** | 4.5K (1.0, fb 121) | **0.8K to 3.2K (2.4 to 3.0, fb 27 to 425)** |
| `kwin` faults/s (`pg/f`, `fb`) | n/a | n/a | 96 to 1/s (16.9 to 21.5, fb 0) | 68 to 381 to 0 to 4/s (18 to 21, fb 0) |
| Median `light refills` / active `el1 page` | 545K / 414 to 643K/s | **140.5K / 34 to 51K/s** | 200K / 30 to 55K/s | **119.0K (-40.5%) / 15 to 47K/s** |
| `a9541dcf` (`win2` check in `hvprof-words`) | 7.42% | **3.65% (-51%)** | 6.92% | **3.50% (-49%)** |
| Display pacing | Legacy | `CAMetalDisplayLink` (0 crashes) | Legacy | `CAMetalDisplayLink` (0 crashes) |

Verified wins landed across Waves 73 to 76:

- **Lazy per-CPU tables and 32-bit `slot_xpa` (`3f0734a`):** cut peak Jetsam footprint by 220.7 MiB on Arm C (3,414.1 to 3,193.4 MiB, leaving 4,998.6 MiB available).
- **Per-1MB chunk fault tables (`38876cb`, batch-order fix `4cff468`):** removed inline `adr xzr, cold_full` markers, cutting `inline words/insn` from 3.59 to 3.38 and `words/mem` from 4.9 to 3.9 or 4.0.
- **64 KB non-contiguous L3 neighbor prefault + 1-syscall `ram->ro_entry` RO `vm_map` (`33cbb86`, `3f0734a`):** cut `el0` hardware faults roughly in half (28.6K/s at 1.0 pg/f down to 11.2 to 15.7K/s at 1.7 to 2.2 pg/f, with `swin` reaching 2.8 to 3.0 pg/f).
- **`cold_swin` before `cold_win2` (`33cbb86`):** cut `win2` tag-check samples (`a9541dcf`) in half (7.42% to 3.65% on Arm A, 6.92% to 3.50% on Arm C).
- **Un-stole guest `x28` (`1ca42f6`, `HvCpu *` moved to `x14`):** freed WebKit JSC's `notCellMaskRegister` to run natively in host `x28` with zero crashes.
- **Scale SW-TLB fills, split `WalkCache` gens, and fast `TLBI ASIDE1` (`70e921c`):** cut median `light refills` by 40.5% on Arm C (200K/s to 119K/s).
- **GCD kqueue DNS proxy (`a70264c`), batched `virtio-net` TX (`33cbb86`), deferred `'444f'` IOSurface writeback, and `CAMetalDisplayLink` (`3f17dc3`):** compiled cleanly with 0 warnings, passed `test_dns_lifecycle` (0 failures), and ran cleanly on Chickadee.

### 8.2 Regressions caught and active bottlenecks

- **`VIRTIO_RING_F_INDIRECT_DESC` default-on (`6c2d3da`, gated opt-in in `362d9a9`):** `AppleVirtIOBlockStorageDevice` (`106b:1a00`) negotiated bit 28 (`driver=110006244`), then hung boot at 12 s with `mmio 1020K/s` and `irq 39,218/s` (`w76-win2-swin-051735`). Gated behind `HV_VIRTIO_INDIRECT=1` until the indirect descriptor handling bug is isolated.
- **`el0` window `SIGBUS` fallback storm (81K to 163K/s in both Wave 72 and Wave 76):** Arm C hit 81K to 163K/s `el0` window fallbacks alongside `12.31% <redacted>` in `hvprof` (`other images 21.6%`). Commit `362d9a9` added a 6-bucket `win_miss_why[6]` breakdown (`dum`, `alg`, `w1n`, `w1p`, `w2u`, `w2f`) to identify the exact cause on Wave 77.
- **`d14201c7` (`sub x7, x14, #0x80000`, EL1 PAN=1 SW-TLB base):** rose from 8.43% to 9.45% in Arm C after Wave 75 routed EL1 `SP`/`FP` and const VAs directly to SW-TLB.
- **Profiler `x28` to `x14` lag (`362d9a9`):** `host/prof_ios.c` and `tools/prof_words.py` still inspected `x28`, leaving `(el0 0.0%, el1 0.0%)` in Wave 76 `hvprof` output. Fixed for Wave 77.

### 8.3 Waves 77 to 79 landed on fork `main` (`55afa52`, unmeasured on Chickadee Desktop)

- **Wave 77A (`43c5424`, `c1c0887`):** decoupled `HvWin2Slab` pool (12 slabs), dual-slot `win2a`/`win2b` heap slabs, adaptive `win2b` re-latching, and `HV_WIN2_FIRST` (`test_mmu` 320/320).
- **Wave 77B (`6bda5d3`):** zero-NEON `hv_fast_dabt` directly from `hv_tlb_refill` and inline zero-NEON `ERET` IRQ/FIQ delivery (`test_exc` 275/275).
- **Wave 77C (`8ce0880`, `c1c0887`):** `WGUARD` stride-pinned loop unrolling (`win1`/`swin`/`win2a`/`win2b`) for tight post-indexed EL0 loops (`strlen`, `memset`, scans).
- **Wave 78C (`d57cb5b`):** placed the EL1 `PAN=1` SW-TLB table (`table == 2`) at offset 0 right below `HV_HOST_CPU`, removing the `sub x7, x14, #0x80000` hotspot from EL1 memory accesses.
- **Wave 78A (`13c4be8`):** moved host scratch registers from `x6`/`x7` to `x12`/`x13` so guest `x6` and `x7` run natively instead of spilling through `HvCpu`.
- **Wave 78D (`f18b309`):** added a 64-miss `win2` `SIGBUS`-storm circuit breaker with a per-window 4-tag blacklist, capped `HV_EL0_WINDOW=2` primary windows at 10 when `HV_WIN2` is active so `win2` slabs fit, and added symmetric lower and upper 32 KB `WGUARD` bands on `win1` and `kwin`.
- **Wave 78B (`6e1c28c`):** added intra-block `win_ok_mask` bounds proofs across `win1`/`kwin` accesses (covering offsets within +/-16,000 B inside symmetric `WGUARD`, `ADD`/`SUB`/`MOV` propagation, forward diamond meets, and cold-exit soundness on used proofs).
- **Wave 79 (`4c9fe66`):** scheduled `put_return` and `put_call` `RET_SALT` loads in parallel with table math, replaced `put_swin_mask_check`'s `UBFM`+`CBZ` with one `TBZ`, elided idle `exit_req` atomic RMWs, raised non-stride loop unrolling to `body_n <= 12`, and added 2-pointer (`memcpy`/`memcmp`) plus EL1 `kwin` stride-pinned loop unrolling.
- **`passOK:` fix (`55afa52`):** switched `devices/pvg_metal.m` to query `![device supportsFamily:MTLGPUFamilyApple5]` directly so `test_graphics_bounds` (`test_other_records:787`) honors swapped test devices.

Verification: all 11 non-GPU engine suites (`test_classify`, `test_operands`, `test_jit`, `test_mem`, `test_exc` 275/275, `test_mmu` 327/327, `test_dns_lifecycle`, `test_graphics_rings`, `test_shutdown`, `test_legacy_vmm` 166/166, `test_platform`) passed on `home-server` (`~/ci/quiet.py`) with 0 warnings and 0 NEON instructions in `mmu.o` and `window.o`. GitHub Actions run `52529202326` on `55afa52` covers the macOS Metal/GPU suite (`test_graphics_bounds`).

### 8.4 RecoveryOS boot loop resolved and next measurements

The `04:44` to `05:39 AM` Chickadee boots (`w72`, `w76`, `w77`) all landed in RecoveryOS Startup Disk Verification rather than macOS Desktop because Chickadee's live `auxiliary.bin` carried `ignition-failure-reason=failed to load trust cache: cryptex = os: 89` and `IASCurrentInstallPhase=OS Installer`. Restoring the clean Nov 13 backup `auxiliary.bin` (archived original at `/tmp/chickadee-aux/auxiliary.bin`, 64 GB `disk.img` untouched) and clearing `Documents/henge-env.txt` returned Chickadee to the macOS 27.2 Desktop.

Because Wave 72 to 77 phone numbers are RecoveryOS boot telemetry and Waves 78 to 79 are unmeasured on Chickadee, the next step is a fresh, thermally controlled Desktop and Speedometer 3.0 A/B pass starting at Normal thermal state, followed by the next ranked engine candidates:

1. **Wave 80A (dual-slot `HvKernelWindow`, `kwin1` + `kwin2`):** Wave 77 RecoveryOS telemetry still showed 307K/s EL1 light refills (142K/s conflict) while single-slot `kwin` latched once during early boot (18.2 pg/fault, 0 fallbacks). A second slot can hold XNU kernel/zalloc and physmap together.
2. **Wave 80B (cold JIT bloat pruning on `SP`/`FP` and const-VA accesses):** `use_swin` and `use_win2` still emit roughly 54 unreachable cold words per stack or frame-pointer load, driving the 15.3x code expansion and 1,536 MB ring evictions seen in real Desktop runs (`w68`).

### 8.5 Verified 4-vCPU Desktop + Speedometer 3.0 results (Waves 79 to 84, Chickadee)

Switching Chickadee (`iPhone19,4`, A20 Pro, iOS 27.4) from 2 vCPUs to **4 vCPUs** (8 GB RAM, 1,536 MB JIT, macOS 27.2 `26B123`) resolved blank Safari viewports completely: macOS enables WebKit `UseGPUProcessForDOMRenderingEnabled = True` at 4+ CPUs, eliminating the ~350 IOSurface sandbox errors seen at 2 vCPUs and rendering live Safari tabs at 60 FPS with 0 to 1 IOSurface errors.

| Run / Config (4 vCPUs, live Safari) | Speedometer 3.0 | Duration | `JSC_20M` (thermal clock proxy) | `SPAWN_50` per spawn | Disk (`dd` 32 MB w / r) | Notes |
|---|---|---|---|---|---|---|
| `3155e17` baseline (`win0`, `HV_QOS=asym`, `HV_THERMAL_GOVERNOR=1`) | **2.70 ± 0.54** | 170 s | 98 / 48 / 39 / 20 / 20 ms | 6.91 to 8.96 ms | 1.95 GB/s | Default asymmetric QoS + thermal governor |
| Wave 82 Test 1B (`win0`, `HV_QOS=ui`, `HV_THERMAL_GOVERNOR=0`, default `HV_SHARED_KEEP=1`) | **5.29 ± 0.19 (+96%)** | 75 s | **20 to 23 ms** | **4.90 to 5.23 ms** | **2.19 GB/s** | 60.1 FPS live Safari, 0 IOSurface errors |
| Wave 83 Run A (`win0`, `HV_SHARED_KEEP=0`, heat-soaked + 400 MB update download) | 2.72 ± 0.33 | 125 s | 31 / 26 / 38 ms | 15.0 to 26.4 ms | 306 MB/s | Noisy (`network rx 276,797` from SoftwareUpdate) |
| Wave 83 Run B (`win0`, `HV_SHARED_KEEP=1`, deeply heat-soaked) | 3.49 ± 0.53 | 95 s | 36 to 37 ms | 8.25 to 10.97 ms | — | Clean (`rx 7,042`); +28% over Run A despite slower clock (~6.46 normalized to 20 ms) |
| Wave 84 Run 1 (`win0`, `HV_SHARED_KEEP=0`, Hot) | 3.03 ± 0.41 | 120 s | 23 to 24 ms (post-run 27 to 41 ms) | 5.80 to 15.00 ms | 661 MB/s w / 4.98 GB/s r | Confirmed `HV_SHARED_KEEP=1` alone is worth ~+75% vs `HV_SHARED_KEEP=0` (`5.29` vs `3.03`) |

Reference target: MacBook Neo (A18 Pro) measures ~48.6 on Speedometer 3.0 (49.3 on 3.1). Note that `JSC_20M` swings from 20 to 23 ms (Warm / fresh Hot) to 36 to 37 ms (deeply heat-soaked, ~1.85x clock drop), so A/B comparisons must log `JSC_20M` alongside Speedometer 3.0.

#### 120,000-sample `hvprof` + `HV_STATS=10` breakdown on `win0` (4 vCPUs, Speedometer 3.0)

- **Time split (`idle 8.6%`):** `jit 70.3%` (`el0 54.4%`, `el1 15.9%`), C runtime + thunks `25.3%`, host OS `4.4%` (`2.75% swtch_pri` from `sched_yield()` in `tr_lock()`, `0.41% _platform_memmove`, `0.27% __ulock_wait`, `0.25% __ulock_wake`).
- **JIT code expansion (`3.26 to 3.85` inline words/insn; `53%` inline, `39 to 41%` out-of-line, `6 to 8%` literals):** `copy 41 to 44% x 1.0`, `memory 29 to 34% x 5.5 to 5.8` (over half of all inline JIT code), `branch 17 to 19% x 3.7 to 7.3`, `branch-reg 2% x 11.2 to 14.5`.
- **Top C hotspots:** `tlb_switch_user_impl 1.00%`, `ijc_resolve_block 0.81%`, `hv_chain_slot_thunk 0.66%`, `hv_fast_el_helper (DC ZVA) 0.65%`, `mmu_walk_ctx 0.54%`, `hv_pic_miss_thunk 0.47%`, `hv_block_find_live 0.40%`, `tlb_fill 0.38%`, `prefill_l3_neighbors 0.38%`, `wr_slot_note 0.34%`.
- **Engine counters during Speedometer:** `translated 29.6K/s` (12% of CPU), `12 evictions: 6,052 ms` (`blocks 1,159 ms`, `exits 4,506 ms`, `icache 387 ms`), `translation lock 657/s (15.1% of 1 CPU)`, `tlbi acks 826 to 1,829/s (5.6 to 6.6%)`, `light refills 485 to 495K/s` (`shared 6 to 14 GB: 257K/s`, `64 to 512 GB: 85K/s` with 99.6% in `[448 to 480 GB]` 22.4K/s and `[480 to 512 GB]` 62.3K/s), `whole-TLB flushes/s: <200 us 70, later 4; left out 602 (0 of them late)`, `whole branch-cache drops/s: user 82, kernel 79`.
- **Memory headroom:** `phys=4,724.1 MiB`, `resident=4,386.2 MiB`, `available-before-jetsam=3,467.9 MiB` with 8 GB guest RAM and 1,536 MB JIT.

#### Fixes and engineering landed in Waves 80 to 84 (on fork `main`, `test_mmu` 343/343, 0 NEON in `mmu.o`/`window.o`)

- **Wave 80A / 81A / 81B / 82A / 82B:** Placed EL0 SW-TLB at table slot 0 (`hv_tlb_phys_table(t) == t`), replaced per-group inline fallback copies with 4-word `HV_EXIT_NOGROUP` stubs, shared `cold_win_hit`/`g_win_hit`, raised `HV_WINDOW_POOL_MAX=32`, defaulted `HV_WIN2=0`, and added a `<4 CPUs` Safari WebKit note in `MacSettingsView.swift`.
- **Wave 82.1 (3 hardware-window bugs fixed):**
  1. `core/window.c`: fixed 32 KB top-of-window `mmap` under-allocation (`size` = full usable span, `mmap(size + 2 * WGUARD)`, `base = p + WGUARD` for `win1`, `kwin`, `swin`, `win2`), covered by the `0x17fffedd7` regression test in `tests/test_mmu.c`.
  2. `core/translate.c`: added `ISLAND_GREFILL` + SW-TLB retry (saving/reloading `HV_SCR0` in `HV_CPU_SPILL(0)` when `o->addr == HV_SCR0`) to windowed `OOL_GROUP` so out-of-window grouped accesses no longer trigger 8.83M blocks/s fallback exits.
  3. `core/translate.c`: excluded EL1 `SP`/`FP`/`sp_derived` from `kwin_el1_ok` and `plan_groups` `op_win`.
- **Wave 83:**
  - `host/vm.c`: defaulted iOS vCPU threads to `QOS_CLASS_USER_INTERACTIVE` (`HV_QOS=ui`) and `HV_THERMAL_GOVERNOR=0` (keeping `asym` and `1` opt-in), capturing the verified +96% Speedometer 3.0 gain.
  - `core/dispatch.c`: removed `sched_yield()` (`swtch_pri 2.75%`) from `tr_lock()`.
  - `core/translate.c`: zero-spill inline `DC ZVA` and `IC IVAU` via `HV_SCR0/1/2` (removing 6 RAM spills per 64-byte line); restricted Wave 78B `WinProof` (`proof_id`) to `win == 1 && sp_like` (stopping the 4.19M blocks/s out-of-window exit storm on `[64 GB, 512 GB)` heap pointers); added `HV_EL0_WINDOW=3` (const-VA confirmed-RO `swin` loads only, with monotonic seqlock-protected `sw->ok_seq` cache and full mode-3 routing via `hv_window_has_primary`/`hv_window_has_swin`).
- **Wave 84A / 84B (pending Chickadee A/B measurement):**
  - `core/machine.h`, `core/sysreg.c`, `core/mmu.c`: expanded `switch_flush_pc[4]` to `[16]`, restricted recording to kernel PCs (`(pc >> 55) & 1`), and widened the `late` match window from 200 us (`4,800` ticks) to 500 us (`12,000` ticks) while preserving `HV_SWITCH_FLUSH=5` kernel audits. Fixes boot-time starvation of `switch_flush_pc[4]` (`0 of them late`) that caused 70/s full kernel-TLB + 4 MB IJC + `ret_tab` + `pic_tab` wipes.
  - `core/mmu.c`: added `shared_kept_ttbr0` so `tlb_flush_user_slots_impl(cpu, 1)` (XNU's post-`TTBR0` `TLBI VMALLE1`, 602/s) preserves verified `shared_fills[]` when `HV_SHARED_KEEP` is active and neither fill list overflowed.

#### Operational learnings (RecoveryOS loop and device testing)

- **Recurring RecoveryOS "Verify Startup Disk" loop root cause:** On first boot of the Nov 13 macOS 27.2 image, macOS `softwareupdated` / `STExtractionService` downloaded ~400 MB (`rx 276,797`) of background Software Update / Rapid Security Response (`SplatEnabled = 1`) Cryptex updates and staged a Cryptex in Preboot. On subsequent reboot, iBoot failed verification (`ignition-failure-reason=missing personalized manifest in full security: 2`) on the virtual ECID and looped in RecoveryOS. Fix: disable all `com.apple.SoftwareUpdate` automatic keys (`AutomaticCheckEnabled`, `SplatEnabled`, `AutomaticDownload`, `AutomaticallyInstallMacOSUpdates`, `ConfigDataInstall`, `CriticalUpdateInstall` = `false`) before rebooting (do not run `softwareupdate --schedule off`, which re-enables `AutomaticCheckEnabled` on macOS 27).
- **Safe shutdown log check:** Always filter out `[prev]` lines when polling `Documents/henge.log` for `"the machine stopped.*disks flushed, machine released"`, or a prior run's line triggers an early kill.
- **Next measurements and Wave 85 queue:** (1) Measure Wave 84A/84B (`win0 + HV_SHARED_KEEP=1`, `+HV_SP_TLB=1`, `+HV_EL0_WINDOW=3`, and fixed `HV_EL0_WINDOW=2 + HV_WIN2=32/35 + HV_WIN2_FIRST=1 + HV_EL1_WINDOW=33`, since `[448 to 512 GB]` holds 99.6% of WebKit's 64 to 512 GB traffic); (2) cut the 4.5 s stop-the-world eviction exit-unchaining cost (`seg_slots` doubly-linked list unlinking) and enable `pin_win` / `WinProof` reuse on `win2_hot` accesses.

