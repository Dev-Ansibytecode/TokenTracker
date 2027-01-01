// Pagination and grouping both run client-side over the full filtered dataset already fetched
// once. Grouping/collapsing always runs first, over each group's FULL row set -
// never a partial page slice, or a collapsed per-user sum could add up only
// whatever fraction of that user's rows happened to land on one page. Paging
// then slices the resulting flattened (post-collapse) display rows, so "N
// rows per page" and the "total rows" count both describe what's actually
// rendered; a group can still visibly split across pages when it's bigger
// than one page, its header simply repeats at the top of the continuation.
const TokenTrackerGrid = (() => {
    const PAGE_SIZES = [25, 50, 100, 200, 500];

    function toCamel(tag) {
        if (!tag) return "";
        return tag.charAt(0).toLowerCase() + tag.slice(1);
    }

    function prettifyKey(key) {
        const spaced = key.replace(/([A-Z])/g, " $1");
        return (spaced.charAt(0).toUpperCase() + spaced.slice(1)).trim();
    }

    // Every timestamp column the API returns (ISO 8601, e.g.
    // "2026-09-09T16:26:30.68") - reformatted "DD MMM YYYY, h:mm AM/PM"
    // site-wide instead of the raw 24-hour ISO string. SessionLabel is
    // pre-formatted server-side (see SessionRow.SessionLabel) since it's
    // baked into the group key text, not a plain timestamp value.
    const DATETIME_COLUMNS = new Set(["createdAt", "sessionStart", "sessionEnd", "fiveHourResetsAt"]);

    const MONTH_NAMES = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

    function formatDateTime(iso) {
        const d = new Date(iso);
        if (Number.isNaN(d.getTime())) return String(iso);
        const dd = String(d.getDate()).padStart(2, "0");
        let hours = d.getHours();
        const minutes = String(d.getMinutes()).padStart(2, "0");
        const ampm = hours >= 12 ? "PM" : "AM";
        hours = hours % 12 || 12;
        return `${dd} ${MONTH_NAMES[d.getMonth()]} ${d.getFullYear()}, ${hours}:${minutes} ${ampm}`;
    }

    // DateOnly columns/keys are plain "yyyy-MM-dd" strings (see UsageRow.DateOnly),
    // not full ISO timestamps - parsed by splitting rather than `new Date(...)` so a
    // browser timezone behind UTC can't roll the day back by one.
    function formatDateOnly(value) {
        const parts = String(value).split("-");
        if (parts.length !== 3) return String(value);
        const [year, month, day] = parts;
        const monthName = MONTH_NAMES[Number(month) - 1];
        if (!monthName) return String(value);
        return `${day} ${monthName} ${year}`;
    }

    function formatCell(value, column) {
        if (value === null || value === undefined || value === "") return "";
        if (DATETIME_COLUMNS.has(column)) return formatDateTime(value);
        if (column === "dateOnly") return formatDateOnly(value);
        if (typeof value === "number") return value.toLocaleString("en-US", { maximumFractionDigits: 2 });
        return String(value);
    }

    function formatTimeOnly(iso) {
        const d = new Date(iso);
        if (Number.isNaN(d.getTime())) return "";
        let hours = d.getHours();
        const minutes = String(d.getMinutes()).padStart(2, "0");
        const ampm = hours >= 12 ? "PM" : "AM";
        hours = hours % 12 || 12;
        return `${hours}:${minutes} ${ampm}`;
    }

    // A session group otherwise lists one row per raw request, so the same
    // person shows up a dozen times with small individual counts. When a page
    // opts in (config.collapseGroupByUsername, only applied to the SessionLabel
    // grouping - see Sessions.cshtml), this instead produces one row per
    // distinct username with every token counter summed and a Timing column
    // spanning their earliest-to-latest request in the session, in 12-hour form.
    function collapseByUsername(rows) {
        const byUser = new Map();
        rows.forEach((row) => {
            const key = row.username;
            if (!byUser.has(key)) {
                byUser.set(key, {
                    username: key,
                    models: new Set(),
                    inputTokens: 0,
                    outputTokens: 0,
                    cacheCreationInputTokens: 0,
                    cacheReadInputTokens: 0,
                    weightedConsumption: 0,
                    minTime: row.createdAt,
                    maxTime: row.createdAt
                });
            }
            const acc = byUser.get(key);
            if (row.model) acc.models.add(row.model);
            acc.inputTokens += row.inputTokens || 0;
            acc.outputTokens += row.outputTokens || 0;
            acc.cacheCreationInputTokens += row.cacheCreationInputTokens || 0;
            acc.cacheReadInputTokens += row.cacheReadInputTokens || 0;
            acc.weightedConsumption += Number(row.weightedConsumption) || 0;
            if (new Date(row.createdAt) < new Date(acc.minTime)) acc.minTime = row.createdAt;
            if (new Date(row.createdAt) > new Date(acc.maxTime)) acc.maxTime = row.createdAt;
        });

        return Array.from(byUser.values())
            .map((acc) => {
                // Compare the DISPLAYED (minute-resolution) labels, not the raw
                // timestamps - two requests seconds apart in the same minute
                // have different ISO strings but should read as one time, not
                // a pointless "7:43 PM - 7:43 PM" range.
                const startLabel = formatTimeOnly(acc.minTime);
                const endLabel = formatTimeOnly(acc.maxTime);
                return {
                    username: acc.username,
                    model: Array.from(acc.models).join(", "),
                    inputTokens: acc.inputTokens,
                    outputTokens: acc.outputTokens,
                    cacheCreationInputTokens: acc.cacheCreationInputTokens,
                    cacheReadInputTokens: acc.cacheReadInputTokens,
                    weightedConsumption: acc.weightedConsumption,
                    timing: startLabel === endLabel ? startLabel : `${startLabel} – ${endLabel}`
                };
            })
            .sort((a, b) => (b.inputTokens + b.outputTokens) - (a.inputTokens + a.outputTokens));
    }

    // A column is numeric (and right-aligned) when its first non-empty value
    // across the current row set is a number - scanning past nulls matters
    // here since some numeric columns (e.g. FiveHourUtilizationPercent) are
    // null until a row happens to have a cached value.
    function isNumericColumn(getValue, rows) {
        for (const row of rows) {
            const value = getValue(row);
            if (value === null || value === undefined || value === "") continue;
            return typeof value === "number";
        }
        return false;
    }

    // Explicit { key, label, compute? } list (see Sessions.cshtml) wins when a
    // page needs a trimmed/reordered/virtual-column view; otherwise every field
    // the API returned becomes a column, in server declaration order - unchanged
    // behavior for Raw Usage/Weighted/Summary.
    function resolveColumns(config, rows) {
        if (config.columns) {
            return config.columns.map((c) => {
                const getValue = c.compute || ((row) => row[c.key]);
                return {
                    key: c.key,
                    label: c.label,
                    getValue,
                    numeric: isNumericColumn(getValue, rows)
                };
            });
        }
        return Object.keys(rows[0]).map((key) => {
            const getValue = (row) => row[key];
            return {
                key,
                label: prettifyKey(key),
                getValue,
                numeric: isNumericColumn(getValue, rows)
            };
        });
    }

    // Total tokens moved by a group, so the busiest session/user/project in the
    // page is immediately visible instead of requiring a manual row-by-row scan.
    // A page can override what "total" means (see Sessions.cshtml's input+output-
    // only definition) via config.groupTotal; otherwise it's the raw combined
    // TotalTokens column.
    function sumTokens(rows, groupTotal) {
        return rows.reduce((sum, row) => sum + (Number(groupTotal(row)) || 0), 0);
    }

    async function init(config) {
        const groupSelect = document.getElementById("grid-group-select");
        const pageSizeSelect = document.getElementById("grid-page-size-select");
        const headerRow = document.getElementById("grid-header-row");
        const body = document.getElementById("grid-body");
        const summaryLabel = document.getElementById("grid-summary-label");
        const ofPagesLabel = document.getElementById("grid-of-pages-label");
        const pageBox = document.getElementById("grid-page-box");
        const firstBtn = document.getElementById("grid-first-btn");
        const prevBtn = document.getElementById("grid-prev-btn");
        const nextBtn = document.getElementById("grid-next-btn");
        const lastBtn = document.getElementById("grid-last-btn");
        const exportLink = document.getElementById("grid-export-link");

        if (exportLink) {
            exportLink.href = TokenTrackerApi.exportUrl(config.exportBasePath);
        }

        if (groupSelect) {
            groupSelect.innerHTML = "";
            config.groupOptions.forEach((opt) => {
                const el = document.createElement("option");
                el.value = opt.tag;
                el.textContent = opt.label;
                if (opt.tag === config.defaultGroupTag) el.selected = true;
                groupSelect.appendChild(el);
            });
        }

        if (pageSizeSelect) {
            pageSizeSelect.innerHTML = "";
            PAGE_SIZES.forEach((size) => {
                const el = document.createElement("option");
                el.value = String(size);
                el.textContent = `${size} rows`;
                if (size === 100) el.selected = true;
                pageSizeSelect.appendChild(el);
            });
        }

        let allRows = [];
        let page = 1;
        let pageSize = 100;
        let groupTag = config.defaultGroupTag || "";
        let rowFilter = null;
        const groupTotal = config.groupTotal || ((row) => Number(row.totalTokens) || 0);
        const visibleRows = () => (rowFilter ? allRows.filter(rowFilter) : allRows);

        function updatePagerButtons(currentPage, totalPages) {
            firstBtn.disabled = currentPage <= 1;
            prevBtn.disabled = currentPage <= 1;
            nextBtn.disabled = currentPage >= totalPages;
            lastBtn.disabled = currentPage >= totalPages;
        }

        function appendRow(row, columns) {
            const tr = document.createElement("tr");
            columns.forEach((col) => {
                const td = document.createElement("td");
                td.textContent = formatCell(col.getValue(row), col.key);
                if (col.numeric) td.classList.add("text-right");
                tr.appendChild(td);
            });
            body.appendChild(tr);
        }

        function render() {
            const rows = visibleRows();
            const camelGroupKey = toCamel(groupTag);

            headerRow.innerHTML = "";
            body.innerHTML = "";

            if (rows.length === 0) {
                summaryLabel.textContent = allRows.length ? "No rows match this filter" : "No rows";
                ofPagesLabel.textContent = "of 1";
                pageBox.value = "1";
                updatePagerButtons(1, 1);
                return;
            }

            const columns = resolveColumns(config, rows);
            columns.forEach((col) => {
                const th = document.createElement("th");
                th.textContent = col.label;
                if (col.numeric) th.classList.add("text-right");
                headerRow.appendChild(th);
            });

            if (camelGroupKey) {
                // Group over the FULL filtered set first (never a page slice -
                // see the top-of-file note), then collapse each group's rows
                // once, so a group's true row count/token total/session % and
                // any per-user collapsed sums are always complete, never a
                // partial sum of whatever fraction of that group landed on one
                // page. Pagination below then slices the flattened, already-
                // collapsed display rows.
                const fullGroups = new Map();
                rows.forEach((row) => {
                    const key = row[camelGroupKey] ?? "";
                    if (!fullGroups.has(key)) fullGroups.set(key, []);
                    fullGroups.get(key).push(row);
                });

                const isSessionGroup = camelGroupKey === "sessionLabel";
                const isDateGroup = camelGroupKey === "dateOnly";

                // Sessions default to most-recent-first (the currently-running/
                // just-ended session at top), matching the chart's picker above.
                // Date groups also read newest-first (key is the yyyy-MM-dd
                // string, so a plain string compare sorts chronologically).
                // Every other grouping (user/project/model/...) has no natural
                // chronology, so those keep highest-token-consumer-first instead.
                const orderedGroups = Array.from(fullGroups.entries())
                    .map(([key, fullRows]) => {
                        const displayRows = config.collapseGroupByUsername && isSessionGroup
                            ? collapseByUsername(fullRows)
                            : fullRows;
                        return { key, fullRows, displayRows, total: sumTokens(fullRows, groupTotal) };
                    })
                    .sort((a, b) => {
                        if (isSessionGroup) return new Date(b.fullRows[0].sessionStart) - new Date(a.fullRows[0].sessionStart);
                        if (isDateGroup) return b.key.localeCompare(a.key);
                        return b.total - a.total;
                    });

                const totalDisplayRows = orderedGroups.reduce((sum, g) => sum + g.displayRows.length, 0);
                const totalPages = Math.max(1, Math.ceil(totalDisplayRows / pageSize));
                if (page > totalPages) page = totalPages;
                if (page < 1) page = 1;

                const start = (page - 1) * pageSize;
                const end = start + pageSize;

                let cursor = 0;
                orderedGroups.forEach(({ key, fullRows, displayRows, total }) => {
                    const groupStart = cursor;
                    const groupEnd = cursor + displayRows.length;
                    cursor = groupEnd;
                    if (groupEnd <= start || groupStart >= end) return;
                    const rowsToRender = displayRows.slice(Math.max(0, start - groupStart), Math.min(displayRows.length, end - groupStart));
                    if (rowsToRender.length === 0) return;

                    const groupTr = document.createElement("tr");
                    groupTr.className = "group-header";
                    const td = document.createElement("td");
                    td.colSpan = columns.length;
                    const groupLabel = key === "" ? "(none)" : (isDateGroup ? formatDateOnly(key) : key);
                    td.innerHTML = `${groupLabel}`
                        + `<span class="group-count" title="${total.toLocaleString("en-US")} tokens">`
                        + `${fullRows.length} row(s) · ${TokenTrackerApi.formatCompact(total)} tokens</span>`;

                    groupTr.appendChild(td);

                    // Clicking a session's heading jumps the breakdown chart
                    // above (if present on this page) to that exact session,
                    // instead of making someone hunt for it in the dropdown.
                    // The picker's <option>s load via a separate, independent
                    // fetch (initSessionBreakdown) - re-checked here at click
                    // time rather than render time, since by the time anyone
                    // actually clicks that load has long since finished.
                    if (isSessionGroup) {
                        groupTr.classList.add("group-header--clickable");
                        groupTr.addEventListener("click", () => {
                            const sessionPicker = document.getElementById("session-picker");
                            if (!sessionPicker || !Array.from(sessionPicker.options).some((o) => o.value === key)) {
                                return;
                            }
                            sessionPicker.value = key;
                            sessionPicker.dispatchEvent(new Event("change"));
                            document.getElementById("session-breakdown-card")?.scrollIntoView({ behavior: "smooth", block: "start" });
                        });
                    }

                    body.appendChild(groupTr);

                    rowsToRender.forEach((row) => appendRow(row, columns));
                });

                summaryLabel.textContent = `${totalDisplayRows} row(s) total`;
                ofPagesLabel.textContent = `of ${totalPages}`;
                pageBox.value = String(page);
                updatePagerButtons(page, totalPages);
            } else {
                const totalPages = Math.max(1, Math.ceil(rows.length / pageSize));
                if (page > totalPages) page = totalPages;
                if (page < 1) page = 1;

                const start = (page - 1) * pageSize;
                const pageRows = rows.slice(start, start + pageSize);
                pageRows.forEach((row) => appendRow(row, columns));

                summaryLabel.textContent = `${rows.length} row(s) total`;
                ofPagesLabel.textContent = `of ${totalPages}`;
                pageBox.value = String(page);
                updatePagerButtons(page, totalPages);
            }
        }

        groupSelect?.addEventListener("change", () => {
            groupTag = groupSelect.value;
            page = 1;
            render();
        });
        pageSizeSelect?.addEventListener("change", () => {
            pageSize = Number(pageSizeSelect.value);
            page = 1;
            render();
        });
        firstBtn?.addEventListener("click", () => { page = 1; render(); });
        prevBtn?.addEventListener("click", () => { page = Math.max(1, page - 1); render(); });
        nextBtn?.addEventListener("click", () => { page += 1; render(); });
        lastBtn?.addEventListener("click", () => { page = Number.MAX_SAFE_INTEGER; render(); });
        pageBox?.addEventListener("keydown", (e) => {
            if (e.key === "Enter") {
                const parsed = parseInt(pageBox.value, 10);
                if (!Number.isNaN(parsed)) {
                    page = parsed;
                    render();
                }
                pageBox.blur();
            }
        });

        try {
            const data = await TokenTrackerApi.getUsageData();
            if (!data) return;
            allRows = data[config.datasetKey] || [];
            render();
        } catch (err) {
            summaryLabel.textContent = "Load failed.";
            console.error(err);
        }

        // Lets a page (see Sessions.cshtml's own email/date filter) narrow the
        // grid without a full reload - predicate runs over the raw fetched
        // rows, before pagination/grouping. getRows() hands back that same
        // raw set so the page can build its own filter UI (e.g. populate an
        // email dropdown) without a second fetch.
        return {
            setRowFilter(predicate) {
                rowFilter = predicate || null;
                page = 1;
                render();
            },
            getRows: () => allRows
        };
    }

    return { init };
})();
