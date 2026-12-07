import { useMemo, useState } from 'react';

const FAN_IN_OPTIONS = [4, 8, 16, 32] as const;

export function TopologyCalculator() {
  const [fanIn, setFanIn] = useState<number>(16);
  const [rateMbps, setRateMbps] = useState<number>(200);
  const [baseRttMs, setBaseRttMs] = useState<number>(1.0);
  const [responseKb, setResponseKb] = useState<number>(64);
  const [redThresholdKb, setRedThresholdKb] = useState<number>(30);
  const [bufferLimitKb, setBufferLimitKb] = useState<number>(150);

  const metrics = useMemo(() => {
    const rateBytesPerSec = (rateMbps * 1_000_000) / 8;
    const bdpBytes = rateBytesPerSec * (baseRttMs / 1000);
    const bdpKb = bdpBytes / 1024;
    const totalBurstKb = fanIn * responseKb;
    const totalBurstBytes = totalBurstKb * 1024;
    const serializationDrainMs = (totalBurstBytes / rateBytesPerSec) * 1000;
    const redDelayMs = ((redThresholdKb * 1024) / rateBytesPerSec) * 1000;
    const maxQueueDelayMs = ((bufferLimitKb * 1024) / rateBytesPerSec) * 1000;
    const initCwndBurstKb = fanIn * 10 * 1.46; // 10 MSS (~1460B) per synchronized sender
    const overflowRisk =
      initCwndBurstKb > bufferLimitKb
        ? 'High: Synchronized IW10 burst exceeds shallow buffer limit'
        : initCwndBurstKb > redThresholdKb
          ? 'Moderate: Synchronized IW10 burst triggers RED/ECN marking'
          : 'Low: Initial burst stays below ECN marking threshold';

    return {
      bdpKb,
      totalBurstKb,
      serializationDrainMs,
      redDelayMs,
      maxQueueDelayMs,
      initCwndBurstKb,
      overflowRisk,
    };
  }, [fanIn, rateMbps, baseRttMs, responseKb, redThresholdKb, bufferLimitKb]);

  const visibleSenders = Math.min(fanIn, 4);

  return (
    <div className="grid grid-cols-1 lg:grid-cols-12 gap-8 items-start">
      {/* Parameter Controls */}
      <div className="lg:col-span-4 bg-white border border-slate-200 rounded-lg p-6 space-y-6">
        <div>
          <h3 className="text-base font-semibold text-slate-900">Analytical Queue-Budget Inputs</h3>
          <p className="mt-1 text-sm text-slate-600">
            First-order sizing math for Phase 1 testbed calibration. Values below are analytical
            bounds, not measured kernel data.
          </p>
        </div>

        <div className="space-y-2">
          <div className="flex items-center justify-between text-sm">
            <span className="font-medium text-slate-700">Incast Fan-in (N)</span>
            <span className="font-mono tabular-nums text-slate-900">{fanIn} senders</span>
          </div>
          <div className="grid grid-cols-4 gap-1 p-1 bg-slate-100 rounded-md">
            {FAN_IN_OPTIONS.map((n) => (
              <button
                key={n}
                type="button"
                onClick={() => setFanIn(n)}
                className={`py-1.5 text-xs font-mono tabular-nums font-medium rounded transition-colors whitespace-nowrap ${
                  fanIn === n
                    ? 'bg-white text-blue-700 shadow-xs'
                    : 'text-slate-600 hover:text-slate-900'
                }`}
              >
                N={n}
              </button>
            ))}
          </div>
        </div>

        <label className="block space-y-2">
          <div className="flex items-center justify-between text-sm">
            <span className="font-medium text-slate-700">Bottleneck Rate (TBF)</span>
            <span className="font-mono tabular-nums text-slate-900">{rateMbps} Mbps</span>
          </div>
          <input
            type="range"
            min={50}
            max={1000}
            step={50}
            value={rateMbps}
            onChange={(e) => setRateMbps(Number(e.target.value))}
            className="w-full accent-blue-600 cursor-pointer"
          />
        </label>

        <label className="block space-y-2">
          <div className="flex items-center justify-between text-sm">
            <span className="font-medium text-slate-700">Base Propagation RTT (netem)</span>
            <span className="font-mono tabular-nums text-slate-900">{baseRttMs.toFixed(1)} ms</span>
          </div>
          <input
            type="range"
            min={0.2}
            max={5.0}
            step={0.2}
            value={baseRttMs}
            onChange={(e) => setBaseRttMs(Number(e.target.value))}
            className="w-full accent-blue-600 cursor-pointer"
          />
        </label>

        <label className="block space-y-2">
          <div className="flex items-center justify-between text-sm">
            <span className="font-medium text-slate-700">Response Size per Sender</span>
            <span className="font-mono tabular-nums text-slate-900">{responseKb} KiB</span>
          </div>
          <input
            type="range"
            min={16}
            max={256}
            step={16}
            value={responseKb}
            onChange={(e) => setResponseKb(Number(e.target.value))}
            className="w-full accent-blue-600 cursor-pointer"
          />
        </label>

        <div className="grid grid-cols-2 gap-4 pt-2 border-t border-slate-200">
          <label className="block space-y-1.5">
            <span className="block text-xs font-medium text-slate-600">RED K (KiB)</span>
            <input
              type="number"
              min={5}
              max={500}
              value={redThresholdKb}
              onChange={(e) => setRedThresholdKb(Math.max(5, Number(e.target.value) || 5))}
              className="w-full px-3 py-1.5 text-sm font-mono tabular-nums bg-slate-50 border border-slate-200 rounded-md text-slate-900 focus:outline-none focus:ring-2 focus:ring-blue-600"
            />
          </label>
          <label className="block space-y-1.5">
            <span className="block text-xs font-medium text-slate-600">Buffer Limit (KiB)</span>
            <input
              type="number"
              min={20}
              max={1000}
              value={bufferLimitKb}
              onChange={(e) => setBufferLimitKb(Math.max(20, Number(e.target.value) || 20))}
              className="w-full px-3 py-1.5 text-sm font-mono tabular-nums bg-slate-50 border border-slate-200 rounded-md text-slate-900 focus:outline-none focus:ring-2 focus:ring-blue-600"
            />
          </label>
        </div>
      </div>

      {/* Topology Diagram + Analytical Readouts */}
      <div className="lg:col-span-8 space-y-6">
        <div className="bg-white border border-slate-200 rounded-lg p-6">
          <div className="flex flex-wrap items-baseline justify-between gap-2 pb-4 border-b border-slate-200">
            <h3 className="text-base font-semibold text-slate-900">
              Planned Phase 1 Namespace Topology (ig- Prefixed)
            </h3>
            <span className="text-xs font-mono text-slate-500">
              veth links · TSO/GSO/GRO disabled · isolated netns
            </span>
          </div>

          <div className="mt-5 overflow-x-auto">
            <svg
              viewBox="0 0 760 230"
              className="w-full min-w-[560px] h-auto"
              role="img"
              aria-label="N-to-1 Linux network namespace topology with sender namespaces, Top-of-Rack switch bottleneck, and epoll aggregator"
            >
              {/* Sender Namespaces */}
              {Array.from({ length: visibleSenders }).map((_, idx) => {
                const y = 20 + idx * 50;
                const label =
                  idx === visibleSenders - 1 && fanIn > 4
                    ? `ig-sender-${fanIn}`
                    : `ig-sender-${idx + 1}`;
                return (
                  <g key={label}>
                    <rect
                      x={16}
                      y={y}
                      width={158}
                      height={36}
                      rx={4}
                      fill="#F8FAFC"
                      stroke="#CBD5E1"
                      strokeWidth={1.25}
                    />
                    <text
                      x={28}
                      y={y + 16}
                      fontSize={11}
                      fontFamily="IBM Plex Mono, monospace"
                      fontWeight={600}
                      fill="#0F172A"
                    >
                      {label}
                    </text>
                    <text
                      x={28}
                      y={y + 30}
                      fontSize={9.5}
                      fontFamily="IBM Plex Mono, monospace"
                      fill="#64748B"
                    >
                      veth + CC / sch_fq
                    </text>
                    <path
                      d={`M 174 ${y + 18} C 235 ${y + 18}, 240 115, 290 115`}
                      fill="none"
                      stroke="#94A3B8"
                      strokeWidth={1.25}
                    />
                  </g>
                );
              })}

              {fanIn > 4 && (
                <text
                  x={95}
                  y={162}
                  textAnchor="middle"
                  fontSize={10}
                  fontFamily="IBM Plex Mono, monospace"
                  fill="#64748B"
                >
                  ... {fanIn - 3} more senders
                </text>
              )}

              {/* ToR Switch Namespace */}
              <rect
                x={290}
                y={42}
                width={216}
                height={146}
                rx={6}
                fill="#FFFFFF"
                stroke="#2563EB"
                strokeWidth={1.5}
              />
              <text
                x={306}
                y={66}
                fontSize={12}
                fontFamily="IBM Plex Mono, monospace"
                fontWeight={600}
                fill="#1E3A8A"
              >
                ig-tor (ToR Switch)
              </text>
              <line x1={306} y1={76} x2={490} y2={76} stroke="#E2E8F0" strokeWidth={1} />
              <text x={306} y={96} fontSize={10.5} fontFamily="IBM Plex Mono, monospace" fill="#334155">
                Bottleneck: {rateMbps} Mbps TBF
              </text>
              <text x={306} y={116} fontSize={10.5} fontFamily="IBM Plex Mono, monospace" fill="#334155">
                RED ECN K: {redThresholdKb} KiB
              </text>
              <text x={306} y={136} fontSize={10.5} fontFamily="IBM Plex Mono, monospace" fill="#334155">
                Shallow Limit: {bufferLimitKb} KiB
              </text>
              <text x={306} y={156} fontSize={10.5} fontFamily="IBM Plex Mono, monospace" fill="#334155">
                netem Delay: {(baseRttMs / 2).toFixed(2)} ms/dir
              </text>
              <text x={306} y={175} fontSize={9.5} fontFamily="IBM Plex Mono, monospace" fill="#64748B">
                Egress: ig-tor-agg
              </text>

              {/* Bottleneck Link */}
              <line
                x1={506}
                y1={115}
                x2={578}
                y2={115}
                stroke="#2563EB"
                strokeWidth={2}
                strokeDasharray="4 3"
              />
              <polygon points="578,115 570,110 570,120" fill="#2563EB" />
              <text
                x={542}
                y={104}
                textAnchor="middle"
                fontSize={9.5}
                fontFamily="IBM Plex Mono, monospace"
                fill="#1D4ED8"
              >
                {rateMbps}M
              </text>

              {/* Aggregator Namespace */}
              <rect
                x={578}
                y={64}
                width={166}
                height={102}
                rx={6}
                fill="#F8FAFC"
                stroke="#334155"
                strokeWidth={1.25}
              />
              <text
                x={594}
                y={88}
                fontSize={12}
                fontFamily="IBM Plex Mono, monospace"
                fontWeight={600}
                fill="#0F172A"
              >
                ig-agg (Receiver)
              </text>
              <text x={594} y={108} fontSize={10} fontFamily="IBM Plex Mono, monospace" fill="#475569">
                C epoll RPC engine
              </text>
              <text x={594} y={126} fontSize={10} fontFamily="IBM Plex Mono, monospace" fill="#475569">
                CLOCK_MONOTONIC FCT
              </text>
              <text x={594} y={144} fontSize={10} fontFamily="IBM Plex Mono, monospace" fill="#475569">
                + background flow
              </text>
            </svg>
          </div>
        </div>

        {/* Analytical Numbers Grid */}
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-4">
          <div className="bg-white border border-slate-200 rounded-lg p-4">
            <p className="text-xs text-slate-500">Link BDP (Rate × RTT)</p>
            <p className="mt-1.5 text-xl font-mono tabular-nums font-semibold text-slate-900">
              {metrics.bdpKb.toFixed(1)}
              <span className="ml-1 text-xs font-normal text-slate-500">KiB</span>
            </p>
          </div>
          <div className="bg-white border border-slate-200 rounded-lg p-4">
            <p className="text-xs text-slate-500">Total Incast Burst</p>
            <p className="mt-1.5 text-xl font-mono tabular-nums font-semibold text-slate-900">
              {metrics.totalBurstKb.toFixed(0)}
              <span className="ml-1 text-xs font-normal text-slate-500">KiB</span>
            </p>
          </div>
          <div className="bg-white border border-slate-200 rounded-lg p-4">
            <p className="text-xs text-slate-500">Min Drain Time</p>
            <p className="mt-1.5 text-xl font-mono tabular-nums font-semibold text-slate-900">
              {metrics.serializationDrainMs.toFixed(2)}
              <span className="ml-1 text-xs font-normal text-slate-500">ms</span>
            </p>
          </div>
          <div className="bg-white border border-slate-200 rounded-lg p-4">
            <p className="text-xs text-slate-500">Queue Delay @ K / Max</p>
            <p className="mt-1.5 text-xl font-mono tabular-nums font-semibold text-slate-900">
              {metrics.redDelayMs.toFixed(2)}
              <span className="mx-1 text-xs font-normal text-slate-400">/</span>
              {metrics.maxQueueDelayMs.toFixed(2)}
              <span className="ml-1 text-xs font-normal text-slate-500">ms</span>
            </p>
          </div>
        </div>

        <div className="bg-white border border-slate-200 rounded-lg p-4 flex flex-col sm:flex-row sm:items-center sm:justify-between gap-2 text-sm">
          <div className="text-slate-700">
            <span className="font-medium text-slate-900">Analytical IW10 Arrival Estimate: </span>
            <span className="font-mono tabular-nums">{metrics.initCwndBurstKb.toFixed(1)} KiB</span>
            <span className="mx-2 text-slate-300">·</span>
            <span>{metrics.overflowRisk}</span>
          </div>
        </div>
      </div>
    </div>
  );
}
