# Self-host release notes

Historical releases before this release history was introduced may not have notes.

## 27.1.0 — 2027-01-01

### Synthetic monitoring

- Editors can use **Run now** on a monitor’s detail page or ask AI Chat to start a run. Normal usage limits and alerts apply. After a successful start, an enabled monitor waits one full interval before its next scheduled run. Paused monitors stay paused.
- AI Chat can investigate trends, errors and individual runs for the active project. Editors can review added and removed script lines. By default, chat asks separately before sharing source with the configured provider, saving a version or switching monitors and scenarios to it. **Always approve in this chat** skips these prompts and diff review for the session, including approvals for test runs.
- **Disable browser action timings** stops recording individual Playwright action timings for a BreakTest monitor while retaining transaction timings and Web Vitals. The source project and historical results stay unchanged.

### Fixes

- The k6 validator now accepts static nested browser options while continuing to check virtual user limits.
- BreakTest CLI 0.4.1 records a timed-out browser navigation as a failed request when the main document is still outstanding. It keeps the destination URL, elapsed time and available request headers. If no response arrived, the status and response body stay empty. If screenshot capture fails, the browser retries through Chromium DevTools. If both attempts fail, the error can show a labeled earlier screenshot from the same tab and iteration.
- BreakTest DB 0.6.1 releases unused heap pages after a monitoring operation hits its memory budget, helping smaller queries and ingestion resume without a restart.

### Upgrade

Update remote load generators to this release for the browser fixes and before enabling **Disable browser action timings**. Monitors with that setting enabled cannot run on generators that do not report support. The database update from 0.6.0 requires no migration or configuration changes.

## 26.12.11 — 2026-12-31

### Fixes

- Live charts stay sharp as the time axis advances. The Virtual Users graph and stacked area charts no longer show a vertical seam where new samples meet earlier data.
- Tooltips in the live dashboard, Test Summary and Test Comparison use the available space for long metric names and keep values visible near chart edges.
- BreakTest JMeter 2026.12.31 fixes a deadlock during parallel HTTP/2 requests and corrects inactivity timeout handling. Update remote load generators to this release to use the fixes. Stock Apache JMeter is unchanged.

## 26.12.10 — 2026-12-29

### Before upgrading

- Finish active tests, pause synthetic monitors and run `./full_backup.sh`. Keep your original Compose project name when running `./upgrade.sh`. Upgrade remote generators to the matching release and reconnect them with synthetic monitoring enabled before resuming monitors. **26.12.9 generators lack the new virtual user checks** and cannot run monitors on the upgraded controller. The scenario editor flags incompatible generators and blocks saving until you select a compatible one.
- **Hermes users** should pause scheduled analyses until a SuperAdmin reconnects the provider under **Platform → AI Configuration** using **Test and save**. Chat history and analysis results remain available. Hermes logins, subscription tokens and model selections do not transfer. Keep `CREDENTIAL_ENCRYPTION_KEY` unchanged.

### Getting started and running tests

- Start without a license and try the refreshed five-minute BenchMart demo with up to 250 virtual users. Built-in access includes three accounts, one performance test at a time, three generators per test and 1,000 concurrent virtual users across all runs. Synthetic monitoring allows two concurrent runs and six starts per script per rolling hour. Active paid licenses retain their own limits.
- BreakTest reserves peak virtual users before launch. Use explicit numeric limits if BreakTest cannot determine a workload’s peak. If a managed run stays over its reservation or installation limit for five seconds, BreakTest requests a stop at the next check.
- The project packer and load generators now use BreakTest CLI 0.4.0. Local container workloads use the configured generator image and network, fixing launches that failed when the latest image was unavailable.

### AI and automation

- Chat and automated analysis now run through the backend. SuperAdmins can search models and test a shared provider connection without a separate assistant container or setup script. Chat asks for approval before starting or stopping a test or changing a saved scenario duration.
- Enable MCP independently of chat under **Platform → AI Configuration → MCP**. Connect using project-scoped OAuth or a personal API token to compare results, version scripts and roll back selected scenario references. OAuth defaults to read-only. Grant test execution only to trusted clients because they can start real load without another prompt. SuperAdmin OAuth starts use installation limits and bypass customer quotas and test windows.
- Custom proxies must forward `/.well-known/oauth-*` to the backend for OAuth discovery, alongside `/api` and `/ws`.

### Results and deployment

- Full backups made with this release preserve the encrypted AI provider connection, the MCP origin and explicit disable settings. Restore with the original `CREDENTIAL_ENCRYPTION_KEY`.
- BreakTest DB moves from 0.4.0 to 0.6.0 without changing existing dataset schemas. Live sampler charts, zoom, peak request trends and wide comparisons do less work. Before altering a calendar dataset, back it up and upgrade all readers and writers. Older versions require the pre-change backup after a schema alteration.
- The login page downloads less JavaScript. Serve the production frontend through its container so it can verify sessions before serving private application assets.

## 26.12.9 — 2026-12-21

### Before upgrading

- Finish active tests, back up your installation and **pause synthetic monitors**. Run `./upgrade.sh` with the original Compose project name. Upgrade remote generators to the matching release and reconnect them with synthetic monitoring enabled before resuming monitors. The scenario editor flags incompatible generators.
- **Backups are local only.** If you used Hetzner uploads, arrange and verify separate off-site transfers before upgrading. Back up any remaining TimescaleDB and Grafana data separately. `./full_backup.sh` needs Python 3 and a seekable filesystem at `BACKUP_PATH`. It writes one verified archive containing configuration, the embedded store, files and BreakTest DB results.

### Storage and maintenance

- BreakTest now uses SQLite for application data and files, and BreakTest DB for results and monitoring. MongoDB, TimescaleDB and pg-proxy are retired from normal operation. Keep your existing results volume and admin token.
- Legacy installations should follow the [migration guide](https://github.com/Breaking-IT/breaktest-selfhost#move-from-mongodb-to-the-embedded-store). If results still need copying, the upgrade may start v26.12.3 and pause. Have Git, tar and the release images available, remove any `BREAKTEST_VERSION` override and rerun `./upgrade.sh` after the copy completes.
- To list older sealed runs eligible for compaction, run `./scripts/compact-results.sh`. Stop all writers and the DB before using `--apply`. The tool creates an offline backup before compaction. Restart the stack manually afterward.

### Charts and test execution

- Live dashboards, reports and comparisons now use SVG charts. Scroll normally over a chart and drag a rectangle to zoom within the current view.
- Includes BreakTest CLI 0.2.0 and BreakTest DB 0.4.0. Live response times retain the previous averaging behavior for intervals longer than one second.
- With `BREAKTEST_DB_LANES=auto`, BreakTest runs use four writer lanes when every selected generator supports adaptive writing and one otherwise. For a custom k6 binary, supply its matching `${K6_BINARY}-breaktest-db-v1.sha256` file.

## 26.12.8 — 2026-12-18

### Run tests from your own network

- Choose **Run from CLI** on a saved BreakTest scenario to generate a shell or CI command. Use a project-scoped CLI token to run a specific scenario version and stream results to Cloud. Start and stop the test on the runner.
- External runs require BreakTest DB storage. Allow 8 MiB ingestion requests through your proxy and increase upload limits for larger scenario packages. Failed samples can include request bodies, response bodies and screenshots. Set `BT_CLOUD_ERROR_DETAILS=false` on the runner to omit these diagnostics.

### Results and reports

- Average and minimum request rates now include idle intervals. Summaries also include the first second when a run starts partway through it.
- Download standalone HTML reports or choose **Print / Save as PDF** in summaries and comparisons. Printing includes rows across table pages. Summary reports group repeated errors and flag when more than 100 groups match.
- If a load generator loses contact with BreakTest DB, the remaining generators continue their assigned work. Once they finish, Cloud saves the available results, marks gaps and reports inconclusive SLOs. This requires heartbeat support on every selected generator.
- Zoom into clusters on the load generator map, select cities by name and choose between datacenters at the same location. Live dashboards and load generators now compress WebSocket traffic when supported.

### Upgrading

- This release includes BreakTest CLI 0.1.8 and BreakTest DB 0.3.0. Deploy the DB and updated Traefik routes before the backend and generators. Custom proxies must forward producer heartbeat requests. A 60-second loss of DB contact can permanently retire a writer even if the remote generator is still running. Avoid downgrading during an active test with producer timeouts.
- Report API clients must replace `/export/pdf` with `/export/html` for both single tests and comparisons. The response is a `text/html` attachment. Use the browser print dialog to save a PDF.

## 26.12.7 — 2026-12-15

### Live tests

- Pause and resume BreakTest RS load schedules. Active users and elapsed time continue during a pause. The finish time moves later by the length of the pause, even if you reload the dashboard.
- Live scatter plots keep updating past 20,000 points. A live read taking 700 ms or longer pauses updates and shows a Resume button. Zooming preserves point colors.
- Fullscreen charts show the current table and sort order immediately. Empty transaction panels collapse until data arrives. Error counts display without time units.
- BreakTest RS generators use quiet mode when available. Run timing starts on launch without waiting for console output. Failed RS runs that have ended can finalize with incomplete telemetry clearly flagged.

### Load generators and reports

- Live and Test Summary separate host and workload memory and show the execution mode. Generators retry Docker startup and report when they fall back to process mode. The EC2 wizard identifies missing regional prerequisites.
- Request Analysis now offers the locations shown in the chart. Summary and comparison indexes scroll independently. Press Escape to dismiss the topmost dialog.

### Account invitations

Welcome emails contain a single-use password setup link valid for 24 hours. Administrators can resend invitations to enabled users who have never signed in. Password reset links still expire after 30 minutes and now open directly.

### Upgrading

Upgrade load generators for the new controls and memory reporting. RS pause requires a runtime with pause and resume support. The database server and migration images now use the standalone BreakTest DB source. Keep your existing results volume and admin token. No results conversion is required.

## 26.12.6 — 2026-12-14

### Live scatter plots

Response time scatter plots now move smoothly as new samples arrive during a running test. Use **Live** to pause or resume updates. Closing the plot or pausing stops the raw data stream. Live updates stop automatically at 20,000 points.

### Network usage

Use **Stack** on the live Network chart to see the combined traffic of the selected load generators. Live and summary charts now show bandwidth units such as Kbps, Mbps and Gbps.

### JVM metrics

Live, Test Summary and Compare now hide JVM memory controls and charts when heap measurements are unavailable.

## 26.12.5 — 2026-12-14

### Live dashboard

Fixed gaps in request rate and response time charts during live tests and after a refresh. When older measurements arrive alongside new samples, the charts now keep the data between them.

### Removed tools

Record Script (HAR conversion) and Convert NeoLoad have been removed, including their public pages and conversion APIs. If you used either tool, convert your scripts outside BreakTest and upload the resulting JMeter or k6 files. Existing scripts are unaffected.

## 26.12.4 — 2026-12-13

### Upgrade from MongoDB

**Existing MongoDB installations need a one-time migration.** BreakTest now stores metadata in SQLite and encrypted files in the `backend_data` volume. New installations use this store automatically. Test results remain in BreakTest DB.

1. Schedule downtime and let running tests finish. The migration stops BreakTest and interrupts any remaining tests. If TimescaleDB is enabled, wait until the Customers page shows that all results have been copied to BreakTest DB.
2. Keep a backup of `config.env`, including your encryption keys. Allow at least twice the size of your MongoDB data in free space on the backup filesystem.
3. In the self-host installation directory, run `git pull --ff-only` to get the new scripts, then run `./migrate-to-sqlite.sh`. Pass `--project-name` if you use a custom Compose project name. The usual start and upgrade scripts refuse to start an unmigrated installation.

The script backs up MongoDB, copies metadata and files, and starts the new release. Keep the original MongoDB volume until you have verified your installation. If the move fails before the switch, follow the recovery instructions printed by the script.

New full backups include `backend_store.tar`. Use `./restore_backend_store.sh` for metadata and files and `./restore_breaktest_db.sh` for results from the same backup.

### Scenarios and navigation

- Enable **Verify target TLS certificates** to require certificate checks for native BreakTest scenarios. Upgrade external generators and their workload images before enabling it. BreakTest checks generator support before dispatch. With the option off, the selected profile controls verification.
- Switch customers and projects on small screens, scroll wide tables independently and view charts stacked vertically. Scenario files and variables have separate dialogs. Keyboard focus and Escape stay in the topmost dialog.

### Runtime updates and fixes

- The bundled Java BreakTest engine for JMeter plans is now 2026.12.13, with lower HTTP sampling overhead and faster property lookups. The backend packer and generator use BreakTest CLI 0.1.6. Traefik is now 3.8.2 and Hermes Agent is 1.0.2.
- Reconnecting generators can replay completions for deleted tests without triggering spurious HTTP 400 warnings.

## 26.12.3 — 2026-12-09

### Upgrade notes

- If you use BreakTest DB, upgrade the controller and BreakTest DB together. The internal protocol for reading monitoring data has changed. Existing BTC3 catalogs work in place.
- Update load generators to capture HTTP exchanges for new native BreakTest monitor failures. Stored headers and bodies can contain sensitive data. Earlier failures retain only the details originally recorded.

### Synthetic monitoring

- Choose a script first when creating a monitor. New monitors start disabled. Use the play and stop controls in the scenario list to manage execution.
- Overview and Trend show enabled flows by default and respect individual JMeter workflow settings. In Trend, select **Show disabled and historical flows** to see past activity. **Remove history** hides a disabled flow from Trend and keeps its data.
- In Detail, **Delete data** permanently removes one workflow’s data for the displayed interval, including a chart zoom. Select whole hours when only hourly summaries remain. When deleting a scenario, choose whether to keep or permanently delete its monitoring history.
- Inspect failed native HTTP requests and responses alongside screenshots. Turn off **Screenshots on Error** to prevent screenshot uploads. An upload failure no longer fails the monitor run.
- Dashboards, Grafana panels and alerts read directly from BreakTest DB monitoring streams. Trend uses hourly summaries and retained samples for partial hours.

### Other changes

- The Profiles list uses more compact rows, and the settings form has more space. The TypeScript editor opens in a larger dialog.
- Self-hosted Traefik logs omit successful monitoring and load-test batch uploads. Failed uploads remain visible.

## 26.12.2 — 2026-12-07

### Upgrade notes

- Upgrade the backend and BreakTest DB before the load generators. Updated generators include the native BreakTest 0.1.2 runtime and advertise flow monitoring. A native BreakTest synthetic monitor can run only on such a generator.
- Customer migration 51 adds the `custom_metrics_sm` table to each customer's TimescaleDB database. If TimescaleDB is disabled and a customer still has a TimescaleDB configuration, migrations 50 and 51 wait until TimescaleDB is enabled again.
- Installations with TimescaleDB enabled use the new `breakingit/breaktest-db-migration` image for the `results-migration` service. If you load images by hand, load it at the same version while TimescaleDB is enabled.
- Platform migration 21 removes the encrypted copies that migration 20 kept for API tokens without the `loadgenerator:control` scope. Those tokens keep working.
- BreakTest DB volumes remain compatible with 26.12.1 in both directions. After a rollback to 26.12.1, custom browser metrics recorded by this release are not shown.

### Native BreakTest projects

- Upload a single-file TypeScript project exported from BreakTest Studio under **Files**. Use **Edit file** or **Edit TypeScript** in the scenario editors to change it. Each save creates a new file version and offers to update the scenarios that use it.
- For a project that declares flows but no tests, select a flow and configure its workload in the scenario helper. The workload stays valid when a later version of the project adds named tests.
- Synthetic monitors can run a flow from a BreakTest project once per scheduled check. Their results use the project's flow name and sampler name rewrite rules.

### Monitoring and results

- Native BreakTest monitors store custom browser metrics separately from HTTP requests. The monitor detail page charts timings and scores at the selected interval and lists sample counts, minimum, mean and maximum. Hourly views show means only. Samples recorded by earlier versions are recognized and kept out of request statistics.
- BreakTest DB serves synthetic monitoring without Python. The image is about half the size and uses less memory. `full_backup.sh` writes the BreakTest DB archive with the new `breaktest-db backup` command.
- Cloud generator provisioning can use the caller's own API token, selected by ID. Plaintext API tokens restored from an older backup are converted at startup.

## 26.12.1 — 2026-12-06

### Upgrade notes

- Before upgrading an installation with existing API tokens, verify that the backend has its valid `CREDENTIAL_ENCRYPTION_KEY` and retain the key with your pre-upgrade backup. Startup migration 20 converts plaintext tokens to hashes and keeps an encrypted copy for provisioning cloud generators. Existing tokens continue to work after conversion. If the key is missing or invalid, restore it and restart the backend to resume the upgrade.
- If you roll back to 26.12.0, restore the pre-upgrade database or recreate converted API tokens and update their consumers. The older backend requires the plaintext token field.
- Update load generators before assigning native BreakTest projects to them. The generator image includes the native BreakTest 0.1.1 runtime and Chromium. Migration 19 relabels existing JMeter-fork files, scenarios and run history as `breaktest-jmeter`. Native BreakTest uses `breaktest`.

### Native BreakTest scenarios

- Import selected HTTP and Playwright tests from a packed project as Enterprise scenarios. Import profiles and thresholds as linked profiles and SLOs. Reimporting an unchanged workload preserves local edits.
- Preview a workload schedule, split or shuffle CSV data, and distribute arrival rates and virtual users across generators by weight. Edits to linked profiles and scenario DNS overrides apply on the next run.
- Failed response body capture defaults to enabled when a scenario has no saved preference. You can turn it off in Advanced Settings.

### Monitoring and results

- Concurrent dashboard viewers can refresh realtime charts while a BreakTest DB reader is briefly busy. The backend retries refused reads and reports persistent capacity pressure as HTTP 429.
- System Monitoring pauses polling when the tab loses focus and resumes when you return.

## 26.12.0 — 2026-12-02

### Synthetic monitoring

- Update load generators to this release to pick up the JMeter fix for BreakTest DB. Periodic batches of request, transaction, and error samples could previously receive a 404 and leave completed runs with incomplete results.
- Trend shows one preview per flow. Opening a flow from Trend or Overview takes you to the same charts, with the selected trend period carried over. Four-hour charts now show samples across the full 30-day view.
- Zooming into historical data shows labeled hourly summaries when the raw samples have expired and summaries are available. Isolated measurements appear as dots. Double-click the plot to restore the previous period and aggregation, or press Escape to close an error dialog.

### Test results and system monitoring

- BreakTest DB opens published results independently for each run, so a slow run can load while other runs are queried and live samples arrive. Test Summary request charts can use retained one-second aggregates when raw detail is unavailable.
- Failed response bodies preserve their line breaks and support horizontal scrolling for long lines.
- Shift-click a system monitoring series to toggle it individually. The dashboard and fullscreen chart share your selection.
- Backend logs identify the command for rejected generator messages and the operation for failed host-metrics storage requests.

## 26.11.9 — 2026-11-30

### Upgrading

- Finish active tests before running `./upgrade.sh` if you need them to complete. Both upgrade launchers now proceed without checking for running tests or asking whether to interrupt them.

### Test results

- Summaries load faster for long endurance tests copied to BreakTest DB. Different historical runs can now open concurrently when memory allows.
- The Error Rate and Aggregated Requests charts load faster when comparing two runs. Dense error results are retried in smaller time windows.
- While TimescaleDB is running, BreakTest automatically repairs older tests whose summaries missed the first partial second of requests. If the Customers page shows `Retained raw count exceeds finalized summary`, leave TimescaleDB running through the hourly repair and the next copy pass. The repair preserves the original log summary and SLO verdict.

### AWS load generators

- The EC2 instance picker now includes `t9g.micro`, `t9g.small`, and `t9g.medium` in regions where AWS offers them. The minimum memory for supported AWS instance families is now 1 GiB.

## 26.11.8 — 2026-11-29

### Retiring TimescaleDB

- Accepting the `./start.sh` offer to stop running TimescaleDB, pg-proxy and Grafana no longer fails with `service "results-migration" depends on undefined service "breaktest-db"`.
- If 26.11.7 showed that error, `config.env` already contains `TIMESCALEDB_ENABLED=false`, but TimescaleDB, pg-proxy and Grafana may still be running, and `./start.sh` does not offer the switch again. After upgrading, remove them from the bundle directory, then run `./start.sh`. Use your project name if `BREAKTEST_COMPOSE_PROJECT_NAME` sets one. The data volumes are kept:

  ```bash
  docker compose --env-file version.env --env-file config.env -f docker-compose.yaml -p breaktest --profile breaktest-db --profile timescaledb --profile grafana rm -s -f timescaledb pg-proxy results-migration grafana
  ```

- Once TimescaleDB is turned off, the Customers page no longer shows the **Copy to BreakTest DB** panel.

### Backups

- With `TIMESCALEDB_ENABLED=false`, `full_backup.sh` backs up `config.env`, MongoDB and BreakTest DB only. A Grafana volume left on disk from before the switch is no longer included.

## 26.11.7 — 2026-11-28

### Results storage and JMeter

- New self-host installations store load tests and synthetic monitoring in BreakTest DB and start without TimescaleDB, pg-proxy or local Grafana. Stock Apache JMeter now writes results directly to BreakTest DB through the bundled BackendListener plugin.

### Upgrading an existing installation

- Keep a restore-tested backup before upgrading. Existing TimescaleDB installations keep running while BreakTest switches new tests to BreakTest DB and copies finished tests in the background. Each test starts reading from BreakTest DB after its copy is verified. The copy resumes after a restart. Synthetic monitors pause during their customer's cutover and resume afterwards.
- SuperAdmins can follow progress on the Customers page. Keep TimescaleDB enabled while any customer shows **Needs attention**. Once all customers show **Done**, the next interactive `./start.sh` offers to retire TimescaleDB, pg-proxy and local Grafana. The existing TimescaleDB data volume is preserved. Unattended upgrades leave this decision to the operator.
- The bundle upgrades older MongoDB 9.0 patch versions to 9.0.8 and Traefik to 3.8.0. The self-host migration tool requires Docker Engine 25 or newer.

### AI analysis

- The assistant now runs Hermes Agent 0.23.5. Automated test analysis receives zero tools through the gateway. Interactive chat retains its configured tools, including on the next turn in the same session.

## 26.11.6 — 2026-11-26

### System Monitoring

- A new System Monitoring page for SuperAdmins shows generator CPU, memory, network and disk, and the CPU and memory of their containers, with charts and a generator table. It is available when BreakTest DB is enabled (`BREAKTEST_DB_ENABLED=true`), which stores the host metrics generators report.
- Charts show the 25 busiest series and the fleet average for the rest. Ranges run from 30 minutes to 1 year, plus a custom from/to. Drag on a chart to zoom, double-click to reset, and press V for a large view (Esc closes it).
- Ranges longer than a day load quickly: completed days are summarised per hour.
- On first start, the backend copies the existing host metrics history from TimescaleDB into BreakTest DB in the background. It only reads TimescaleDB, resumes after a restart, and finishes once. A year of history from one generator took about 10 minutes.
- The Grafana dashboard keeps working: host metrics are still written to TimescaleDB as well.

### Synthetic monitoring

- Workload containers keep the same name for every run of a monitor (`{engine}-monitor-{generator}-{scenario}`), and load test containers start with their engine name. Container charts therefore no longer add a series for every run.
- A monitor's launch safely removes its own earlier container that still holds the name. It is refused, rather than run twice, when the name is held by something it cannot identify or remove, or when a scenario switches between k6 and JMeter and the other engine's container cannot be removed.

### Configuration

- `HOST_METRICS_RETENTION_DAYS` sets how many days of host metrics BreakTest DB keeps. The default, 0, keeps them indefinitely.
- `full_backup.sh` leaves host metrics out of the backup and its size estimate. They can be copied again from TimescaleDB while it is still installed.

### Upgrade order

Upgrade BreakTest DB first, then the backend, then the load generators. The backend's history copy needs the new BreakTest DB.

## 26.11.5 — 2026-11-25

### Synthetic monitoring

- The Rust agent reuses unchanged scenario files between runs. Agent execution failures now mark monitors as failed, and reconnecting agents preserve completed results.
- TimescaleDB calculates monitor summaries within the run window, with allowance for generator clock skew. Average transaction response time remains available to alerts after raw samples expire.
- Generator metrics report container memory usage excluding inactive file cache. Synthetic run starts and completions no longer trigger extra generator health updates.

### Load tests

- Multi-generator tests prepare shared scripts and attachments once. The console shows how many generators have responded during startup.
- TimescaleDB finalization processes summaries in batches and shows completed batches in the console. Transient database lock conflicts retry the affected step, and background compression yields to queued finalizations.

### Rolling upgrades

Upgrade BreakTest DB first, then the backend, then the Rust load generators. This order ensures that the monitoring store and backend can record agent-reported failures throughout the rollout.

## 26.11.4 — 2026-11-24

### Synthetic Monitoring

- Editing a monitor just after its results appear now lets the next run execute the updated script once the previous run finishes.
- View one- and two-year trends with daily chart points. Customers using BreakTest DB can set separate retention periods for raw samples and error details while keeping execution history and hourly aggregates.
- Store monitoring executions, samples, errors and screenshots in BreakTest DB. Dashboards, Grafana queries and alerts follow the customer's selected monitoring store. Full backup and restore include native monitoring history.

### Load tests and AWS generators

- Historical JMeter JVM and generator charts load faster, and finalized runs copy to BreakTest DB more quickly. The migration tool also supports eligible k6 HTTP and browser runs and can copy all configured customers in one invocation.
- The AWS picker includes available C9g, M9g and R9g Graviton5 sizes and batches pricing requests to reduce throttling. New EC2 generators provisioned from affected older AMIs receive a launcher fix for repeated container restarts. Existing instances in a restart loop need a launcher repair or replacement.

### Licensing

- Fix installation and customer license activation when a proxy normalizes the signed request path. Previously the UI could report that the license server was unreachable even after successful pairing.

### Self-host upgrade and migration

- Upgrade the backend and BreakTest DB readers before deploying updated JMeter writers or running new migrations. Older readers cannot decode newly packed JVM blocks. Customer schema migration 50 adds packed JVM samples and a resumable background backfill for finalized TimescaleDB runs. Use the `runtime_metrics_read` view for SQL queries spanning old and new samples.
- Whole-customer copies now include Synthetic Monitoring. If load tests were already migrated, use `./migrate_customer.sh update-sm --customer CUSTOMER_ID` to catch up. Copying alone preserves routing. Before using `--activate`, take a full backup, pause schedules, drain producers and let the last imported UTC hour close. Resume schedules after activation. New executions are stored only in BreakTest DB and cannot be copied back to TimescaleDB.
- If an earlier migration produced time-shifted aggregate charts, keep the affected runs on TimescaleDB until their bundles are rebuilt from source with the updated copier. Reverification alone preserves the old timestamps.

## 26.11.3 — 2026-11-14

### Fixes and performance
- Reduce repeated database polling and generator lookups for live charts, and stop polling finalized tests. Use a Linux memory allocator with background purging to improve backend memory handling.
- Evaluate SLOs correctly after changing the SLO assigned to a finished test.
- Stop chart reconnections and delayed summary redirects after leaving the Console, preventing unexpected navigation back to a completed test.
- Prevent full-backup archive streams from being duplicated into Docker container logs.

### Self-host updates
- Update the bundled Traefik proxy to 3.7.18 and refresh frontend build and test dependencies.
- Use the updated self-host bundle to receive the proxy and backup-script changes. This release introduces no new database migrations or configuration requirements.

## 26.11.2 — 2026-11-11

### Test execution and reliability
- Replace the Python backend and load-generator control agent with native Rust services, retaining the existing controller protocol and Compose service names.
- Keep generator workloads running through controller reconnects, replay completion evidence after reconnect/restart, and keep explicit kill commands responsive during slow stops. Improve container-monitor recovery and Chromium startup when inherited home directories are not writable.
- Recover interrupted starts, scheduled firings and result trims. Avoid duplicate finalization when a stop request races with generator completion, stop k6 browser runs gracefully, and include the first partial second when finalizing TimescaleDB results, including subsecond tests.

### Results and charts
- Show pause/resume annotations at the latest measured Vuser count at or before each event. Preserve resume pins during live updates and wait for historical samples when needed. Render manual annotations once instead of overlapping duplicate pins.
- Load comparison sections independently and prevent stale requests from replacing newer selections. Preserve the requested resolution for generator charts.
- Add trimming and browser error screenshots for native BreakTest DB results, with restart cleanup for interrupted storage operations.

### Self-host results migration
- Ship `./migrate_customer.sh plan|copy|switch` in the public bundle to copy eligible finalized BreakTest/JMeter tests from TimescaleDB into BreakTest DB. The Docker helper uses the running deployment configuration; host Python and a private source checkout are not required.
- Preserve retained aggregates, finalized summaries and percentiles even when raw data has expired. Show confirmed detail-data gaps in test summaries; deleted samples are not reconstructed. Copying preserves the original TimescaleDB data and routing, and existing verified bundles are not overwritten.
- Support `BREAKTEST_DB_DATA_PATH` for an existing absolute host directory, consistently across storage, backend, backup, restore and migration. Leaving it blank retains the named-volume default.

### Upgrade and compatibility notes
- Back up before upgrading and use the complete updated self-host bundle. Installations older than v26.10.3 must upgrade through v26.11.1 first; installations from v26.10.3 onward can upgrade directly. The backend now applies schema migrations at startup.
- The backend image remains `breaktest-backend`, now with a Rust runtime. Upgrade remote generator images to receive the new agent and k6 writer. Preserve existing data volumes and the generator `/files` mount used for completion recovery.
- Run one active backend controller per installation. Additional replicas wait for the controller lease rather than serving traffic. PDF export fonts, spacing and pagination can differ. Cloud cleanup now requires a verifiable matching provider account for an allocation.
- Migration requires the updated backend, frontend and BreakTest DB images. It does not support running/unfinalized tests, k6/browser tests, or legacy tests without run-scoped generator monitoring. Pause retention/deletion for selected tests and budget disk for exports, staging and copied results.
- Imported retained-history bundles use format v3. Existing v1/v2 bundles remain readable, but older readers cannot read v3: switch historical reads back to TimescaleDB before rolling back. Raw clearing, trimming and offline optimize-copy are currently unavailable for imported v3 bundles.
- Changing `BREAKTEST_DB_DATA_PATH` does not move data automatically: copy and verify existing results, preserve ownership, and recreate both backend and storage with the new setting. Keep the original data for rollback.

## 26.11.1 — 2026-11-06

### BreakTest DB and live charts
- BreakTest DB encodes checkpoints in the background so ingestion and live queries can continue while results are written. Live charts use pre-aggregated error counts and JVM metrics and fetch virtual-user totals directly.
- Opening or reconnecting to a live dashboard now loads history alongside current data. New live updates and late corrections take precedence over older snapshots. Long tests can use two-minute and five-minute chart intervals.

### Scenarios and load generators
- Uploading a BreakTest plan now guides you through updating file references, importing profiles, and importing scenarios. You can add missing profile variables while preserving edited values, and imported scenarios use the profile copies you select.
- Edit workload settings, iteration behavior, and k6 options in the scenario editor. The console preserves selections for generators whose names contain spaces or commas.
- Manual generator setup now defaults to process mode and offers container mode. Bulk removal lets you remove failed generator records separately from their cloud resources.

### Upgrade notes
- BreakTest DB now defaults to one ingestion lane per generator, down from three, to reduce watermark traffic across large fleets. Remove an explicit `BREAKTEST_DB_LANES` setting to use the new default, or keep an override of 1–4 lanes.

## 26.11.0 — 2026-11-04

### BreakTest DB
- Add an optional results database alongside TimescaleDB for BreakTest/JMeter-fork, k6 and k6 browser performance tests. Select the results backend per customer; running tests keep the backend they started with.
- Store compressed results, one-second aggregates, percentiles and generator hardware statistics in portable per-test directories. Completed bundles can be copied and queried without a SQL import.
- Support live graphs, test summaries, request/transaction analysis, comparisons, trends, reports and SLO evaluation. Incomplete or unconfirmed ingestion is reported explicitly instead of assuming a complete successful test.
- Include BreakTest DB results in full and customer backups and restore. Add copy-only migration of completed TimescaleDB tests, preserving the original data and allowing verified copies to follow the customer's backend preference.
- Apply raw-request and error retention to completed native BreakTest DB tests, respecting exclusions. Clear selected data without recompressing retained streams; refuse clears when there is insufficient disk space for the staged copy.

### Live tests and generators
- Improve ingestion and live-query concurrency for large remote-generator fleets, reduce telemetry overhead, and remove fixed per-test source/cardinality limits while retaining memory, disk and network safeguards.
- Keep live chart updates independent of late historical data. Stop chart polling during sealing while continuing to show finalization progress.
- Improve generator shutdown, queued-result draining and finish acknowledgments; fix a BreakTest class-loader stall and writer teardown deadlock.
- Provision test-only generator groups in parallel with shared-resource coordination. Improve Fargate role repair/retry and security-group setup, and use the customer's Azure subscription for VM identity.

### Charts and diagnostics
- Fix synthetic-monitoring chart hover freezes and stale response updates. Show the slowest 50 series initially while keeping all series selectable.
- Fix empty BreakTest DB raw-mode request, location and generator-error graphs. Preserve exact raw response-time points and subsecond rate detail.
- Treat unavailable TCP connect measurements as unavailable rather than negative times, and exclude them from averages.
- Log individual database-maintenance findings and required actions at startup.

### Upgrade notes
- TimescaleDB remains the default; enabling BreakTest DB does not migrate existing customer data. Set `BREAKTEST_DB_ENABLED=true` to enable it (default `false`). Startup generates and persists the admin token; three ingestion lanes per generator are the default.
- Upgrades translate the former `BREAKTEST_DB_APPLICATION_PREVIEW` flag automatically. Preserve the generated admin token and the `breaktest_results` volume. Older experimental `CUSTOM_STORAGE_*` configurations and volumes require a separate manual migration.
- Upgrade remote load-generator images before using BreakTest DB; generators must advertise the matching writer capability. Existing cloud machine images are not rebuilt by this release.
- Synthetic monitoring and external Grafana SQL dashboards continue to use TimescaleDB. BreakTest DB does not support k6 browser screenshot storage.
- BreakTest DB uses checkpoint-based relaxed durability: a crash can lose data received after the last checkpoint. Coverage reporting identifies unconfirmed data.
- Clearing retained streams temporarily needs space for the remaining compressed data plus 1 GiB. Back up before upgrading and keep adequate disk space.

## 26.10.3 — 2026-10-26

### Database storage
- Compress historical request aggregates, synthetic monitoring aggregates, and shared monitoring data for both new and existing installations. Recent data stays writable: request aggregates use a two-hour compression window, synthetic aggregates 30 days, and shared monitoring seven days.
- Reclaim leftover empty storage from compressed chunks in background database maintenance. Cleanup preserves live data and skips busy chunks; disk usage may decrease gradually after startup.

### Profiles
- Clone a profile, including its variables, file references, and imported JMeter elements, into an editable copy.
- Offer embedded profile and scenario imports when uploading a new version of a file already used by existing scenarios or profiles.

### Deployment and recovery
- Preserve stopped containers so MongoDB recovery can reuse the previous server version, and verify that startup actually runs the requested MongoDB image.
- Improve recovery after containers have been removed. Legacy volumes without a saved version can be recovered using the documented MONGODB_RECOVERY_VERSION setting with their known previous server version.
- Improve active-test detection during upgrades and graceful service shutdown.
- Update the load generator to 2026.10.26.

### Upgrading
Back up the installation and finish active tests before running the updated self-host upgrade script. Database compression configuration is applied automatically at backend startup; historical compression and storage cleanup can take additional time and disk I/O. Existing custom compression policies are preserved. Use the updated self-host scripts for the MongoDB recovery improvements.

## 26.10.2 — 2026-10-22

### Metrics ingestion and load generators

- Replace the Go PostgreSQL proxy with a Rust implementation that reduces CPU use in ingestion benchmarks and keeps multipart metric batches atomic, including when requests are canceled or connections fail.
- Enable zstd compression by default for JMeter and k6 metrics, with gzip fallback. JMeter retains compressed queued batches and compact metadata to reduce memory use while waiting for uploads.
- Update the load-generator engine to **2026.10.21** and the JMeter TimescaleDB listener to **1.1.5**.

### Scenarios and storage reporting

- Reject missing or disabled workload references before saving a scenario and show actionable validation errors. Preserve synthetic-monitoring intervals and think-time settings when editing other fields.
- Include continuous aggregates, ordinary tables, indexes and database overhead in storage reporting for a more complete view of disk usage.

### Upgrading

- Finish active tests and run **./full_backup.sh** before upgrading. Update the backend, proxy and load generators together during a maintenance window.
- Updated self-host launchers target **MongoDB 9.0.4** and stage supported standalone installations through MongoDB 8.3.9 and feature compatibility version (FCV) 8.3 when needed. Migration 17 also prepares FCV 8.3. Existing upgraded databases remain at FCV 8.3; enabling FCV 9 is a separate, explicit step after validation. Explicit MongoDB version pins are respected.
- For an older self-host bundle, after taking a backup, use `git pull --ff-only && ./upgrade.sh --no-bundle-update` so the updated launcher performs the upgrade. Use the launchers rather than direct Docker Compose commands. Replica sets and sharded deployments require a separately planned upgrade. See the [MongoDB upgrade and recovery instructions](https://github.com/Breaking-IT/breaktest-selfhost/blob/main/README.md) before upgrading; changing an image tag alone is not a safe database rollback.
- Custom clients sending zstd metric batches must use a window of at most **256 KiB**, or use gzip. The bundled JMeter and k6 clients already meet this limit.

## 26.10.1 — 2026-10-16

### Runtime updates

- Update the BreakTest engine in load generators from **2026.10.06** to **2026.10.16**.
- Update the self-host bundle to **Grafana 13.2.4** and **Traefik 3.7.15**.
- Reduce backend and load-generator container layer overhead while retaining non-root execution and writable test and cache directories.

### Upgrading

- Finish active tests and run **./full_backup.sh** before **./upgrade.sh**. Update load generators to use the new BreakTest engine.
- No new database migrations or configuration changes are required by this release.

## 26.10.0 — 2026-10-13

### Scheduled tests

- Schedule scenarios once or daily, weekly and monthly in a selected time zone. Preview upcoming runs, run a schedule immediately, and inspect its history from Setup → Schedules or create a schedule from the Console.
- Configure overlap and busy-generator policies and send start, finish, failure and SLO notifications through existing notification channels. Completion emails include run metrics, SLO results and transaction summaries.
- Scheduled starts recheck the owner's access and license. Runs beyond the lateness allowance are recorded as missed instead of starting a backlog after an outage. The default allowance is 15 minutes.

### BreakTest scenarios and reusable profiles

- Import scenarios and profiles from sectioned BreakTest plans. Re-uploading a plan identifies unchanged items and offers overwrite or copy for changed items.
- Compose scenarios from ordered workload rows, including repeated use of a script with different load settings and profiles. Generated plans use the platform's scenarios and selected profiles while retaining the plan's Shared Profile.
- Create project profiles containing variables, CSV files with split/shuffle settings, and supporting files for BreakTest, JMeter and k6 scenarios. A scenario's own variables and files take precedence. The project default is preselected only for new scenarios; existing scenarios without a profile retain their behavior.
- Preserve profile references during file updates, scenario copies and customer backup/restore, and show the profile used in the Console and test summary.

### Customer licensing and administration

- SuperAdmins can choose the installation license or a customer's own breaktest.io license for customer users, and set customer limits for virtual users, generators, daily test starts and synthetic-monitoring runs. Customer Admins can manage their customer's license when required.
- Grant test-day budgets with optional UTC availability dates. The first accepted load test opens a 24-hour window; later starts in that window do not consume another day. Synthetic monitoring has a separate allowance. Existing customers default to the installation license, with no new provider caps until configured.
- Keep login, existing-customer access, results and test preparation available when licensing is restricted. Starting tests and monitors still requires authorization; without service-provider entitlement, only the default customer can run tests. Interactive SuperAdmin starts use installation limits and bypass customer budgets.
- Improve customer settings and usage displays. Prevent repeated customer/external-database form submissions, trim new customer names and display creation failures.

### Load generators and ingestion

- Select cloud regions on a world map with provider markers, a dropdown fallback and improved touch scrolling. Guide users through region and compute selection in generator setup.
- Update load generators to BreakTest 2026.10.06 and Java 27. Image builds download custom k6 release `breakingit-20261013T131608Z` for Linux amd64 or arm64; local k6 binaries are no longer required to build images.
- Reduce PostgreSQL ingestion overhead with an optimized gzip decoder and larger COPY chunks. Strip debugging information from the pg-proxy container binary.

### Platform diagnostics

- Add an operator-only Grafana dashboard for backend traces, API latency, database operations and test-start diagnostics in deployments with Tempo configured. Repository Compose deployments can enable it with `OPENTELEMETRY_ENABLED=true`; the self-host bundle does not include a Tempo service.

### Upgrade requirements and limitations

- Finish active tests and run **./full_backup.sh** before **./upgrade.sh**. Upgrade the backend and load generators together for sectioned plans and profiles; sectioned plans require BreakTest 2026.09.30 or newer.
- The bundle updates TimescaleDB from **2.30.1 to 2.30.2**, remaining on **PostgreSQL 18**, and Grafana to **13.2.3**. Startup migrations update shared/template and internal customer TimescaleDB extensions. Back up databases before allowing these migrations to run.
- Custom image builds need access to **https://www.breakingit.nl/files/** for runtime downloads, including k6. Pulling published images does not require downloading these binaries separately.
- Sequential workloads execute independently on each generator, without a cross-generator barrier. Expression-based thread counts are not divided across generators, and virtual-user accounting sums workload rows even when they execute sequentially.
- For existing repository deployments with tracing enabled, restart Tempo and Grafana to load the updated tracing configuration. The dashboard is for platform operators and is not provisioned into customer organizations.

## 26.9.9 — 2026-09-27

### Synthetic monitoring

- Support BreakTest/JMeter scenario archives with their main plan and supporting files. Fix legacy ZIP-based JMX downloads that failed with UTF-8 decoding errors, and reject missing or invalid main files with clearer errors.
- Pick up updated file selections on the next dispatch and refresh generated plans after interval, duration, thread-group, DNS override or custom-variable changes. Restore missing dependencies and remove obsolete cached files when switching selections.
- Apply synthetic-monitoring duration limits, metrics listeners and DNS overrides to archived plans.

### Backup and restore

- Back up up to **100 selected tests** in one ZIP and restore them into the selected project. Existing single-test archives remain supported. Progress now reports exported data volume and separate archive/download progress.
- Validate restore archive paths, test folders and metric tables before extraction, and stream metrics directly into PostgreSQL without executing archive-supplied paths. Restrict job status, results and downloads to the initiating editor/admin and customer.
- Report metric export, import and finalization failures instead of silently reporting success. Failed metric imports roll back per test; if a multi-test restore stops, its status identifies completed tests and the failed test number. Earlier completed tests remain restored.
- Preserve the original test when its ID already exists in another customer or project by creating a new test ID and remapping imported metrics. Repeated restores replace aggregate rows instead of duplicating them.
- Stream restore uploads to disk. Restores accept at most **100 tests**, **1,200 ZIP entries**, and **10 GiB** each for the uploaded archive and its expanded ZIP entries. Archives still need to match the target metrics schema.

### Cloud generator setup and self-hosting

- Simplify provider selection and use compact themed dropdowns with aligned CPU, memory and price columns. Sort by clicking price headers, show spot discounts including Azure, and retain selected unit prices and the total hourly estimate for all generators.
- Reduce steady-state MongoDB health checks from every **10 seconds to 60 seconds**, while checking every **5 seconds during startup** and using **3 failure retries**. This reduces mongosh launches by roughly 83%; unhealthy detection takes longer.

### Upgrade requirements

- Finish active tests and run **./full_backup.sh** before **./upgrade.sh**. Upgrade the backend and load-generator containers together to receive archive support and settings-based cache refresh; recreate containers to apply the health-check changes.
- This release adds no database schema migrations. Metrics imports are transactional per test, but metadata updates and subsequent finalization are not one distributed transaction. Inspect failed restore status before retrying a partially completed archive.
- Synthetic-monitoring intervals still do not start overlapping runs on the same generator. A run that lasts longer than its interval can delay the next execution.

## 26.9.8 — 2026-09-26

### Scenario editing and runtime updates

- Add a guided k6 scenario editor with executor selection, stages, validation and exported action-function selection. Raw options remain available for JavaScript expressions and unsupported configurations. Correct combined load-profile chart stacking and preserve script comments and strings when locating the options to replace.
- Update the bundled BreakTest engine to **2026.09.25**, refresh the Linux k6 binaries and include metrics listener **1.1.4**. Use native BreakTest transaction metadata to associate samplers with their immediate transaction while preserving sampler labels; Apache JMeter retains its legacy handling.
- Support random-arrival flags and fractional durations in open-model schedule editing and distribution. Use zero-rate phases for distributed startup offsets, and keep closed-model execution mode synchronized with the selected scenario profile.
- Enable error screenshots by default for newly created browser performance and synthetic-monitoring scenarios. Existing settings and explicit opt-outs are preserved.

### Reliability and live dashboards

- Validate uploaded test plans before creating runs or provisioning load generators, with actionable errors for unreadable files, invalid JMX and missing archive entrypoints. Correct scenario references when replacing plain JMX files with bundles or back again, preserving workload and CSV settings.
- Reset the console after failed starts so another attempt or another live run can be opened. Remove failed-run URLs, including failures on runs opened from a link.
- Fix gaps, oversized initial bars and stale totals in live error charts. Keep sparse bars moving smoothly, preserve animations when values are unchanged, and constrain brush selections to the visible time range.
- Refresh the notification badge on user activity at most hourly, and update it immediately after notification changes without allowing older requests to restore a stale count. The launch button responds to interaction without continuous idle animation.
- Show actionable guidance when AWS lacks capacity for the selected instance type or region.

### Database maintenance and self-hosting

- Preserve synthetic-monitoring aggregate refresh jobs across backend restarts and scenario updates. Add background checks for missing or stale aggregates, failed maintenance jobs, index issues and compression backlog.
- Restore eligible missing refresh and compression policies. Refresh skipped synthetic-monitoring history automatically only when its span is at most one day; larger gaps, missing schema definitions and index repairs require operator maintenance. Existing paused jobs are preserved.
- Add a SuperAdmin-only **GET /api/admin/database-health** endpoint for the latest maintenance reports. Checks run after startup by default; **DATABASE_HEALTH_ENABLED=false** disables reconciliation and **DATABASE_HEALTH_INTERVAL_SECONDS** enables periodic checks (default **0**, startup only).
- Enable compression for eligible frontend and API text responses in self-host deployments. Keep frontend routing available during backend restarts by defining each router's compression middleware on its own container.
- Fix self-host configuration helper compatibility with macOS Bash 3.2.

### Upgrade requirements

- Finish active tests and run **./full_backup.sh** before **./upgrade.sh**. Recreate the application and load-generator containers through the normal upgrade process to receive the runtime and routing changes.
- This release adds no database schema migrations. Background reconciliation can restore maintenance policies and refresh small historical gaps; inspect database-health reports after upgrading. Larger historical gaps are reported and are not automatically backfilled.

## 26.9.7 — 2026-09-23

### Load-generator updates

- Update the bundled k6 fork to the build based on k6 2.3.0 and the BreakTest runtime to 2026.09.23.
- Retain Chromium 149 for browser tests after repeated ARM64 benchmarks showed substantially higher memory and CPU use with Chromium 152.

### Metrics ingestion improvements

- Reuse gzip decompression buffers after successful ingestion requests to reduce allocation overhead.
- Keep tenant database connections warm between traffic bursts and expire idle tenant pools independently. Active requests and requests waiting for a connection keep their pool available; health checks no longer keep idle pools alive.

### Configuration and upgrade

- Add **PG_PROXY_POOL_IDLE_SEC**, defaulting to **300 seconds**, to control tenant pool retention. Longer retention keeps connections warm but retains idle database connections longer. Existing connection limits are unchanged.
- Finish active tests and run **./full_backup.sh** before **./upgrade.sh**. This release introduces no database schema migrations.

## 26.9.6 — 2026-09-21

### Dashboard improvements

- Reduce repeated chart rendering and legend calculations by merging incoming data and statistics incrementally. Offscreen charts and hidden tabs pause rendering, then catch up without replaying old animations.
- Keep live line charts moving smoothly up to 50,000 points per panel. Automatic resolution changes from 1 second to 2 seconds after ten minutes, while respecting manual selection protection.
- Create custom panels directly from the live-test and test-summary toolbars using the compact **+ Panel** button.

### Accuracy and reliability fixes

- Preserve missing response-time measurements as missing in comparison charts, tables, copied statistics and exported reports. Averages exclude missing samples while retaining genuine zero measurements, including at coarser chart resolutions.
- Isolate WebSocket sends per load generator so a slow connection does not block healthy peers. Allow large independent testware transfers, apply a 30-second delivery timeout, and keep generator health checks from exhausting dashboard database workers.
- Keep realtime database reads off the event loop and prevent delayed refreshes from overwriting newer dashboard metadata.
- Stagger supported JMeter open-model even-arrival schedules across load generators to reduce synchronized starts.
- Show script/data preparation completion separately from generator readiness, and report test-only generator cleanup while result finalization and cleanup run concurrently.

### Release and upgrade experience

- SuperAdmins receive daily notifications when a newer stable release is available, including available changes since the installed version and upgrade instructions. Updates are not installed automatically. Set **BREAKTEST_RELEASE_CHECK_ENABLED=false** to disable the check.
- Publish version-specific changelogs with each new bundle. Release history starts with this release; notes for older releases are not reconstructed.
- Warn before an upgrade interrupts active load generators or unfinished tests started within the last two hours. Older unfinished records alone no longer trigger warnings. Uncertain active generator reports still require confirmation.
- Accept **y**, **Y** and **yes** (case-insensitive) for upgrade confirmation. Unattended upgrades must explicitly set **BT_UPGRADE_ASSUME_YES=1** to accept interruption when warned; otherwise an unanswered warning cancels the upgrade.

### Upgrade requirements

- Schedule a maintenance window, finish or deliberately stop active tests, and run **./full_backup.sh** before **./upgrade.sh**. Preserve configuration and a database backup for recovery.
- The bundled TimescaleDB image and internal database extension migrations advance to **2.30.1**. Allow startup migrations to complete and verify database/backend health after container recreation. Restoring an older application image alone does not reverse database extension upgrades.
- Integrations consuming comparison statistics or named response-time series must accept **null** for missing measurements. Count and rate defaults are unchanged.
- Frontend application and tooling dependencies are updated. Unchanged application images retain their existing version pins in the bundle.
