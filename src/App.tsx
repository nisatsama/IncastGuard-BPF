import { useState } from 'react';
import { Check, Copy, ChevronDown, ChevronUp } from 'lucide-react';
import {
  WORKSPACE_AUDIT_CHECKS,
  BASELINE_SPECS,
  METRIC_DEFINITIONS,
  PHASE_MILESTONES,
  NATIVE_LINUX_AUDIT_SCRIPT,
  type CapabilityStatus,
} from './data/auditData';
import { TopologyCalculator } from './components/TopologyCalculator';

type FilterState = 'all' | CapabilityStatus;

const STATUS_META: Record<CapabilityStatus, { label: string; className: string }> = {
  verified: { label: 'Verified', className: 'text-emerald-700 font-medium' },
  blocked: { label: 'Blocked (gVisor)', className: 'text-rose-700 font-medium' },
  missing: { label: 'Missing Package', className: 'text-amber-700 font-medium' },
  partial: { label: 'Partial', className: 'text-slate-700 font-medium' },
};

export function App() {
  const [statusFilter, setStatusFilter] = useState<FilterState>('all');
  const [selectedBaseline, setSelectedBaseline] = useState<string>(BASELINE_SPECS[3].id);
  const [copied, setCopied] = useState<boolean>(false);
  const [expandedPhase, setExpandedPhase] = useState<string>('Phase 0');

  const filteredChecks =
    statusFilter === 'all'
      ? WORKSPACE_AUDIT_CHECKS
      : WORKSPACE_AUDIT_CHECKS.filter((item) => item.status === statusFilter);

  const activeBaseline =
    BASELINE_SPECS.find((b) => b.id === selectedBaseline) ?? BASELINE_SPECS[0];

  const counts = {
    verified: WORKSPACE_AUDIT_CHECKS.filter((c) => c.status === 'verified').length,
    blocked: WORKSPACE_AUDIT_CHECKS.filter((c) => c.status === 'blocked').length,
    missing: WORKSPACE_AUDIT_CHECKS.filter((c) => c.status === 'missing').length,
  };

  async function handleCopyScript() {
    try {
      await navigator.clipboard.writeText(NATIVE_LINUX_AUDIT_SCRIPT);
      setCopied(true);
      window.setTimeout(() => setCopied(false), 2000);
    } catch {
      setCopied(false);
    }
  }

  return (
    <div className="min-h-screen bg-slate-50 text-slate-900">
      {/* Strict 3-Zone Top Bar */}
      <header className="sticky top-0 z-20 bg-white/95 backdrop-blur-xs border-b border-slate-200">
        <div className="max-w-7xl mx-auto px-6 h-16 flex items-center justify-between gap-8">
          <a
            href="#overview"
            className="text-base font-semibold tracking-tight text-slate-900 whitespace-nowrap shrink-0"
          >
            IncastGuard-BPF
          </a>

          <nav
            aria-label="Primary sections"
            className="hidden md:flex items-center gap-6 text-sm font-medium text-slate-600"
          >
            <a href="#audit" className="hover:text-slate-900 transition-colors whitespace-nowrap shrink-0">
              Environment Audit
            </a>
            <a href="#topology" className="hover:text-slate-900 transition-colors whitespace-nowrap shrink-0">
              Topology Budget
            </a>
            <a href="#protocol" className="hover:text-slate-900 transition-colors whitespace-nowrap shrink-0">
              Baselines & Metrics
            </a>
            <a href="#roadmap" className="hover:text-slate-900 transition-colors whitespace-nowrap shrink-0">
              Phases 0–7
            </a>
          </nav>

          <button
            type="button"
            onClick={handleCopyScript}
            className="inline-flex items-center gap-2 px-4 py-2 text-xs font-medium text-white bg-blue-600 hover:bg-blue-700 rounded-md transition-colors whitespace-nowrap shrink-0 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-blue-600 focus-visible:ring-offset-2"
          >
            {copied ? <Check className="w-3.5 h-3.5" aria-hidden="true" /> : <Copy className="w-3.5 h-3.5" aria-hidden="true" />}
            <span>{copied ? 'Copied Script' : 'Copy Host Audit Script'}</span>
          </button>
        </div>
      </header>

      <main className="max-w-7xl mx-auto px-6 py-10 space-y-16">
        {/* Hero / Research Question */}
        <section id="overview" className="space-y-8">
          <div className="grid grid-cols-1 lg:grid-cols-12 gap-8 items-start">
            <div className="lg:col-span-8 space-y-4">
              <div className="flex flex-wrap items-center gap-2 text-xs text-slate-500">
                <span>Phase 0 Audit</span>
                <span aria-hidden="true">·</span>
                <span>Linux eBPF tcp_congestion_ops</span>
                <span aria-hidden="true">·</span>
                <span>Native Linux Testbed Required</span>
              </div>

              <h1 className="text-3xl sm:text-4xl font-semibold tracking-tight text-slate-900 leading-tight [text-wrap:balance]">
                Regime-Aware Evaluation of Delay-Augmented eBPF Congestion Control for Data-Center Incast
              </h1>

              <p className="text-base text-slate-600 leading-relaxed max-w-3xl">
                In a shallow-buffered Linux Top-of-Rack network under synchronized N-to-1
                partition-aggregate incast (N ∈ &#123;4, 8, 16, 32&#125;) and mixed background
                traffic, does augmenting ECN-based DCTCP with instantaneous RTT-target pacing via{' '}
                <code className="text-sm text-slate-800">BPF_PROG_TYPE_STRUCT_OPS</code> reduce p99
                Flow Completion Time and packet drops compared against stock CUBIC, BBR, DCTCP, and
                the mandatory DCTCP + <code className="text-sm text-slate-800">sch_fq</code>{' '}
                ablation?
              </p>
            </div>

            <div className="lg:col-span-4 bg-white border border-slate-200 rounded-lg p-6 space-y-4">
              <h2 className="text-sm font-semibold text-slate-900">Explicit Falsification Criteria</h2>
              <div className="space-y-3 text-sm text-slate-600">
                <p>
                  <span className="font-mono font-medium text-slate-900">F1 · Throughput Cost:</span>{' '}
                  Delay-pacing causes &gt;15% elephant-flow throughput loss while improving p99 FCT
                  by &lt;5%.
                </p>
                <div className="border-t border-slate-100" />
                <p>
                  <span className="font-mono font-medium text-slate-900">F2 · Pacing Confounder:</span>{' '}
                  Stock DCTCP + <code className="text-xs text-slate-800">sch_fq</code> alone
                  explains &gt;90% of the p99 FCT improvement without custom delay feedback.
                </p>
              </div>
            </div>
          </div>

          {/* Summary Strip */}
          <div className="grid grid-cols-2 lg:grid-cols-4 gap-4">
            <div className="bg-white border border-slate-200 rounded-lg p-5">
              <p className="text-xs text-slate-500">Current Workspace Kernel</p>
              <p className="mt-1.5 text-lg font-mono font-semibold text-rose-700">4.19.0-gvisor</p>
              <p className="mt-1 text-xs text-slate-500">Userspace sandbox, not native Linux</p>
            </div>
            <div className="bg-white border border-slate-200 rounded-lg p-5">
              <p className="text-xs text-slate-500">Audited Capabilities</p>
              <p className="mt-1.5 text-lg font-mono tabular-nums font-semibold text-slate-900">
                {counts.verified} OK · {counts.blocked} Blocked · {counts.missing} Missing
              </p>
              <p className="mt-1 text-xs text-slate-500">All 9 checks directly executed</p>
            </div>
            <div className="bg-white border border-slate-200 rounded-lg p-5">
              <p className="text-xs text-slate-500">Imported Repository State</p>
              <p className="mt-1.5 text-lg font-mono font-semibold text-slate-900">README.md only</p>
              <p className="mt-1 text-xs text-slate-500">No .git directory in container</p>
            </div>
            <div className="bg-white border border-slate-200 rounded-lg p-5">
              <p className="text-xs text-slate-500">Measured Benchmark Data</p>
              <p className="mt-1.5 text-lg font-mono font-semibold text-slate-900">None yet</p>
              <p className="mt-1 text-xs text-slate-500">Awaiting native Linux Phase 1–3 runs</p>
            </div>
          </div>
        </section>

        {/* Section 1: Empirical Environment Audit */}
        <section id="audit" className="space-y-6 pt-4 border-t border-slate-200">
          <div className="flex flex-col sm:flex-row sm:items-end justify-between gap-4">
            <div>
              <h2 className="text-xl font-semibold text-slate-900">
                01. Empirical Environment & Capability Audit
              </h2>
              <p className="mt-1 text-sm text-slate-600">
                Direct probe results from this workspace container. Kernel networking and eBPF
                loading require a native Linux host (kernel &ge; 6.1 with BTF).
              </p>
            </div>

            <div className="flex items-center gap-1 p-1 bg-slate-200/70 rounded-md self-start sm:self-auto">
              {(
                [
                  ['all', 'All'],
                  ['blocked', 'Blocked'],
                  ['missing', 'Missing'],
                  ['verified', 'Verified'],
                ] as const
              ).map(([value, label]) => (
                <button
                  key={value}
                  type="button"
                  onClick={() => setStatusFilter(value)}
                  className={`px-3 py-1.5 text-xs font-medium rounded transition-colors whitespace-nowrap shrink-0 ${
                    statusFilter === value
                      ? 'bg-white text-slate-900 shadow-xs'
                      : 'text-slate-600 hover:text-slate-900'
                  }`}
                >
                  {label}
                </button>
              ))}
            </div>
          </div>

          <div className="bg-white border border-slate-200 rounded-lg overflow-hidden">
            <div className="overflow-x-auto">
              <table className="w-full text-left border-collapse">
                <thead>
                  <tr className="border-b border-slate-200 bg-slate-50 text-xs font-medium text-slate-500">
                    <th className="py-3 px-4">Capability</th>
                    <th className="py-3 px-4">Status</th>
                    <th className="py-3 px-4">Measured Workspace Evidence</th>
                    <th className="py-3 px-4">Target Native Linux Requirement</th>
                  </tr>
                </thead>
                <tbody className="divide-y divide-slate-200 text-sm">
                  {filteredChecks.map((check) => {
                    const meta = STATUS_META[check.status];
                    return (
                      <tr key={check.id} className="align-top hover:bg-slate-50/70 transition-colors">
                        <td className="py-3.5 px-4 font-medium text-slate-900 whitespace-nowrap">
                          {check.capability}
                        </td>
                        <td className={`py-3.5 px-4 whitespace-nowrap ${meta.className}`}>
                          {meta.label}
                        </td>
                        <td className="py-3.5 px-4 text-slate-600 font-mono text-xs leading-relaxed">
                          {check.evidence}
                        </td>
                        <td className="py-3.5 px-4 text-slate-600 text-xs leading-relaxed">
                          {check.targetRequirement}
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </div>

          {/* Native Host Audit Script Preview */}
          <div className="bg-white border border-slate-200 rounded-lg p-6 space-y-3">
            <div className="flex flex-wrap items-center justify-between gap-3">
              <div>
                <h3 className="text-sm font-semibold text-slate-900">
                  Target Native Linux Read-Only Verification Command
                </h3>
                <p className="text-xs text-slate-500">
                  Run on your native Linux host or VM to verify kernel BTF, tcp_congestion_ops
                  fields, ECN sysctl, and qdisc tooling before Phase 1.
                </p>
              </div>
              <button
                type="button"
                onClick={handleCopyScript}
                className="inline-flex items-center gap-1.5 px-3 py-1.5 text-xs font-medium text-slate-700 bg-slate-100 hover:bg-slate-200 rounded-md transition-colors whitespace-nowrap shrink-0"
              >
                {copied ? <Check className="w-3.5 h-3.5 text-emerald-700" aria-hidden="true" /> : <Copy className="w-3.5 h-3.5" aria-hidden="true" />}
                <span>{copied ? 'Copied' : 'Copy'}</span>
              </button>
            </div>
            <pre className="p-4 bg-slate-950 text-slate-100 rounded-md text-xs overflow-x-auto leading-relaxed">
              <code>{NATIVE_LINUX_AUDIT_SCRIPT}</code>
            </pre>
          </div>
        </section>

        {/* Section 2: Interactive Topology & Queue-Budget Planner */}
        <section id="topology" className="space-y-6 pt-4 border-t border-slate-200">
          <div>
            <h2 className="text-xl font-semibold text-slate-900">
              02. Phase 1 Topology & Queue-Budget Calibration
            </h2>
            <p className="mt-1 text-sm text-slate-600">
              Explore how fan-in, bottleneck bandwidth, propagation delay, and shallow RED/ECN
              thresholds interact analytically before deploying the native Linux namespace testbed.
            </p>
          </div>

          <TopologyCalculator />
        </section>

        {/* Section 3: Stock Baselines, Ablation & Metric Definitions */}
        <section id="protocol" className="space-y-8 pt-4 border-t border-slate-200">
          <div className="space-y-4">
            <div>
              <h2 className="text-xl font-semibold text-slate-900">
                03. Congestion-Control Baselines & Verification Protocol
              </h2>
              <p className="mt-1 text-sm text-slate-600">
                Every baseline must pass independent active-configuration checks before results are
                accepted; failed or invalid runs stay visible in logs.
              </p>
            </div>

            <div className="flex flex-wrap gap-1.5 p-1 bg-slate-200/70 rounded-md w-fit">
              {BASELINE_SPECS.map((spec) => (
                <button
                  key={spec.id}
                  type="button"
                  onClick={() => setSelectedBaseline(spec.id)}
                  className={`px-3 py-1.5 text-xs font-medium rounded transition-colors whitespace-nowrap shrink-0 ${
                    selectedBaseline === spec.id
                      ? 'bg-white text-blue-700 shadow-xs'
                      : 'text-slate-600 hover:text-slate-900'
                  }`}
                >
                  {spec.label}
                </button>
              ))}
            </div>

            <div className="bg-white border border-slate-200 rounded-lg p-6 grid grid-cols-1 lg:grid-cols-12 gap-6">
              <div className="lg:col-span-5 space-y-3">
                <h3 className="text-base font-semibold text-slate-900">{activeBaseline.label}</h3>
                <p className="text-sm text-slate-600">{activeBaseline.role}</p>
                <dl className="pt-2 space-y-2 text-xs border-t border-slate-100">
                  <div className="flex justify-between gap-4">
                    <dt className="text-slate-500">Algorithm</dt>
                    <dd className="font-mono text-slate-900 text-right">{activeBaseline.ccAlgo}</dd>
                  </div>
                  <div className="flex justify-between gap-4">
                    <dt className="text-slate-500">Sender Qdisc</dt>
                    <dd className="font-mono text-slate-900 text-right">{activeBaseline.qdisc}</dd>
                  </div>
                  <div className="flex justify-between gap-4">
                    <dt className="text-slate-500">ECN Mode</dt>
                    <dd className="font-mono text-slate-900 text-right">{activeBaseline.ecn}</dd>
                  </div>
                </dl>
              </div>

              <div className="lg:col-span-7 lg:border-l lg:border-slate-200 lg:pl-6 space-y-3">
                <h4 className="text-sm font-semibold text-slate-900">
                  Mandatory Runtime Verification Checks
                </h4>
                <ol className="space-y-2 text-sm text-slate-600 list-decimal list-inside">
                  {activeBaseline.verificationSteps.map((step) => (
                    <li key={step} className="leading-relaxed">
                      {step}
                    </li>
                  ))}
                </ol>
              </div>
            </div>
          </div>

          {/* Metrics Definitions Table */}
          <div className="space-y-3">
            <h3 className="text-base font-semibold text-slate-900">
              Metric Definitions, Sources & Known Limitations
            </h3>
            <div className="bg-white border border-slate-200 rounded-lg overflow-hidden">
              <div className="overflow-x-auto">
                <table className="w-full text-left border-collapse">
                  <thead>
                    <tr className="border-b border-slate-200 bg-slate-50 text-xs font-medium text-slate-500">
                      <th className="py-3 px-4">Metric</th>
                      <th className="py-3 px-4">Source</th>
                      <th className="py-3 px-4">Unit</th>
                      <th className="py-3 px-4">Sampling</th>
                      <th className="py-3 px-4">Documented Limitation</th>
                    </tr>
                  </thead>
                  <tbody className="divide-y divide-slate-200 text-xs">
                    {METRIC_DEFINITIONS.map((metric) => (
                      <tr key={metric.name} className="align-top hover:bg-slate-50/70 transition-colors">
                        <td className="py-3 px-4 font-medium text-slate-900 whitespace-nowrap">
                          {metric.name}
                        </td>
                        <td className="py-3 px-4 font-mono text-slate-700">{metric.source}</td>
                        <td className="py-3 px-4 font-mono text-slate-700 whitespace-nowrap">
                          {metric.unit}
                        </td>
                        <td className="py-3 px-4 text-slate-600 whitespace-nowrap">
                          {metric.interval}
                        </td>
                        <td className="py-3 px-4 text-slate-600 leading-relaxed">
                          {metric.limitation}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </div>
          </div>
        </section>

        {/* Section 4: Incremental Build Roadmap */}
        <section id="roadmap" className="space-y-6 pt-4 border-t border-slate-200">
          <div>
            <h2 className="text-xl font-semibold text-slate-900">
              04. Incremental Implementation Roadmap (Phases 0–7)
            </h2>
            <p className="mt-1 text-sm text-slate-600">
              Strict phase gating: eBPF control logic is implemented only after the baseline
              testbed, measurement pipeline, and stock ablations are verified.
            </p>
          </div>

          <div className="bg-white border border-slate-200 rounded-lg divide-y divide-slate-200">
            {PHASE_MILESTONES.map((item) => {
              const isOpen = expandedPhase === item.phase;
              return (
                <div key={item.phase}>
                  <button
                    type="button"
                    onClick={() => setExpandedPhase(isOpen ? '' : item.phase)}
                    aria-expanded={isOpen}
                    className="w-full px-6 py-4 flex items-center justify-between gap-4 text-left hover:bg-slate-50 transition-colors"
                  >
                    <div className="flex flex-wrap items-baseline gap-3">
                      <span className="font-mono text-xs font-semibold text-blue-700">
                        {item.phase}
                      </span>
                      <span className="text-sm font-semibold text-slate-900">{item.title}</span>
                      <span className="text-xs text-slate-500">
                        · {item.status === 'active' ? 'In Progress' : 'Queued'}
                      </span>
                    </div>
                    {isOpen ? (
                      <ChevronUp className="w-4 h-4 text-slate-400 shrink-0" aria-hidden="true" />
                    ) : (
                      <ChevronDown className="w-4 h-4 text-slate-400 shrink-0" aria-hidden="true" />
                    )}
                  </button>

                  {isOpen && (
                    <div className="px-6 pb-5 pt-1 space-y-3 text-sm">
                      <p className="text-slate-700">
                        <span className="font-medium text-slate-900">Exit criteria: </span>
                        {item.exitCriteria}
                      </p>
                      <ul className="space-y-1.5 text-slate-600 list-disc list-inside">
                        {item.deliverables.map((deliv) => (
                          <li key={deliv}>{deliv}</li>
                        ))}
                      </ul>
                    </div>
                  )}
                </div>
              );
            })}
          </div>
        </section>
      </main>

      <footer className="border-t border-slate-200 bg-white mt-12">
        <div className="max-w-7xl mx-auto px-6 py-6 flex flex-col sm:flex-row items-start sm:items-center justify-between gap-2 text-xs text-slate-500">
          <span>IncastGuard-BPF · Controlled Linux Testbed Research Prototype</span>
          <span>Analytical planning views only — no fabricated kernel benchmarks</span>
        </div>
      </footer>
    </div>
  );
}

export default App;
