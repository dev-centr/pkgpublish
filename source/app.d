/**
 * DevCentr PkgPublish — Guided package publication dashboard (GUI + `--json` CLI),
 * WinGet PR overflow queue, reusable GitHub PR quota monitor daemon, Antigravity
 * auto-trigger, and non-intrusive `.ics` / Google Calendar sync.
 */
module app;

import agy_trigger;
import app_essentials : AppEssentials, BuildInfo;
import calendar_sync;
import cli : runCliIfRequested;
import core.thread : Thread;
import daemon;
import dew;
import dew.backend.software : SoftwareBackend;
import dew.inspect : auditLayout, LayoutIssueKind;
import dui;
import dui.display.text : Label;
import dui.icons_lucide;
import dui.theme : ButtonVariant, LabelStyle, systemPrefersDark, ThemeMode;
import dui.updates_diagnostics;
import dui.whats_new : WhatsNewActions, WhatsNewCards, WhatsNewHighlight, WhatsNewRelease;
import dui.cli_launch : CliLaunchSpec;
import dui.window.cli_launch_window : cliLaunchNoticeFlag, runCliWithLaunchWindow, runServiceWithLaunchWindow;
import dui.window.file_dialog : FileDialogFilter, saveFileDialog;
import dui.window.whats_new_window : showWhatsNewWindow;
import github_interface;
import model;
import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, mkdirRecurse;
import std.format : format;
import std.path : buildPath;
import std.process : Config, spawnProcess;
import std.stdio : writeln;
import winget_queue;

version (Windows)
    import win32_host : renderOffscreenPng, Win32AppHost;

private enum AppView : ubyte
{
    wingetQueue,
    matrix,
    updates,
    whatsNew,
}

private void openUrl(string url) @trusted
{
    if (!url.length)
        return;
    version (Windows)
    {
        try
            spawnProcess(["cmd", "/c", "start", "", url], null, Config.suppressConsole | Config.detached);
        catch (Exception)
        {
        }
    }
    else
    {
        try
            spawnProcess(["xdg-open", url], null, Config.detached);
        catch (Exception)
        {
        }
    }
}

private WhatsNewRelease[] pkgPublishChangelogReleases() @safe
{
    WhatsNewRelease rel;
    rel.version_ = pkgPublishVersion;
    rel.summary = "WinGet PR overflow queue, GitHub PR quota monitor daemon, Antigravity auto-trigger, calendar sync, and DevHome notifications.";
    rel.fullNotesHost = "GitHub";
    rel.fullNotesUrl = "https://github.com/dev-centr/pkgpublish/releases";
    rel.items = [
        WhatsNewHighlight("layout", "Content edge against the window frame",
            "A thin line now separates the darker content pane from the title bar and window edges, matching the divider beside the left panel.",
            "", ""),
        WhatsNewHighlight("layout", "What's new cards stop stretching",
            "On a wide window the What's new cards keep a readable column and sit in the center. A narrow window still fills the available width.",
            "", ""),
        WhatsNewHighlight("layers", "Parent dims under What's new",
            "The main window darkens while What's new is focused, so the popup stands out.",
            "", ""),
        WhatsNewHighlight("square", "Notice accent stays inside the card",
            "The left bar on the WinGet queue notice follows the rounded card corner instead of sticking out past the edge.",
            "", ""),
        WhatsNewHighlight("sparkles", "Hand cursor on sidebar rows",
            "Hovering WinGet Queue, Package Matrix, organizations, and Updates & Diagnostics now shows the hand cursor, matching the other DevCentr apps.",
            "", ""),
        WhatsNewHighlight("git-pull-request", "WinGet PR overflow queue & GitHub monitor",
            "Catalogs blocked microsoft/winget-pkgs submissions, probes live open PR counts, and starts DevCentr's reusable GitHub interface.",
            "", ""),
        WhatsNewHighlight("zap", "Antigravity auto-trigger & background daemon",
            "Monitors slot capacity in the background and launches a new Antigravity (agy) prompt when a submission slot frees up.",
            "", ""),
        WhatsNewHighlight("calendar", "Non-intrusive calendar sync & DevHome alerts",
            "Exports transparent RFC 5545 .ics feeds, Google Calendar quick-add links, and live DevHome main-UI notification banners.",
            "", ""),
    ];
    return [rel];
}

final class PkgPublishApp
{
    DuiApp dui;
    AppEntry[] entries;
    WingetQueueStore queueStore;
    bool daemonRunning;
    uint daemonPid;
    bool busyProbing;
    string selectedOrg = "all";
    size_t selectedIdx = 0;
    AppView activeView = AppView.wingetQueue;
    string statusBanner;
    string statePath;
    AppEssentials essentials;
    State!bool autoCheckUpdates;
    State!bool verboseLogging;
    bool updatesBusy;
    void* hostHwnd;
    version (Windows)
        Win32AppHost hostRef;

    this(string statePath = "", bool loadFromDisk = true) @trusted
    {
        this.statePath = statePath;
        this.autoCheckUpdates = State!bool(true);
        this.verboseLogging = State!bool(false);
        this.entries = loadFromDisk ? loadState(statePath) : seedCatalog();
        if (loadFromDisk)
        {
            this.queueStore = loadQueueStore();
            refreshDaemonState();
            initEssentials();
        }
    }

    private void initEssentials() @trusted
    {
        BuildInfo bi;
        bi.appId = "pkgpublish";
        bi.appName = "DevCentr PkgPublish";
        bi.appVersion = pkgPublishVersion;
        bi.buildId = pkgPublishVersion;
        bi.toolkit = "D + DUI/Dew (Win32)";
        bi.repoSlug = "dev-centr/pkgpublish";
        bi.wingetId = "DevCentr.PkgPublish";
        bi.homepageUrl = "https://github.com/dev-centr/pkgpublish";
        bi.issuesUrl = "https://github.com/dev-centr/pkgpublish/issues";
        bi.logsDir = defaultLogsDir();
        bi.configDir = pkgPublishStateDir();
        bi.dataDir = pkgPublishStateDir();
        essentials = new AppEssentials(bi, false);
        essentials.daemonStatusProvider = () @trusted {
            uint pid = 0;
            return isDaemonRunning(pid) ? format("running (PID %u)", pid) : "stopped";
        };
    }

    void bindStates() @trusted
    {
        dui.bind(autoCheckUpdates);
        dui.bind(verboseLogging);
    }

    void refreshDaemonState() @trusted
    {
        uint pid = 0;
        daemonRunning = isDaemonRunning(pid);
        daemonPid = pid;
    }

    void reloadQueueFromDisk() @trusted
    {
        queueStore = loadQueueStore();
        refreshDaemonState();
    }

    private void persistMatrix() @trusted
    {
        saveState(entries, statePath);
    }

    private void persistQueue() @trusted
    {
        recomputeScheduleDates(queueStore);
        saveQueueStore(queueStore);
        refreshDaemonState();
        writeLiveStatusSnapshot(queueStore, daemonRunning, daemonPid, false);
        if (queueStore.config.calendarAutoExport)
            exportIcsFile(queueStore);
    }

    private void postUi(void delegate() @trusted fn) @trusted
    {
        version (Windows)
        {
            if (hostRef !is null)
            {
                hostRef.post(fn);
                return;
            }
        }
        fn();
    }

    private void runProbeAsync() @trusted
    {
        if (busyProbing)
            return;
        busyProbing = true;
        statusBanner = "Probing GitHub open PRs on " ~ queueStore.config.targetRepo ~ "…";
        dui.requestRebuild();
        const repo = queueStore.config.targetRepo;
        const author = queueStore.config.author;
        const maxC = queueStore.config.maxConcurrent;
        auto thr = new Thread(() @trusted {
            auto snap = probeOpenPullRequests(repo, author, maxC);
            postUi(() @trusted {
                busyProbing = false;
                queueStore.lastProbe = snap;
                persistQueue();
                statusBanner = snap.error.length
                    ? ("Probe failed: " ~ snap.error)
                    : format("Probed %s: %u/%u open, %u slot(s) free.", repo, snap.openCount, snap.maxConcurrent, snap.availableSlots);
                dui.requestRebuild();
            });
        });
        thr.isDaemon = true;
        thr.start();
    }

    private void runDiscoverAsync() @trusted
    {
        if (busyProbing)
            return;
        busyProbing = true;
        statusBanner = "Scanning fork branches, CODE_ROOT repos, and harness chats…";
        dui.requestRebuild();
        auto thr = new Thread(() @trusted {
            auto tmpStore = loadQueueStore();
            auto rep = discoverBlockedPackages(defaultCodeRoot(), tmpStore, true, true);
            saveQueueStore(tmpStore);
            exportIcsFile(tmpStore);
            uint dPid = 0;
            writeLiveStatusSnapshot(tmpStore, isDaemonRunning(dPid), dPid, false);
            postUi(() @trusted {
                busyProbing = false;
                queueStore = tmpStore;
                refreshDaemonState();
                statusBanner = format("Discovery complete: %d candidate(s), %d total queued.",
                    rep.candidates.length, queueStore.items.length);
                dui.requestRebuild();
            });
        });
        thr.isDaemon = true;
        thr.start();
    }

    private size_t countQueued() const @safe
    {
        size_t n = 0;
        foreach (ref it; queueStore.items)
            if (it.status == "queued" || it.status == "blocked")
                n++;
        return n;
    }

    private AppEntry[] filteredEntries() @safe
    {
        if (selectedOrg == "all")
            return entries;
        AppEntry[] list;
        foreach (ref e; entries)
            if (e.org == selectedOrg)
                list ~= e;
        return list;
    }

    private ClickHandler makeViewClick(AppView view) @trusted
    {
        return () @trusted {
            activeView = view;
            if (view == AppView.wingetQueue)
                reloadQueueFromDisk();
            dui.requestRebuild();
        };
    }

    private ClickHandler makeOrgClick(string org) @trusted
    {
        return () @trusted {
            activeView = AppView.matrix;
            selectedOrg = org;
            selectedIdx = 0;
            dui.requestRebuild();
        };
    }

    private Widget buildSidebar() @trusted
    {
        string[] orgs = ["all"];
        foreach (o; distinctOrgs(entries))
            orgs ~= o;

        const qCount = countQueued();
        Widget[] navKids = [
            HStack(
                Label("PkgPublish", LabelStyle.title3).flexGrow(1),
                Badge("v" ~ pkgPublishVersion, BadgeVariant.accent)
            ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center),
            Separator(),
            NavRow(lucideList(),
                qCount > 0 ? format("WinGet Queue (%d)", qCount) : "WinGet Queue",
                activeView == AppView.wingetQueue, makeViewClick(AppView.wingetQueue), "nav:queue"),
            NavRow(lucideLayoutGrid(), "Package Matrix",
                activeView == AppView.matrix, makeViewClick(AppView.matrix), "nav:matrix"),
            Separator(),
            Label("Organizations", LabelStyle.caption),
        ];
        foreach (o; orgs)
        {
            const orgCopy = o;
            const label = o == "all" ? "All orgs" : o;
            navKids ~= NavRow(lucideGlobe(), label,
                activeView == AppView.matrix && selectedOrg == o,
                makeOrgClick(orgCopy), "nav:org:" ~ orgCopy);
        }

        navKids ~= Spacer();
        navKids ~= Separator();
        navKids ~= NavRow(lucideRefreshCw(), "Updates & Diagnostics",
            activeView == AppView.updates, makeViewClick(AppView.updates), "nav:updates");
        navKids ~= StyledButton("What's new",
            ButtonVariant.plain,
            () @trusted { presentWhatsNewWindow(); }).width(Length.percent(100));
        navKids ~= StyledButton("Open UniConfig", ButtonVariant.bordered, () @trusted {
            openUrl("https://github.com/dev-centr/uniconfig");
        }).width(Length.percent(100));

        return hintSurface(
            ScrollView(
                VStack(navKids).spacing(5).padding(12).width(Length.percent(100)).alignItems(AlignItems.Stretch)
            ).width(248).height(Length.percent(100)),
            SurfaceRole.sidebar, false, 0
        );
    }

    private Widget buildWingetQueueView() @trusted
    {
        const q = queueStore.lastProbe;
        const bool hasSlot = (q.error.length == 0 && q.availableSlots > 0);
        const queuedCount = countQueued();

        string nextDate = "—";
        const(WingetQueueItem)* nextItem = null;
        foreach (ref it; queueStore.items)
        {
            if (it.status == "queued" || it.status == "blocked")
            {
                if (nextItem is null || it.priority < nextItem.priority)
                {
                    nextItem = &it;
                    nextDate = it.scheduledFor.length ? it.scheduledFor : "—";
                }
            }
        }

        Widget[] quotaBadges = [
            Badge(format("Open PRs: %u / %u", q.openCount, q.maxConcurrent),
                hasSlot ? BadgeVariant.secondary : BadgeVariant.destructive),
            Badge(hasSlot ? format("Slots Open: %u", q.availableSlots) : "At PR Limit",
                hasSlot ? BadgeVariant.accent : BadgeVariant.outline),
            Badge(daemonRunning ? format("Daemon: PID %u", daemonPid) : "Daemon: Stopped",
                daemonRunning ? BadgeVariant.accent : BadgeVariant.outline),
            Badge(queueStore.config.autoTriggerEnabled ? "Auto-Trigger: On" : "Auto-Trigger: Off",
                queueStore.config.autoTriggerEnabled ? BadgeVariant.secondary : BadgeVariant.outline),
        ];

        Widget[] controlBtns = [
            StyledButton(busyProbing ? "Probing…" : "Probe GitHub Now", ButtonVariant.accent, () @trusted {
                runProbeAsync();
            }),
            StyledButton("Discover Blocked", ButtonVariant.bordered, () @trusted {
                runDiscoverAsync();
            }),
            StyledButton(daemonRunning ? "Stop Daemon" : "Start Daemon", ButtonVariant.bordered, () @trusted {
                if (daemonRunning)
                {
                    stopDaemon();
                    statusBanner = "Stopped PkgPublish background daemon.";
                }
                else
                {
                    startDaemonDetached(queueStore.config.pollIntervalSeconds,
                        queueStore.config.maxConcurrent, queueStore.config.autoTriggerEnabled);
                    statusBanner = "Started PkgPublish background daemon.";
                }
                refreshDaemonState();
                dui.requestRebuild();
            }),
            StyledButton(queueStore.config.autoTriggerEnabled ? "Pause Auto-Trigger" : "Enable Auto-Trigger",
                ButtonVariant.secondary, () @trusted {
                    queueStore.config.autoTriggerEnabled = !queueStore.config.autoTriggerEnabled;
                    persistQueue();
                    statusBanner = queueStore.config.autoTriggerEnabled
                        ? "Auto-trigger enabled." : "Auto-trigger paused.";
                    dui.requestRebuild();
                }),
            StyledButton("Trigger Next in Antigravity", ButtonVariant.bordered, () @trusted {
                auto cand = pickNextTriggerCandidate(queueStore);
                if (cand is null)
                {
                    statusBanner = "No eligible slot right now (open PRs at limit or cooldown active).";
                    dui.requestRebuild();
                    return;
                }
                auto tr = triggerAntigravitySubmission(*cand, queueStore.config, false);
                queueStore.lastTrigger = tr;
                if (tr.ok)
                {
                    cand.status = "triggered";
                    cand.lastTriggeredAt = tr.triggeredAt;
                    cand.lastConversationId = tr.conversationId;
                    cand.notes = tr.message;
                }
                persistQueue();
                statusBanner = tr.message;
                dui.requestRebuild();
            }),
        ];

        Widget[] kids = [
            Label("WinGet PR Queue & GitHub Monitor", LabelStyle.title1),
            Label("Track overflowed microsoft/winget-pkgs submissions, probe open PR quota, and auto-trigger Antigravity when a slot opens.", LabelStyle.secondary).wrap(true).width(Length.percent(100)),
        ];
        if (statusBanner.length)
            kids ~= Badge(statusBanner, BadgeVariant.accent);

        Widget[] statusCardKids = [
            HStack(
                Label(q.targetRepo ~ " (" ~ q.author ~ ")", LabelStyle.headline).flexGrow(1),
                Badge(format("%d queued", queuedCount), queuedCount > 0 ? BadgeVariant.secondary : BadgeVariant.outline)
            ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
            ButtonWrap(quotaBadges, null, 0f, 6f),
            Label(q.probedAt.length ? ("Last probed: " ~ q.probedAt) : "Not probed yet — click Probe GitHub Now.",
                LabelStyle.caption).wrap(true).width(Length.percent(100)),
        ];
        if (q.error.length)
            statusCardKids ~= Label("Probe error: " ~ q.error, LabelStyle.caption).wrap(true).width(Length.percent(100));
        if (queueStore.lastTrigger.triggeredAt.length)
            statusCardKids ~= Label(format("Last trigger: %s (%s) · %s",
                queueStore.lastTrigger.wingetId, queueStore.lastTrigger.transport, queueStore.lastTrigger.triggeredAt),
                LabelStyle.caption).wrap(true).width(Length.percent(100));
        statusCardKids ~= ButtonWrap(controlBtns, null, 0f, 8f);

        kids ~= hintSurface(
            VStack(statusCardKids).spacing(8).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            hasSlot && queuedCount > 0 ? SurfaceRole.alertWarning : SurfaceRole.alertInfo, true, 10
        );

        // Non-intrusive calendar card
        Widget[] calBtns = [
            StyledButton("Refresh .ics Feed", ButtonVariant.bordered, () @trusted {
                const p = exportIcsFile(queueStore);
                statusBanner = "Exported calendar feed: " ~ p;
                dui.requestRebuild();
            }),
            StyledButton("Open System Calendar", ButtonVariant.bordered, () @trusted {
                const p = exportIcsFile(queueStore);
                openSystemCalendarFile(p);
                statusBanner = "Opened " ~ p;
                dui.requestRebuild();
            }),
        ];
        if (nextItem !is null)
        {
            const gUrl = googleCalendarTemplateUrl(*nextItem);
            calBtns ~= StyledButton("Add Next to Google Cal", ButtonVariant.secondary, () @trusted {
                openUrl(gUrl);
            });
        }
        kids ~= hintSurface(
            VStack(
                HStack(
                    Label("Calendar Sync (Non-Intrusive)", LabelStyle.headline).flexGrow(1),
                    Badge("TRANSPARENT / Free", BadgeVariant.outline)
                ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                Label("Feed: " ~ defaultCalendarPath() ~ " · Next projected slot: " ~ nextDate,
                    LabelStyle.caption).wrap(true).width(Length.percent(100)),
                ButtonWrap(calBtns, null, 0f, 8f)
            ).spacing(6).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            SurfaceRole.card, true, 10
        );

        // Queue items section
        kids ~= Label(format("Overflow Queue (%d)", queueStore.items.length), LabelStyle.title2);
        if (!queueStore.items.length)
        {
            kids ~= hintSurface(
                VStack(
                    Label("No queued packages yet.", LabelStyle.secondary),
                    Label("Click Discover Blocked to scan fork branches, local repos, and harness chats.", LabelStyle.caption).wrap(true).width(Length.percent(100))
                ).spacing(4).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                SurfaceRole.muted, true, 10
            );
        }
        else
        {
            foreach (ref it; queueStore.items)
            {
                const idCopy = it.id;
                const widCopy = it.wingetId;
                const verCopy = it.version_;
                const brCopy = it.forkBranch;
                const statusCopy = it.status;
                const itemSnapshot = it;
                const gUrl = googleCalendarTemplateUrl(itemSnapshot);
                const badgeVar = it.status == "submitted" ? BadgeVariant.accent
                    : (it.status == "triggered" ? BadgeVariant.secondary
                    : (it.status == "blocked" ? BadgeVariant.destructive : BadgeVariant.outline));

                Widget[] itemBtns = [
                    StyledButton("Trigger", ButtonVariant.accent, () @trusted {
                        auto tr = triggerAntigravitySubmission(itemSnapshot, queueStore.config, false);
                        queueStore.lastTrigger = tr;
                        if (tr.ok)
                            markQueueItem(queueStore, idCopy, "triggered", "", tr.message);
                        persistQueue();
                        statusBanner = widCopy ~ ": " ~ tr.message;
                        dui.requestRebuild();
                    }),
                    StyledButton("Google Cal", ButtonVariant.bordered, () @trusted {
                        openUrl(gUrl);
                    }),
                    StyledButton(statusCopy == "submitted" ? "Requeue" : "Mark Submitted", ButtonVariant.secondary, () @trusted {
                        const nextSt = statusCopy == "submitted" ? "queued" : "submitted";
                        markQueueItem(queueStore, idCopy, nextSt);
                        persistQueue();
                        statusBanner = format("Updated %s -> %s", widCopy, nextSt);
                        dui.requestRebuild();
                    }),
                    StyledButton(statusCopy == "skipped" ? "Restore" : "Skip", ButtonVariant.plain, () @trusted {
                        const nextSt = statusCopy == "skipped" ? "queued" : "skipped";
                        markQueueItem(queueStore, idCopy, nextSt);
                        persistQueue();
                        statusBanner = format("Updated %s -> %s", widCopy, nextSt);
                        dui.requestRebuild();
                    }),
                ];
                if (brCopy.length)
                {
                    const brUrl = "https://github.com/" ~ queueStore.config.author ~ "/winget-pkgs/tree/" ~ brCopy;
                    itemBtns ~= StyledButton("Branch", ButtonVariant.plain, () @trusted {
                        openUrl(brUrl);
                    });
                }

                Widget[] rowKids = [
                    HStack(
                        Label(format("%s v%s", widCopy, verCopy), LabelStyle.headline).flexGrow(1),
                        Badge(it.source, BadgeVariant.outline),
                        Badge(statusCopy, badgeVar)
                    ).spacing(6).width(Length.percent(100)).alignItems(AlignItems.Center),
                    Label(format("%s/%s · Priority %d · Projected %s",
                        it.org, it.repo, it.priority, it.scheduledFor.length ? it.scheduledFor : "—"),
                        LabelStyle.caption).wrap(true).width(Length.percent(100)),
                ];
                if (it.reason.length)
                    rowKids ~= Label(it.reason, LabelStyle.secondary).wrap(true).width(Length.percent(100));
                if (it.forkBranch.length)
                    rowKids ~= Label("Fork branch: " ~ it.forkBranch, LabelStyle.caption).wrap(true).width(Length.percent(100));
                rowKids ~= ButtonWrap(itemBtns, null, 0f, 6f);

                kids ~= hintSurface(
                    VStack(rowKids).spacing(5).padding(12).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                    it.status == "submitted" || it.status == "skipped" ? SurfaceRole.muted : SurfaceRole.card,
                    true, 10
                );
            }
        }

        // Open PRs section
        kids ~= Label(format("Open Pull Requests (%d)", q.openPrs.length), LabelStyle.title2);
        if (!q.openPrs.length)
        {
            kids ~= Label("No open PRs recorded from the last probe.", LabelStyle.caption);
        }
        else
        {
            foreach (ref pr; q.openPrs)
            {
                const prUrl = pr.url;
                const datePart = pr.createdAt.length >= 10 ? pr.createdAt[0 .. 10] : pr.createdAt;
                kids ~= hintSurface(
                    VStack(
                        HStack(
                            Label(format("#%d · %s", pr.number, pr.title), LabelStyle.headline).flexGrow(1).wrap(true),
                            Badge(pr.validationPassed ? "Validated" : "Pending CI",
                                pr.validationPassed ? BadgeVariant.accent : BadgeVariant.outline)
                        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                        HStack(
                            Label(format("Opened %s · branch %s", datePart, pr.headRefName), LabelStyle.caption).flexGrow(1).wrap(true),
                            StyledButton("Open PR", ButtonVariant.bordered, () @trusted {
                                openUrl(prUrl);
                            })
                        ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center)
                    ).spacing(4).padding(12).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                    SurfaceRole.card, true, 10
                );
            }
        }

        return ScrollView(
            VStack(kids).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    private Widget buildDecisionFlow(ref AppEntry entry) @trusted
    {
        Widget[] flowKids;
        const appIdCopy = entry.id;
        foreach (i, ref sd; publishSteps)
        {
            auto sp = sd.id in entry.steps;
            const st = sp !is null ? *sp : StepState("pending", "", "");
            const stepIdCopy = sd.id;
            const badgeText = st.state == "done" ? "Done" : (st.state == "blocked" ? "Blocked" : "Pending");
            const badgeVar = st.state == "done" ? BadgeVariant.accent
                : (st.state == "blocked" ? BadgeVariant.destructive : BadgeVariant.outline);

            string targetUrl = sd.actionUrl;
            if (sd.id == "release-tag")
                targetUrl = entry.homepage ~ "/releases";
            else if (sd.id == "homebrew-tap")
                targetUrl = "https://github.com/" ~ entry.tapRepo;
            else if (sd.id == "winget-pr" && entry.prUrl.length)
                targetUrl = entry.prUrl;

            Widget[] actBtns;
            if (targetUrl.length)
            {
                const u = targetUrl;
                actBtns ~= StyledButton(sd.actionLabel, ButtonVariant.bordered, () @trusted {
                    openUrl(u);
                });
            }
            actBtns ~= StyledButton(
                st.state == "done" ? "Reopen" : "Mark Done",
                st.state == "done" ? ButtonVariant.secondary : ButtonVariant.accent,
                () @trusted {
                    const nextState = st.state == "done" ? "pending" : "done";
                    setStepState(entries, appIdCopy, stepIdCopy, nextState, "Updated in PkgPublish GUI");
                    persistMatrix();
                    statusBanner = "Updated " ~ appIdCopy ~ " · " ~ stepIdCopy ~ " -> " ~ nextState;
                    dui.requestRebuild();
                }
            );
            actBtns ~= StyledButton("Blocked", ButtonVariant.plain, () @trusted {
                setStepState(entries, appIdCopy, stepIdCopy, "blocked", "Needs follow-up");
                persistMatrix();
                statusBanner = "Flagged " ~ appIdCopy ~ " · " ~ stepIdCopy ~ " as blocked";
                dui.requestRebuild();
            });

            Widget[] cardKids = [
                HStack(
                    Label(sd.title, LabelStyle.headline).flexGrow(1),
                    sd.humanRequired ? Badge("Human step", BadgeVariant.secondary) : Badge("Automated", BadgeVariant.outline),
                    Badge(badgeText, badgeVar)
                ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                Label(sd.description, LabelStyle.secondary).wrap(true).width(Length.percent(100)),
            ];
            if (st.note.length)
                cardKids ~= Label("Note: " ~ st.note, LabelStyle.caption).wrap(true).width(Length.percent(100));
            cardKids ~= ButtonWrap(actBtns, null, 0f, 8f);

            flowKids ~= hintSurface(
                VStack(cardKids).spacing(6).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                st.state == "done" ? SurfaceRole.muted : SurfaceRole.card, true, 10
            );
            if (i + 1 < publishSteps.length)
            {
                flowKids ~= HStack(
                    Label("↓", LabelStyle.caption)
                ).paddingXY(18, 0).alignItems(AlignItems.Center);
            }
        }
        return VStack(flowKids).spacing(4).width(Length.percent(100)).alignItems(AlignItems.Stretch);
    }

    private Widget buildMatrixView() @trusted
    {
        auto list = filteredEntries();
        if (selectedIdx >= list.length)
            selectedIdx = 0;

        Widget[] appButtons;
        foreach (i, ref e; list)
        {
            const idxCopy = i;
            size_t done = 0;
            foreach (ref sd; publishSteps)
                if (auto sp = sd.id in e.steps)
                    if (sp.state == "done")
                        done++;
            appButtons ~= StyledButton(
                format("%s v%s (%d/%d)", e.name, e.latestVersion, done, publishSteps.length),
                i == selectedIdx ? ButtonVariant.accent : ButtonVariant.bordered,
                () @trusted { selectedIdx = idxCopy; dui.requestRebuild(); }
            );
        }

        Widget[] kids = [
            Label("Package Publication Flow", LabelStyle.title1),
            Label("Flat HCI-Nerdz Decision Flow across WinGet (schema " ~ wingetSchemaVersion ~ ") and org Homebrew taps.", LabelStyle.secondary).wrap(true).width(Length.percent(100)),
            ButtonWrap(appButtons, null, 0f, 6f),
        ];
        if (statusBanner.length)
            kids ~= Badge(statusBanner, BadgeVariant.accent);
        if (list.length)
        {
            auto cur = list[selectedIdx];
            kids ~= hintSurface(
                VStack(
                    HStack(
                        Label(cur.org ~ "/" ~ cur.repo, LabelStyle.title2).flexGrow(1),
                        Badge(cur.wingetId, BadgeVariant.outline)
                    ).spacing(8).width(Length.percent(100)).alignItems(AlignItems.Center),
                    Label(cur.description, LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                    ButtonWrap([
                        StyledButton("Repo", ButtonVariant.bordered, () @trusted { openUrl(cur.homepage); }),
                        StyledButton("Tap: " ~ cur.tapRepo, ButtonVariant.bordered, () @trusted { openUrl("https://github.com/" ~ cur.tapRepo); }),
                        StyledButton("Microsoft CLA", ButtonVariant.bordered, () @trusted { openUrl("https://cla.opensource.microsoft.com/"); }),
                    ], null, 0f, 8f)
                ).spacing(6).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                SurfaceRole.alertInfo, true, 10
            );
            kids ~= buildDecisionFlow(cur);
        }
        return ScrollView(
            VStack(kids).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    private UpdatesDiagnosticsModel buildUpdatesModel() @trusted
    {
        UpdatesDiagnosticsModel m;
        if (essentials !is null)
        {
            auto snap = essentials.snapshot();
            m.appName = snap.appName;
            m.currentVersion = snap.currentVersion;
            m.buildId = snap.buildId;
            m.installChannel = snap.installChannel;
            m.updatePolicy = snap.updatePolicy;
            m.updateStatus = snap.updateStatus;
            m.statusMessage = snap.statusMessage;
            m.latestVersion = snap.latestVersion;
            m.managedCommand = snap.managedCommand;
            m.releaseNotesUrl = snap.releaseNotesUrl;
            m.canApply = snap.canApply;
            m.busy = snap.busy || updatesBusy;
            m.osVersion = snap.osVersion;
            m.toolkit = snap.toolkit;
            m.daemonStatus = snap.daemonStatus;
            m.configDir = snap.configDir;
            m.dataDir = snap.dataDir;
            m.executablePath = snap.executablePath;
            m.logFilePath = snap.logFilePath;
            m.logsDir = snap.logsDir;
            m.feedbackMessage = statusBanner;
        }
        else
        {
            m.appName = "DevCentr PkgPublish";
            m.currentVersion = pkgPublishVersion;
            m.buildId = pkgPublishVersion;
            m.installChannel = "direct";
            m.updatePolicy = "auto";
            m.statusMessage = "Check for newer releases or inspect local paths.";
            m.releaseNotesUrl = "https://github.com/dev-centr/pkgpublish/releases";
            m.osVersion = "Windows (x64)";
            m.toolkit = "D + DUI/Dew (Win32)";
            m.daemonStatus = daemonRunning ? format("running (PID %u)", daemonPid) : "stopped";
            m.configDir = pkgPublishStateDir();
            m.dataDir = pkgPublishStateDir();
            m.logsDir = defaultLogsDir();
            m.logFilePath = daemonLogPath();
            m.feedbackMessage = statusBanner;
        }
        return m;
    }

    private Widget buildUpdatesView() @trusted
    {
        if (essentials !is null)
        {
            essentials.setAutoCheck(autoCheckUpdates.value);
            essentials.setVerboseLogging(verboseLogging.value);
        }

        auto model = buildUpdatesModel();
        UpdatesDiagnosticsActions acts;
        acts.onCheckForUpdates = () @trusted {
            if (essentials is null || updatesBusy)
                return;
            updatesBusy = true;
            statusBanner = "Checking for PkgPublish updates…";
            dui.requestRebuild();
            auto thr = new Thread(() @trusted {
                auto snap = essentials.checkForUpdates();
                postUi(() @trusted {
                    updatesBusy = false;
                    statusBanner = snap.statusMessage;
                    dui.requestRebuild();
                });
            });
            thr.isDaemon = true;
            thr.start();
        };
        acts.onInstallUpdate = () @trusted {
            if (essentials is null || updatesBusy)
                return;
            updatesBusy = true;
            statusBanner = "Downloading and verifying update…";
            dui.requestRebuild();
            auto thr = new Thread(() @trusted {
                auto snap = essentials.installUpdate();
                postUi(() @trusted {
                    updatesBusy = false;
                    statusBanner = snap.statusMessage;
                    dui.requestRebuild();
                });
            });
            thr.isDaemon = true;
            thr.start();
        };
        acts.onOpenReleaseNotes = () @trusted {
            openUrl(model.releaseNotesUrl.length
                ? model.releaseNotesUrl
                : "https://github.com/dev-centr/pkgpublish/releases");
        };
        acts.onCopyDebugInfo = () @trusted {
            if (essentials !is null)
                statusBanner = essentials.copyDebugInfo()
                    ? "Copied redacted debug info to clipboard."
                    : "Could not copy debug info to clipboard.";
            dui.requestRebuild();
        };
        acts.onExportDebugDump = () @trusted {
            if (essentials is null)
                return;
            static immutable FileDialogFilter[] mdFilters = [
                FileDialogFilter("Markdown report", "*.md"),
                FileDialogFilter("All files", "*.*"),
            ];
            auto dest = saveFileDialog(hostHwnd, "Export redacted debug dump",
                "pkgpublish-debug-dump.md", mdFilters, "md");
            if (!dest.length)
                return;
            try
                statusBanner = "Exported debug dump to " ~ essentials.exportDebugDumpFile(dest);
            catch (Exception e)
                statusBanner = "Debug dump export failed: " ~ e.msg;
            dui.requestRebuild();
        };
        acts.onOpenLogFile = () @trusted {
            if (essentials !is null && !essentials.openLogFile())
                statusBanner = "Log file is not available yet: " ~ essentials.logger.logFilePath;
            dui.requestRebuild();
        };
        acts.onOpenLogsFolder = () @trusted {
            if (essentials !is null && !essentials.openLogsFolder())
                statusBanner = "Could not open logs folder: " ~ essentials.logsDir;
            dui.requestRebuild();
        };
        acts.onSendFeedback = () @trusted {
            openUrl("https://github.com/dev-centr/pkgpublish/issues");
        };

        return ScrollView(
            VStack(
                Label("Updates & Diagnostics", LabelStyle.title1),
                UpdatesDiagnosticsSection(model, acts, autoCheckUpdates, verboseLogging),
                hintSurface(
                    VStack(
                        Label("PkgPublish Paths & Links", LabelStyle.title3),
                        Label("State file: " ~ (statePath.length ? statePath : defaultStatePath()), LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                        Label("Queue file: " ~ defaultQueuePath(), LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                        Label("Live status (DevHome): " ~ defaultLiveStatusPath(), LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                        Label("Calendar feed (.ics): " ~ defaultCalendarPath(), LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                        Label("Daemon log: " ~ daemonLogPath(), LabelStyle.secondary).wrap(true).width(Length.percent(100)),
                        Label("WinGet schema target: " ~ wingetSchemaVersion, LabelStyle.secondary),
                        ButtonWrap([
                            StyledButton("Releases", ButtonVariant.accent, () @trusted {
                                openUrl("https://github.com/dev-centr/pkgpublish/releases");
                            }),
                            StyledButton("PackageHub", ButtonVariant.bordered, () @trusted {
                                openUrl("https://packagehub.dev");
                            }),
                        ], null, 0f, 8f)
                    ).spacing(8).padding(14).width(Length.percent(100)).alignItems(AlignItems.Stretch),
                    SurfaceRole.card, true, 10
                )
            ).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    void presentWhatsNewWindow() @trusted
    {
        WhatsNewActions acts;
        acts.onOpenUrl = (string url) @safe { openUrl(url); };
        version (Windows)
            showWhatsNewWindow(hostHwnd, "PkgPublish", pkgPublishVersion, pkgPublishChangelogReleases(), acts, true);
    }

    private Widget buildWhatsNewView() @trusted
    {
        WhatsNewActions acts;
        acts.onOpenUrl = (string url) @safe { openUrl(url); };
        return ScrollView(
            VStack(
                StyledButton("Open What's new window", ButtonVariant.bordered, () @trusted { presentWhatsNewWindow(); }),
                WhatsNewCards("PkgPublish", pkgPublishChangelogReleases(), acts)
            ).spacing(12).padding(18).width(Length.percent(100)).alignItems(AlignItems.Stretch)
        ).flexGrow(1).height(Length.percent(100));
    }

    Widget buildRoot(ref UiBuilder ui) @trusted
    {
        Widget content = activeView == AppView.wingetQueue ? buildWingetQueueView()
            : activeView == AppView.updates ? buildUpdatesView()
            : activeView == AppView.whatsNew ? buildWhatsNewView()
            : buildMatrixView();

        // Native caption and window border sit on a different fill than the content pane.
        // A 1px separator, same as the sidebar divider, marks that edge.
        auto contentFrame = VStack(
            FlushSeparator(false),
            HStack(
                content.flexGrow(1),
                FlushSeparator(true)
            ).spacing(0).flexGrow(1).width(Length.percent(100)).alignItems(AlignItems.Stretch),
            FlushSeparator(false)
        ).spacing(0).flexGrow(1).height(Length.percent(100)).alignItems(AlignItems.Stretch);

        return HStack(buildSidebar(), Separator(true), contentFrame)
            .spacing(0).width(Length.percent(100)).height(Length.percent(100)).alignItems(AlignItems.Stretch);
    }
}

private PkgPublishApp makeSamplePopulatedApp() @trusted
{
    auto a = new PkgPublishApp("", false);
    GitHubPrInfo pr1;
    pr1.number = 515138;
    pr1.title = "New package: DevCentr.VisualAppEditor version 0.1.1";
    pr1.headRefName = "DevCentr.VisualAppEditor-0.1.1";
    pr1.createdAt = "2026-12-23T09:34:37Z";
    pr1.url = "https://github.com/microsoft/winget-pkgs/pull/515138";
    pr1.validationPassed = true;
    a.queueStore.lastProbe = computeQuota("microsoft/winget-pkgs", "AMDphreak", 15, [pr1], "2026-12-28T12:00:00Z");
    a.queueStore.lastProbe.openCount = 16;
    a.queueStore.lastProbe.availableSlots = 0;

    WingetQueueItem it;
    it.id = "devcentr-repodrive";
    it.wingetId = "DevCentr.RepoDrive";
    it.org = "dev-centr";
    it.repo = "repo-drive";
    it.version_ = "0.3.0";
    it.forkBranch = "devcentr-repodrive-0.3.0";
    it.status = "queued";
    it.priority = 10;
    it.source = "fork-branch";
    it.reason = "CreatePullRequest rejected while 16 open PRs await review.";
    it.scheduledFor = "2026-12-31";
    a.queueStore.items ~= it;
    return a;
}

int runSelfTest() @trusted
{
    auto appCtrl = makeSamplePopulatedApp();
    appCtrl.bindStates();
    appCtrl.dui.init((ref UiBuilder ui) @trusted => appCtrl.buildRoot(ui), new SoftwareBackend(1024, 680));
    foreach (view; [AppView.wingetQueue, AppView.matrix, AppView.updates])
    {
        appCtrl.activeView = view;
        foreach (vp; [[1024, 680], [760, 520]])
        {
            appCtrl.dui.dew.resize(vp[0], vp[1]);
            appCtrl.dui.rebuild();
            appCtrl.dui.frame(0);
            assert(appCtrl.dui.dew.list.cmds.length > 0);
            auto issues = auditLayout(appCtrl.dui.dew.ui.store, appCtrl.dui.dew.root, appCtrl.dui.dew.list);
            foreach (ref iss; issues)
            {
                assert(iss.kind != LayoutIssueKind.childOverflowParent,
                    format("pkgpublish view=%s @ %dx%d childOverflowParent: %s (%s)", view, vp[0], vp[1], iss.text, iss.detail));
                assert(iss.kind != LayoutIssueKind.textOverflowBottom,
                    format("pkgpublish view=%s @ %dx%d textOverflowBottom: %s (%s)", view, vp[0], vp[1], iss.text, iss.detail));
            }
        }
    }
    auto j = catalogToJson(appCtrl.entries);
    assert(j["wingetSchema"].str == "1.28.0");
    assert(j["apps"].array.length >= 12);
    writeln("PKGPUBLISH_SELF_TEST_PASSED apps=", j["apps"].array.length, " version=", pkgPublishVersion);
    return 0;
}

private int runDumpShots(string outDir) @trusted
{
    version (Windows)
    {
        if (!outDir.length)
        {
            writeln("Error: --dump-shots requires output directory.");
            return 2;
        }
        if (!exists(outDir))
            mkdirRecurse(outDir);
        auto appCtrl = makeSamplePopulatedApp();
        appCtrl.dui.init((ref UiBuilder ui) @trusted => appCtrl.buildRoot(ui), new SoftwareBackend(1120, 740));
        appCtrl.activeView = AppView.wingetQueue;
        const p1 = buildPath(outDir, "winget-queue.png");
        renderOffscreenPng(appCtrl.dui, 1120, 740, p1);
        appCtrl.activeView = AppView.matrix;
        const p2 = buildPath(outDir, "matrix.png");
        renderOffscreenPng(appCtrl.dui, 1120, 740, p2);
        writeln("SHOTS_WRITTEN ", p1, " ", p2);
        return 0;
    }
    else
    {
        writeln("--dump-shots is Windows-only.");
        return 1;
    }
}

unittest
{
    assert(runSelfTest() == 0);
}

version (unittest)
{
    void main()
    {
    }
}
else
{
    int main(string[] args)
    {
        CliLaunchSpec spec;
        spec.toolName = "PkgPublish";
        spec.designatedGuiTitle = "DevCentr PkgPublish";
        if (args.length > 1 && args[1] == cliLaunchNoticeFlag)
            return runCliWithLaunchWindow(spec, () => 0);
        if (args.length > 2 && args[1] == "daemon" && args[2] == "run")
            return runServiceWithLaunchWindow(spec, () => runPkgPublishCli(args));
        if (args.length > 1)
            return runCliWithLaunchWindow(spec, () => runPkgPublishCli(args));
        return runPkgPublishCli(args);
    }

    int runPkgPublishCli(string[] args)
    {
        const cliRc = runCliIfRequested(args);
        if (cliRc == -2)
            return runSelfTest();
        if (cliRc == -3)
            return runDumpShots(args.length >= 3 ? args[2] : "");
        if (cliRc >= 0)
            return cliRc;

        version (Windows)
        {
            import core.sys.windows.windows : DispatchMessageW, GetMessageW, MSG, TranslateMessage;

            auto ctrl = new PkgPublishApp();
            ctrl.bindStates();
            ctrl.dui.theme.reset(systemPrefersDark() ? ThemeMode.dark : ThemeMode.light);
            ctrl.dui.init((ref UiBuilder ui) @trusted => ctrl.buildRoot(ui));
            auto host = new Win32AppHost(&ctrl.dui);
            if (!host.create("DevCentr PkgPublish", 1160, 760, false))
                return 1;
            ctrl.hostRef = host;
            ctrl.hostHwnd = cast(void*) host.hwnd;
            MSG msg;
            while (GetMessageW(&msg, null, 0, 0) > 0)
            {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            return cast(int) msg.wParam;
        }
        else
        {
            return runSelfTest();
        }
    }
}
