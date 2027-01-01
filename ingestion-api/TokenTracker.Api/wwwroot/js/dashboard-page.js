// Dashboard KPIs and charts, computed from the same /dashboard/api/usage-data
// payload the grid pages use.
const TokenTrackerDashboard = (() => {
    // Some tones are close together, so every bar and axis also carries a direct label.
    const PALETTE_LIGHT = ["#97B3AE", "#D2E0D3", "#F0DDD6", "#F2C3B9", "#D6CBBF", "#F0EEEA"];
    // Same hue family, deepened so they don't wash out against the dark card
    // surface (#1C1E26) - the light values are near-white and would be nearly
    // invisible there.
    const PALETTE_DARK = ["#7FA098", "#8FAF93", "#D9A692", "#E0917E", "#B5A594", "#B8B3AA"];

    function palette() {
        return window.matchMedia && window.matchMedia("(prefers-color-scheme: dark)").matches
            ? PALETTE_DARK
            : PALETTE_LIGHT;
    }

    // Canvas -> Chart instance, so a re-render (e.g. the Top N select changing)
    // destroys the previous chart before Chart.js reuses the same canvas.
    const chartInstances = {};

    function makeChart(canvasId, config) {
        if (chartInstances[canvasId]) {
            chartInstances[canvasId].destroy();
        }
        chartInstances[canvasId] = new Chart(document.getElementById(canvasId), config);
        return chartInstances[canvasId];
    }

    // Widens a chart's scrollable inner wrapper so each data point keeps at
    // least `pxPerItem` of room instead of being squeezed to fit the card -
    // the card's own overflow-x:auto (see .chart-scroll) makes the rest scrollable.
    function sizeScroll(wrapId, count, pxPerItem) {
        const wrap = document.getElementById(wrapId);
        if (!wrap || !wrap.parentElement) {
            return;
        }
        const available = wrap.parentElement.clientWidth;
        wrap.style.width = `${Math.max(available, count * pxPerItem)}px`;
    }

    function topNFor(selectId, fallback) {
        const select = document.getElementById(selectId);
        if (!select) {
            return fallback;
        }
        const value = parseInt(select.value, 10);
        return Number.isNaN(value) ? fallback : value;
    }

    const MONTH_NAMES = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

    function dateKey(iso) {
        return iso.slice(0, 10);
    }

    function groupSum(rows, keyFn, valueFn) {
        const map = new Map();
        rows.forEach((row) => {
            const key = keyFn(row);
            map.set(key, (map.get(key) || 0) + valueFn(row));
        });
        return map;
    }

    // Shows the compact form (1.2K / 3.4M) as the headline text with the
    // exact, comma-grouped figure as a hover tooltip - so the card stays
    // scannable but the precise number is still one hover away.
    function setKpi(elementId, value) {
        const el = document.getElementById(elementId);
        if (!el) return;
        el.textContent = TokenTrackerApi.formatCompact(value);
        el.title = value.toLocaleString("en-US");
    }

    function renderKpis(rawUsage, weightedUsage) {
        setKpi("kpi-requests", rawUsage.length);

        const totalTokens = weightedUsage.reduce((sum, r) => sum + r.totalTokens, 0);
        setKpi("kpi-tokens", totalTokens);

        const totalWeighted = weightedUsage.reduce((sum, r) => sum + r.weightedConsumption, 0);
        setKpi("kpi-weighted", Math.round(totalWeighted));
    }

    // Flags a person whose most recent day in the loaded range moved at least
    // 2x their own average of the OTHER days in that range - a cheap,
    // self-relative anomaly check that needs no historical baseline beyond
    // whatever range is already loaded, and no per-person tuning. Also carries
    // the full day-by-day series for the sparkline.
    function computeAnomalies(weightedUsage) {
        const byPerson = new Map();
        weightedUsage.forEach((r) => {
            if (!byPerson.has(r.username)) byPerson.set(r.username, new Map());
            const days = byPerson.get(r.username);
            const day = dateKey(r.createdAt);
            days.set(day, (days.get(day) || 0) + r.weightedConsumption);
        });

        const anomalies = [];
        byPerson.forEach((days, person) => {
            const entries = Array.from(days.entries()).sort((a, b) => a[0].localeCompare(b[0]));
            if (entries.length < 3) return; // too little history to call anything "normal"
            const [latestDay, latestValue] = entries[entries.length - 1];
            const priorValues = entries.slice(0, -1).map(([, v]) => v);
            const avg = priorValues.reduce((sum, v) => sum + v, 0) / priorValues.length;
            if (avg > 0 && latestValue >= avg * 2) {
                anomalies.push({
                    person,
                    day: latestDay,
                    value: latestValue,
                    avg,
                    multiple: latestValue / avg,
                    series: entries.map(([, v]) => v)
                });
            }
        });
        return anomalies.sort((a, b) => b.multiple - a.multiple);
    }

    // Tiny inline trend line - no Chart.js instance needed for something this
    // small. Shows whether the flagged day was a one-off blip or the tail end
    // of a climbing trend, which the multiplier badge alone can't convey.
    function sparklineSvg(values, width, height) {
        if (values.length < 2) return "";
        const max = Math.max(...values);
        const min = Math.min(...values);
        const range = max - min || 1;
        const stepX = width / (values.length - 1);
        const points = values.map((v, i) => {
            const x = i * stepX;
            const y = height - ((v - min) / range) * (height - 2) - 1;
            return `${x.toFixed(1)},${y.toFixed(1)}`;
        }).join(" ");
        return `<svg width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" class="anomaly-sparkline">`
            + `<polyline points="${points}" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round" /></svg>`;
    }

    function renderAnomalies(weightedUsage) {
        const list = document.getElementById("anomalies-list");
        const empty = document.getElementById("anomalies-empty");
        if (!list || !empty) return;

        const anomalies = computeAnomalies(weightedUsage);
        list.innerHTML = "";
        if (!anomalies.length) {
            list.hidden = true;
            empty.style.display = "block";
            return;
        }
        list.hidden = false;
        empty.style.display = "none";

        anomalies.forEach((a) => {
            const row = document.createElement("div");
            row.className = "anomaly-row";

            const badge = document.createElement("span");
            badge.className = "pill pill-danger";
            badge.textContent = `${a.multiple.toFixed(1)}x`;
            row.appendChild(badge);

            const spark = document.createElement("span");
            spark.className = "anomaly-sparkline-wrap";
            spark.innerHTML = sparklineSvg(a.series, 60, 22);
            spark.title = `Last ${a.series.length} days in this range`;
            row.appendChild(spark);

            const textStack = document.createElement("div");
            textStack.className = "anomaly-row-text";

            const name = document.createElement("div");
            name.className = "anomaly-row-name";
            name.textContent = a.person;
            textStack.appendChild(name);

            const parts = a.day.split("-");
            const meta = document.createElement("div");
            meta.className = "anomaly-row-meta";
            meta.textContent = `${Math.round(a.value).toLocaleString("en-US")} weighted tokens on ${parts[1]}/${parts[2]}`
                + ` vs their ${Math.round(a.avg).toLocaleString("en-US")} average`;
            textStack.appendChild(meta);

            row.appendChild(textStack);
            list.appendChild(row);
        });
    }

    function renderDailyTrend(weightedUsage) {
        const byDate = groupSum(weightedUsage, (r) => dateKey(r.createdAt), (r) => r.totalTokens);
        const dates = Array.from(byDate.keys()).sort();
        const labels = dates.map((d) => {
            const parts = d.split("-");
            return `${parts[2]} ${MONTH_NAMES[Number(parts[1]) - 1]}`;
        });
        const values = dates.map((d) => byDate.get(d));
        const color = palette()[0];

        sizeScroll("chart-daily-trend-wrap", dates.length, 55);

        makeChart("chart-daily-trend", {
            type: "line",
            data: {
                labels,
                datasets: [{
                    label: "Tokens",
                    data: values,
                    borderColor: color,
                    backgroundColor: `${color}22`,
                    fill: true,
                    tension: 0.4,
                    pointBackgroundColor: "#fff",
                    pointBorderColor: color,
                    pointRadius: 4,
                    borderWidth: 3
                }]
            },
            options: { responsive: true, maintainAspectRatio: false, plugins: { legend: { display: false } } }
        });
    }

    // Draws each bar's compact value just above it, so exact-ish numbers are
    // readable without hovering or tracing back to the y-axis.
    const barValueLabels = {
        id: "barValueLabels",
        afterDatasetsDraw(chart) {
            const { ctx } = chart;
            const meta = chart.getDatasetMeta(0);
            ctx.save();
            ctx.font = "600 11px sans-serif";
            ctx.textAlign = "left";
            ctx.textBaseline = "middle";
            ctx.fillStyle = getComputedStyle(document.body).color;
            meta.data.forEach((bar, i) => {
                ctx.fillText(Math.round(chart.data.datasets[0].data[i]).toLocaleString("en-US"), bar.x + 6, bar.y);
            });
            ctx.restore();
        }
    };

    function truncateLabel(text, max) {
        return text.length > max ? `${text.slice(0, max - 1)}…` : text;
    }

    function renderTopChart(canvasId, wrapId, labels, values) {
        const colors = palette();
        // Horizontal bars: keep ~32px per row and scroll vertically past that.
        const wrap = document.getElementById(wrapId);
        if (wrap && wrap.parentElement) {
            wrap.style.height = `${Math.max(wrap.parentElement.clientHeight, labels.length * 32 + 30)}px`;
        }

        makeChart(canvasId, {
            type: "bar",
            data: {
                labels,
                datasets: [{
                    data: values,
                    backgroundColor: labels.map((_, i) => colors[i % colors.length]),
                    borderRadius: 6,
                    maxBarThickness: 24
                }]
            },
            options: {
                indexAxis: "y",
                responsive: true,
                maintainAspectRatio: false,
                layout: { padding: { right: 80 } },
                plugins: {
                    legend: { display: false },
                    tooltip: {
                        callbacks: {
                            label: (ctx) => `${Math.round(ctx.raw).toLocaleString("en-US")} weighted tokens`
                        }
                    }
                },
                scales: {
                    x: { beginAtZero: true },
                    y: {
                        grid: { display: false },
                        // Full name stays in the tooltip title.
                        ticks: {
                            autoSkip: false,
                            callback(value) { return truncateLabel(String(this.getLabelForValue(value)), 28); }
                        }
                    }
                }
            },
            plugins: [barValueLabels]
        });
    }

    function escapeHtml(text) {
        return String(text).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
    }

    function renderTopTable(tableViewId, nameHeader, entries) {
        const host = document.getElementById(tableViewId);
        if (!host) return;
        const total = entries.reduce((sum, [, v]) => sum + v, 0);
        const rows = entries.map(([name, value], i) => {
            const pct = total ? ((value / total) * 100).toFixed(1) : "0.0";
            return `<tr><td class="text-right">${i + 1}</td><td>${escapeHtml(name)}</td>`
                + `<td class="text-right">${Math.round(value).toLocaleString("en-US")}</td>`
                + `<td class="text-right">${pct}%</td></tr>`;
        }).join("");
        host.innerHTML = `<table class="data-grid"><thead><tr><th class="text-right">#</th><th>${nameHeader}</th>`
            + `<th class="text-right">Weighted consumption</th><th class="text-right">Share</th></tr></thead>`
            + `<tbody>${rows || '<tr><td colspan="4">No data in this range.</td></tr>'}</tbody></table>`;
    }

    // Chart/Table switch shared by both Top-N cards. Chart.js can't size
    // itself inside a hidden container, so the chart is resized on switch back.
    function initViewToggle(key, canvasId) {
        const toggle = document.querySelector(`[data-view-toggle="${key}"]`);
        const chartView = document.getElementById(`chart-${key}-chartview`);
        const tableView = document.getElementById(`chart-${key}-tableview`);
        if (!toggle || !chartView || !tableView) return;
        toggle.addEventListener("click", (e) => {
            const btn = e.target.closest(".view-toggle-btn");
            if (!btn) return;
            const showTable = btn.dataset.view === "table";
            toggle.querySelectorAll(".view-toggle-btn").forEach((b) => {
                const on = b === btn;
                b.classList.toggle("active", on);
                b.setAttribute("aria-pressed", on ? "true" : "false");
            });
            chartView.hidden = showTable;
            tableView.hidden = !showTable;
            if (!showTable && chartInstances[canvasId]) {
                chartInstances[canvasId].resize();
            }
        });
    }

    function topEntries(map, selectId) {
        const n = topNFor(selectId, 10);
        const sorted = Array.from(map.entries()).sort((a, b) => b[1] - a[1]);
        return n > 0 ? sorted.slice(0, n) : sorted;
    }

    function renderTopUsers(summary) {
        const byUser = groupSum(summary, (r) => r.username, (r) => r.totalWeightedConsumption);
        const top = topEntries(byUser, "filter-top-users");
        renderTopChart("chart-top-users", "chart-top-users-wrap", top.map(([k]) => k), top.map(([, v]) => v));
        renderTopTable("chart-top-users-tableview", "User", top);
    }

    function renderTopProjects(summary) {
        const filtered = summary.filter((r) => r.activeProjectName);
        const byProject = groupSum(filtered, (r) => r.activeProjectName, (r) => r.totalWeightedConsumption);
        const top = topEntries(byProject, "filter-top-projects");
        renderTopChart("chart-top-projects", "chart-top-projects-wrap", top.map(([k]) => k), top.map(([, v]) => v));
        renderTopTable("chart-top-projects-tableview", "Project", top);
    }

    async function init() {
        try {
            const data = await TokenTrackerApi.getUsageData();
            if (!data) return;

            renderKpis(data.rawUsage, data.weightedUsage);
            renderDailyTrend(data.weightedUsage);
            renderTopUsers(data.summary);
            renderTopProjects(data.summary);
            renderAnomalies(data.weightedUsage);

            initViewToggle("top-users", "chart-top-users");
            initViewToggle("top-projects", "chart-top-projects");

            document.getElementById("filter-top-users")?.addEventListener("change", () => renderTopUsers(data.summary));
            document.getElementById("filter-top-projects")?.addEventListener("change", () => renderTopProjects(data.summary));

            let resizeTimer = null;
            window.addEventListener("resize", () => {
                clearTimeout(resizeTimer);
                resizeTimer = setTimeout(() => {
                    renderDailyTrend(data.weightedUsage);
                    renderTopUsers(data.summary);
                    renderTopProjects(data.summary);
                }, 200);
            });
        } catch (err) {
            console.error(err);
        }
    }

    // Picks one 5-hour session (the same SessionLabel bucket the Sessions grid
    // groups by) and shows what share of ITS tokens each actual Windows
    // username contributed - e.g. one Claude account's session where several
    // teammates' commands landed, so it's obvious who used how much. Shared
    // between the Dashboard and Sessions pages - both just need the matching
    // #session-picker/#chart-session-breakdown/#session-breakdown-empty/
    // #session-breakdown-card markup and to call this once.
    async function initSessionBreakdown() {
        const card = document.getElementById("session-breakdown-card");
        const picker = document.getElementById("session-picker");
        const canvas = document.getElementById("chart-session-breakdown");
        const emptyMsg = document.getElementById("session-breakdown-empty");
        if (!card || !picker || !canvas) {
            return;
        }

        const data = await TokenTrackerApi.getUsageData();
        if (!data) return;

        const ioTokens = (r) => (r.inputTokens || 0) + (r.outputTokens || 0);

        const bySession = new Map();
        (data.sessions || []).forEach((row) => {
            const key = row.sessionLabel;
            if (!bySession.has(key)) bySession.set(key, []);
            bySession.get(key).push(row);
        });

        // Most recent session first (not busiest-first) - the currently-open/
        // just-ended session is what "current" usage means, and it should be
        // the default pick even if an older session moved more tokens overall.
        const orderedSessions = Array.from(bySession.entries())
            .map(([key, rows]) => ({ key, rows, total: rows.reduce((sum, r) => sum + ioTokens(r), 0) }))
            .sort((a, b) => new Date(b.rows[0].sessionStart) - new Date(a.rows[0].sessionStart));

        if (!orderedSessions.length) {
            card.style.display = "none";
            return;
        }

        picker.innerHTML = "";
        orderedSessions.forEach(({ key, total }) => {
            const opt = document.createElement("option");
            opt.value = key;
            opt.textContent = `${key} — ${TokenTrackerApi.formatCompact(total)} tokens`;
            picker.appendChild(opt);
        });

        function render() {
            const rows = bySession.get(picker.value) || [];
            const byUser = new Map();
            rows.forEach((row) => {
                byUser.set(row.username, (byUser.get(row.username) || 0) + ioTokens(row));
            });

            const entries = Array.from(byUser.entries())
                .filter(([, tokens]) => tokens > 0)
                .sort((a, b) => b[1] - a[1]);
            const grandTotal = entries.reduce((sum, [, tokens]) => sum + tokens, 0);

            if (!entries.length) {
                if (chartInstances["chart-session-breakdown"]) {
                    chartInstances["chart-session-breakdown"].destroy();
                    delete chartInstances["chart-session-breakdown"];
                }
                canvas.hidden = true;
                emptyMsg.style.display = "block";
                return;
            }
            canvas.hidden = false;
            emptyMsg.style.display = "none";

            const colors = palette();
            makeChart("chart-session-breakdown", {
                type: "doughnut",
                data: {
                    labels: entries.map(([username]) => username),
                    datasets: [{
                        data: entries.map(([, tokens]) => tokens),
                        backgroundColor: entries.map((_, i) => colors[i % colors.length])
                    }]
                },
                options: {
                    responsive: true,
                    maintainAspectRatio: false,
                    cutout: "55%",
                    plugins: {
                        legend: { position: "bottom" },
                        tooltip: {
                            callbacks: {
                                label: (ctx) => {
                                    const pct = grandTotal ? Math.round((ctx.raw / grandTotal) * 100) : 0;
                                    return `${ctx.label}: ${ctx.raw.toLocaleString("en-US")} tokens (${pct}%)`;
                                }
                            }
                        }
                    }
                }
            });
        }

        picker.addEventListener("change", render);
        picker.value = orderedSessions[0].key;
        render();
    }

    return { init, palette, initSessionBreakdown };
})();
