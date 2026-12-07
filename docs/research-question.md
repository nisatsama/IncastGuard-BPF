# Research Question and Evaluation Criteria

## 1. Research Question

> In a shallow-buffered Linux Top-of-Rack network under synchronized N-to-1 partition-aggregate incast ($N \in \{4, 8, 16, 32\}$) and mixed background traffic, how does augmenting ECN-based proportional congestion control (DCTCP) with instantaneous RTT-target pacing through Linux eBPF `tcp_congestion_ops` affect p99 Flow Completion Time (FCT), packet drops, and throughput across burst intensities, compared with stock Linux CUBIC, BBR, DCTCP, and DCTCP with `sch_fq`?

This statement is treated strictly as an empirical hypothesis to test—not an assumed result.

## 2. Baselines and Mandatory Ablation

Every experimental configuration will evaluate:

1. **CUBIC** — Default Linux loss-based TCP congestion control.
2. **BBR** — Rate- and min-RTT-based congestion control (if available and verified on the target Ubuntu 24.04 kernel).
3. **DCTCP** — Stock ECN-proportional congestion control without `sch_fq` pacing.
4. **DCTCP + `sch_fq` (Mandatory Ablation)** — Stock DCTCP paired with kernel Fair Queueing pacing, without any custom delay-feedback logic.
5. **IncastGuard-BPF (Phase 5 Prototype)** — DCTCP-derived `tcp_congestion_ops` eBPF controller with a bounded RTT-target pacing adjustment and an explicit runtime toggle to disable the custom delay logic for direct parity verification against `DCTCP + sch_fq`.

## 3. Explicit Falsification Criteria

The proposed delay-augmented controller is falsified (or provides no justified benefit) under the tested regimes if either of the following holds:

1. **Throughput Penalty Without Tail-Latency Payoff:** Delay/pacing behavior causes more than **15%** elephant-flow throughput loss while improving p99 FCT by less than **5%**.
2. **Pacing-Only Confounder:** Stock **DCTCP + `sch_fq`** alone explains more than **90%** of the observed p99 FCT improvement over unpaced DCTCP, leaving no statistically significant benefit attributable to the custom delay-feedback logic.

Thresholds may only be revised with a documented rationale and explicit approval prior to running the final campaign. Negative, mixed, and failure-regime findings will be reported directly alongside positive results.

## 4. Scope Boundary

IncastGuard-BPF is a controlled single-host Linux network-namespace research prototype intended for reproducible empirical study—not a production data-center congestion-control stack.
