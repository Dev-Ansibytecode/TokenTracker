// Live Session Usage Tracker (Dashboard) - lets a developer see, in a few
// seconds, which Claude accounts currently have an open 5-hour session and
// how full each one is, so they can pick another account with capacity to
// switch to instead of waiting out a rate limit.
//
// Deliberately reuses the server-computed session windows from the
// "sessions" dataset (dbo.vw_ClaudeTokenUsageSessions / SessionRow - the
// same recursive 5-hour chaining Sessions.cshtml/grid-page.js group by)
// instead of recomputing session boundaries here. There is no fixed
// token-cap column anywhere in the schema - the only "how full is this
// session" signal is FiveHourUtilizationPercent, Anthropic's own cached
// utilization value read verbatim off the account, so "capacity left" is
// expressed as 100 minus that percent rather than an invented token ceiling.
const TokenTrackerLiveTracker = (() => {
    const REFRESH_INTERVAL_MS = 30 * 1000;
    const YELLOW_AT = 50;
    const RED_AT = 80;
    // How many account cards show before the rest collapse behind "Show more" -
    // matches how many the grid's first row fits at the design's typical
    // dashboard width (see .live-tracker-grid's minmax(250px, 1fr) columns).
    const DEFAULT_VISIBLE_COUNT = 4;

    const TIER_LABEL = { green: "Low usage", yellow: "Moderate usage", red: "Near limit" };

    function tierFor(pct) {
        if (pct == null) return "unknown";
        if (pct >= RED_AT) return "red";
        if (pct >= YELLOW_AT) return "yellow";
        return "green";
    }

    function formatClock(date) {
        let hours = date.getHours();
        const minutes = String(date.getMinutes()).padStart(2, "0");
        const ampm = hours >= 12 ? "PM" : "AM";
        hours = hours % 12 || 12;
        return `${hours}:${minutes} ${ampm}`;
    }

    function formatWindow(startIso, endIso) {
        return `${formatClock(new Date(startIso))} – ${formatClock(new Date(endIso))}`;
    }

    function timeRemaining(endIso) {
        const ms = new Date(endIso).getTime() - Date.now();
        if (ms <= 0) return "ending now";
        const totalMinutes = Math.round(ms / 60000);
        const hours = Math.floor(totalMinutes / 60);
        const minutes = totalMinutes % 60;
        return hours > 0 ? `${hours}h ${minutes}m left` : `${minutes}m left`;
    }

    // Same idea as timeRemaining, but for the weekly window - matches the
    // real Account & Usage panel's "Resets in 4d" (days, not hours/minutes,
    // once there's more than a day left).
    function timeRemainingLong(endIso) {
        const ms = new Date(endIso).getTime() - Date.now();
        if (ms <= 0) return "ending now";
        const totalMinutes = Math.round(ms / 60000);
        const days = Math.floor(totalMinutes / (60 * 24));
        if (days > 0) {
            const hours = Math.floor((totalMinutes % (60 * 24)) / 60);
            return hours > 0 ? `${days}d ${hours}h left` : `${days}d left`;
        }
        return timeRemaining(endIso);
    }

    // dbo.vw_ClaudeTokenUsageSessions (the "sessions" dataset) deliberately
    // excludes any row with a NULL OrganizationUuid - a row with no resolved
    // Claude account identity genuinely can't be assigned to a real person's
    // 5-hour window (see migration 011's header). That's the right call for
    // formal reporting, but it means an account whose machine never resolved
    // ~/.claude/.credentials.json's OrganizationUuid silently never appears
    // here at all - not "excluded because inactive", just invisible. For a
    // live capacity-switching aid that's the wrong tradeoff, so this
    // approximates the same rolling-5-hour-window logic from weightedUsage
    // for exactly the accounts "sessions" is missing, using EmailAddress
    // alone as the identity (weaker than the SQL view's OrgUuid+Email pairing,
    // but the whole point here is including what that stricter rule drops).
    function buildFallbackWindows(rows) {
        const windows = [];
        let current = null;
        rows.slice()
            .sort((a, b) => new Date(a.createdAt) - new Date(b.createdAt))
            .forEach((row) => {
                const t = new Date(row.createdAt).getTime();
                if (!current || t >= new Date(current.sessionEnd).getTime()) {
                    current = { sessionStart: row.createdAt, sessionEnd: new Date(t + 5 * 60 * 60 * 1000).toISOString(), rows: [] };
                    windows.push(current);
                }
                current.rows.push(row);
            });
        return windows;
    }

    function withFallbackSessionRows(data) {
        const sessions = data.sessions || [];
        const sessionEmails = new Set(sessions.map((r) => r.emailAddress).filter(Boolean));
        const missingByEmail = new Map();
        (data.weightedUsage || []).forEach((row) => {
            if (!row.emailAddress || sessionEmails.has(row.emailAddress)) return;
            if (!missingByEmail.has(row.emailAddress)) missingByEmail.set(row.emailAddress, []);
            missingByEmail.get(row.emailAddress).push(row);
        });

        const fallbackRows = [];
        missingByEmail.forEach((rows) => {
            const windows = buildFallbackWindows(rows);
            const latest = windows[windows.length - 1];
            latest.rows.forEach((row) => fallbackRows.push({
                ...row,
                sessionStart: latest.sessionStart,
                sessionEnd: latest.sessionEnd,
                sessionSeq: windows.length
            }));
        });

        return sessions.concat(fallbackRows);
    }

    // Groups the session rows into their (emailAddress, sessionSeq) buckets,
    // keeps only each account's highest sessionSeq (its most recent session),
    // then drops any whose SessionEnd has already passed - an account only
    // counts as "live" while that window is still open, matching how the
    // rest of the app treats a session as current (see the fiveHourResetsAt
    // check below).
    function computeActiveSessions(data) {
        const now = Date.now();

        // The freshest known reading per account (see dbo.ClaudeAccountUtilization
        // / migration 016) - captured on every prompt via a UserPromptSubmit
        // heartbeat rather than only when a turn completes, so it can be well
        // ahead of anything embedded on a usage row (confirmed gap: 49% from
        // the latest usage row vs. 74% on the real Account & Usage panel, same
        // account, same moment). Every account this function considers has an
        // open session by construction (see the sessionEnd check below), which
        // is exactly the condition under which "current account state" is the
        // right thing to show - so this is preferred unconditionally here,
        // unlike grid-page.js's sessionUsagePercent, which must also handle
        // CLOSED historical sessions the heartbeat can't speak to.
        const heartbeatByEmail = new Map((data.accountUtilization || []).map((h) => [h.emailAddress, h]));

        const bySession = new Map();
        withFallbackSessionRows(data).forEach((row) => {
            const key = `${row.emailAddress}::${row.sessionSeq}`;
            if (!bySession.has(key)) bySession.set(key, []);
            bySession.get(key).push(row);
        });

        const latestByAccount = new Map();
        bySession.forEach((rows) => {
            const first = rows[0];
            const existing = latestByAccount.get(first.emailAddress);
            if (!existing || first.sessionSeq > existing[0].sessionSeq) {
                latestByAccount.set(first.emailAddress, rows);
            }
        });

        const active = [];
        latestByAccount.forEach((rows) => {
            const first = rows[0];

            // Latest-by-time reading, not the historical max - the percent is
            // Anthropic's own running counter for the CURRENT window, so the
            // most recent cached value is the right one to show, not
            // whichever value happened to be highest across the session.
            const sortedByTime = rows.slice().sort((a, b) => new Date(a.createdAt) - new Date(b.createdAt));
            const latestRow = sortedByTime[sortedByTime.length - 1];
            const latestWithPct = sortedByTime.slice().reverse().find((r) => r.fiveHourUtilizationPercent !== null && r.fiveHourUtilizationPercent !== undefined);
            const heartbeat = heartbeatByEmail.get(first.emailAddress);
            const pct = heartbeat
                ? heartbeat.fiveHourUtilizationPercent
                : (latestWithPct ? latestWithPct.fiveHourUtilizationPercent : null);

            // Anthropic's own reported reset time for the CURRENT window -
            // the ground truth "time left" the real Account & Usage panel
            // shows, not first.sessionEnd (this account's own computed
            // rolling-window anchor + 5h, approximated from whenever OUR
            // tracking first saw activity - which drifts from reality
            // whenever tracking wasn't running from the true start of the
            // window, e.g. right after a hook reinstall). When a real
            // resets-at value is available, both start and end are
            // re-derived from it together so the displayed window is one
            // consistent 5-hour span grounded in reality, not a real end
            // paired with an approximated start.
            //
            // Only trusted when it's still in the FUTURE. The cached
            // resets_at in ~/.claude.json only updates when Claude Code
            // itself refreshes its local cache - if that hasn't happened
            // since the account's last real window rolled over, the cached
            // value is a past timestamp that says nothing about the
            // CURRENT window. Treating a past resets_at as authoritative
            // was a real bug here: it made this account's whole card
            // disappear (sessionEnd <= now, below) even though a newer
            // window was clearly still open (visible on the Sessions grid),
            // just because the last cached reading happened to predate it.
            // A stale-but-past reading is worse than no reading at all, so
            // it's discarded in favor of the computed fallback instead.
            const rawResetsAt = (heartbeat && heartbeat.fiveHourResetsAt)
                || (latestWithPct && latestWithPct.fiveHourResetsAt)
                || null;
            const realResetsAt = rawResetsAt && new Date(rawResetsAt).getTime() > now ? rawResetsAt : null;
            const sessionEnd = realResetsAt || first.sessionEnd;
            const sessionStart = realResetsAt
                ? new Date(new Date(realResetsAt).getTime() - 5 * 60 * 60 * 1000).toISOString()
                : first.sessionStart;

            if (new Date(sessionEnd).getTime() <= now) return;

            // Weekly (7-day) reading - only ever available from the
            // heartbeat (see migration 017); ClaudeTokenUsage rows never
            // captured it, so there is no per-row fallback the way there is
            // for the five-hour percent above.
            const weeklyPct = heartbeat ? heartbeat.sevenDayUtilizationPercent : null;
            const weeklyResetsAt = heartbeat ? heartbeat.sevenDayResetsAt : null;

            const tokensUsed = rows.reduce((sum, r) => sum + (r.totalTokens || 0), 0);
            const usernameCounts = new Map();
            rows.forEach((r) => {
                if (!r.username) return;
                usernameCounts.set(r.username, (usernameCounts.get(r.username) || 0) + 1);
            });
            const otherUsernames = Array.from(usernameCounts.keys()).filter((u) => u !== latestRow.username);

            active.push({
                emailAddress: first.emailAddress,
                username: latestRow.username,
                otherUsernames,
                sessionStart,
                sessionEnd,
                tokensUsed,
                pct,
                remainingPct: pct == null ? null : Math.max(0, 100 - pct),
                weeklyPct,
                weeklyResetsAt
            });
        });

        return active;
    }

    function buildStat(label, value) {
        const stat = document.createElement("div");
        stat.className = "live-account-stat";
        const l = document.createElement("div");
        l.className = "live-account-stat-label";
        l.textContent = label;
        const v = document.createElement("div");
        v.className = "live-account-stat-value";
        v.textContent = value;
        stat.appendChild(l);
        stat.appendChild(v);
        return stat;
    }

    function buildCard(account, isRecommended) {
        const tier = tierFor(account.pct);
        const card = document.createElement("div");
        card.className = `live-account-card live-account-card--${tier}`;
        if (isRecommended) card.classList.add("live-account-card--recommended");

        const top = document.createElement("div");
        top.className = "live-account-card-top";

        const dot = document.createElement("span");
        dot.className = `live-status-dot live-status-dot--${tier}`;
        top.appendChild(dot);

        const email = document.createElement("div");
        email.className = "live-account-email";
        email.title = account.emailAddress;
        email.textContent = account.emailAddress;
        top.appendChild(email);

        if (isRecommended) {
            const badge = document.createElement("span");
            badge.className = "pill pill-success";
            badge.textContent = "Recommended";
            top.appendChild(badge);
        }
        card.appendChild(top);

        const meta = document.createElement("div");
        meta.className = "live-account-meta";
        meta.appendChild(document.createTextNode(account.username));
        if (account.otherUsernames.length > 0) {
            const more = document.createElement("span");
            more.className = "live-account-more";
            more.textContent = ` +${account.otherUsernames.length} more`;
            more.title = `Also on this account: ${account.otherUsernames.join(", ")}`;
            meta.appendChild(more);
        }
        meta.appendChild(document.createTextNode(` · ${formatWindow(account.sessionStart, account.sessionEnd)}`));
        card.appendChild(meta);

        const barRow = document.createElement("div");
        barRow.className = "live-account-bar-row";
        const bar = document.createElement("span");
        bar.className = "session-usage-bar";
        const fill = document.createElement("span");
        fill.className = `session-usage-bar-fill session-usage-bar-fill--${tier}`;
        bar.appendChild(fill);
        barRow.appendChild(bar);
        requestAnimationFrame(() => { fill.style.width = `${account.pct ?? 0}%`; });

        const pctLabel = document.createElement("span");
        pctLabel.className = "session-usage-bar-label";
        pctLabel.textContent = account.pct == null ? "No data yet" : `${account.pct}% · ${TIER_LABEL[tier]}`;
        barRow.appendChild(pctLabel);
        card.appendChild(barRow);

        const stats = document.createElement("div");
        stats.className = "live-account-stats";
        stats.appendChild(buildStat("Tokens used", account.tokensUsed.toLocaleString("en-US")));
        stats.appendChild(buildStat("Capacity left", account.remainingPct == null ? "—" : `${account.remainingPct}%`));
        stats.appendChild(buildStat("Session window", timeRemaining(account.sessionEnd)));
        card.appendChild(stats);

        return card;
    }

    function renderRecommendation(container, active, bestEmail) {
        if (!bestEmail) {
            container.style.display = "none";
            return;
        }
        const best = active.find((a) => a.emailAddress === bestEmail);
        container.style.display = "flex";
        container.innerHTML = "";
        const label = document.createElement("span");
        label.textContent = `Most available capacity: ${best.emailAddress} — ${best.remainingPct}% left on its current session`;
        container.appendChild(label);
    }

    // Persists across refresh() calls (every REFRESH_INTERVAL_MS) so an
    // auto-refresh while the card is expanded doesn't silently re-collapse it
    // out from under whoever clicked "Show more".
    let expanded = false;

    function renderShowMoreButton(totalCount) {
        const btn = document.getElementById("live-tracker-show-more-btn");
        if (!btn) return;
        const hiddenCount = totalCount - DEFAULT_VISIBLE_COUNT;
        if (hiddenCount <= 0) {
            btn.style.display = "none";
            return;
        }
        btn.style.display = "inline-flex";
        btn.textContent = expanded ? "Show less" : `Show ${hiddenCount} more`;
    }

    function render(data) {
        const list = document.getElementById("live-tracker-list");
        const empty = document.getElementById("live-tracker-empty");
        const recommendation = document.getElementById("live-tracker-recommendation");
        const updatedLabel = document.getElementById("live-tracker-updated");
        if (!list || !empty) return;

        const active = computeActiveSessions(data)
            .sort((a, b) => (b.pct ?? -1) - (a.pct ?? -1));

        list.innerHTML = "";

        if (!active.length) {
            list.hidden = true;
            empty.style.display = "block";
            if (recommendation) recommendation.style.display = "none";
            renderShowMoreButton(0);
        } else {
            list.hidden = false;
            empty.style.display = "none";

            const withPct = active.filter((a) => a.pct != null);
            const bestEmail = withPct.length > 1
                ? withPct.slice().sort((a, b) => a.pct - b.pct)[0].emailAddress
                : null;

            if (recommendation) renderRecommendation(recommendation, active, bestEmail);

            active.forEach((account, index) => {
                const card = buildCard(account, account.emailAddress === bestEmail);
                if (!expanded && index >= DEFAULT_VISIBLE_COUNT) {
                    card.style.display = "none";
                }
                list.appendChild(card);
            });

            renderShowMoreButton(active.length);
        }

        if (updatedLabel) updatedLabel.textContent = `Last updated: ${formatClock(new Date())}`;
    }

    let timerId = null;
    let lastData = null;

    async function refresh() {
        try {
            // Deliberately ignores the dashboard's own DateFrom/DateTo/Username/
            // etc. filter bar - this widget's whole point is "which accounts
            // have a session open right now", so it always shows every
            // account's live session rather than being narrowed to whatever
            // historical range someone picked for the KPI cards/reports.
            const data = await TokenTrackerApi.getUsageData("");
            if (!data) return;
            lastData = data;
            render(data);
        } catch (err) {
            console.error(err);
        }
    }

    function init() {
        const card = document.getElementById("live-tracker-card");
        if (!card) return;

        document.getElementById("live-tracker-refresh-btn")?.addEventListener("click", () => refresh());
        document.getElementById("live-tracker-show-more-btn")?.addEventListener("click", () => {
            expanded = !expanded;
            if (lastData) render(lastData);
        });

        refresh();
        if (timerId) clearInterval(timerId);
        timerId = setInterval(refresh, REFRESH_INTERVAL_MS);
    }

    return { init };
})();
