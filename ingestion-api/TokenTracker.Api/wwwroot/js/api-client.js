// Shared fetch helpers for the dashboard pages. The filter bar is a plain GET
// form, so by the time this runs, window.location.search already holds the
// exact current filter (DateFrom/DateTo/Username/ActiveProjectName/Source/
// Model/CommandType/MachineName) - every call here just forwards it verbatim.
const TokenTrackerApi = (() => {
    // Mirrors DashboardPageModelBase.InitializeFilterAsync's server-side default
    // (yesterday through today) for the ONE thing that base class can't reach:
    // every data fetch here reads window.location.search directly rather than
    // the server-resolved Model.Filter, so a bare first visit (no DateFrom/
    // DateTo in the URL at all - fresh navigation, or the FilterBar's Reset
    // link) was fetching the entire unfiltered table instead of the last 24h.
    // Keyed on the params being ABSENT, not empty - a real "Apply Filters"
    // submit with the date inputs cleared still sends DateFrom=&DateTo=, and
    // that explicit "show everything" choice must stay untouched here.
    function toDateInputValue(date) {
        const yyyy = date.getFullYear();
        const mm = String(date.getMonth() + 1).padStart(2, "0");
        const dd = String(date.getDate()).padStart(2, "0");
        return `${yyyy}-${mm}-${dd}`;
    }

    function currentFilterQuery() {
        const params = new URLSearchParams(window.location.search || "");
        if (!params.has("DateFrom") && !params.has("DateTo")) {
            const today = new Date();
            const yesterday = new Date(today);
            yesterday.setDate(yesterday.getDate() - 1);
            params.set("DateFrom", toDateInputValue(yesterday));
            params.set("DateTo", toDateInputValue(today));
        }
        const query = params.toString();
        return query ? `?${query}` : "";
    }

    // Every dashboard page loads api-client.js + grid-page.js unconditionally
    // (see _DashboardLayout.cshtml) and several of them ALSO call
    // getUsageData() a second time on top of that (e.g. Index.cshtml's
    // TokenTrackerDashboard.init() and initSessionBreakdown() both fetch on
    // page load with the identical, blank query string) - each call pulls
    // the full unpaginated dataset (multiple MB once there's a few thousand
    // rows), so without this the same response comes down the wire 2-3x per
    // page load. Concurrent calls for the same URL share one in-flight
    // fetch/parse instead of each firing their own request.
    const inFlight = new Map();

    // queryOverride lets a caller bypass the page's own filter bar (see
    // live-session-tracker.js, which always wants every account's live
    // session regardless of whatever historical date range is selected)
    // instead of forwarding window.location.search verbatim.
    async function getUsageData(queryOverride) {
        const basePath = window.__basePath || "";
        const query = queryOverride === undefined ? currentFilterQuery() : queryOverride;
        const url = `${basePath}/dashboard/api/usage-data${query}`;

        if (inFlight.has(url)) {
            return inFlight.get(url);
        }

        const request = (async () => {
            const res = await fetch(url, { credentials: "same-origin" });
            if (res.status === 401) {
                window.location.href = `${basePath}/Account/Login`;
                return null;
            }
            if (!res.ok) {
                throw new Error(`Failed to load usage data (${res.status})`);
            }
            return res.json();
        })();

        inFlight.set(url, request);
        try {
            return await request;
        } finally {
            inFlight.delete(url);
        }
    }

    function exportUrl(basePath) {
        return `${basePath}${currentFilterQuery()}`;
    }

    // Compact form (1.2K / 3.4M) for the large headline figures (KPI cards,
    // grid group totals) - a raw "725,422,204" is hard to scan at a glance.
    // Below 1,000 this renders the same as the plain integer, so callers can
    // use it unconditionally instead of branching on magnitude themselves.
    const compactFormatter = new Intl.NumberFormat("en-US", { notation: "compact", maximumFractionDigits: 1 });
    function formatCompact(value) {
        return compactFormatter.format(Number(value) || 0);
    }

    return { currentFilterQuery, getUsageData, exportUrl, formatCompact };
})();
