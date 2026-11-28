"""Automatic copy of TimescaleDB results to BreakTest DB.

Runs as the results-migration service on installations that still have TimescaleDB.
It uses the verified copier (copy_customer.py, copy_monitoring.py) without Docker:
the private encoding store is a local breaktest-db process in this same image.

For every customer with a TimescaleDB database it:
1. switches the customer to BreakTest DB, so new tests stop adding TimescaleDB data;
2. copies each finished test, verifies it and makes it readable from BreakTest DB;
3. moves Synthetic Monitoring: it pauses the customer's monitors just before an
   hour boundary, copies the finished hours and switches reads and new runs to
   BreakTest DB, then resumes the monitors.

TimescaleDB is only read. Progress is kept in MongoDB (config._id=results_migration),
so a restart resumes where it stopped. After everything is copied it checks hourly
for tests that were still running when it started.
"""
import contextlib
import datetime as dt
from contextlib import closing
import fcntl
import os
import shutil
import signal
import sys
import threading
import time
import traceback
from pathlib import Path
from types import SimpleNamespace

MONITORING_TOOLS = os.environ.get('BREAKTEST_MONITORING_TOOLS', '/usr/lib/breaktest/monitoring')
sys.path.insert(0, MONITORING_TOOLS)
os.environ.setdefault('MIGRATION_STAGING', 'process')
os.environ.setdefault('BREAKTEST_DB_BINARY', '/usr/local/bin/breaktest-db')

import psycopg2  # noqa: E402
from bson import ObjectId  # noqa: E402
from pymongo import MongoClient  # noqa: E402

import copy_customer  # noqa: E402
from selfhost import mongo_uri, source_dsn  # noqa: E402

PROGRESS_ID = 'results_migration'
DETAILS = 'results_migration_tests'
ROOT = Path(os.environ.get('MIGRATION_MAIN_ROOT', '/data'))
WORK = Path(os.environ.get('MIGRATION_WORK_ROOT', '/data/.results-migration'))
# Retrying a pass that failed on connectivity; a finished pass checks hourly.
RETRY_SECONDS = 300
IDLE_SECONDS = 3600
# The monitoring switch pauses monitors in the last minutes of an hour so the
# hour has closed, and every run has finished, by the time it activates.
PAUSE_FROM_MINUTE = int(os.environ.get('MIGRATION_PAUSE_FROM_MINUTE', '57'))
DRAIN_LIMIT_SECONDS = 1800
# The longest monitors are held back in one attempt: waiting for runs plus the copy.
PAUSE_LIMIT_SECONDS = int(os.environ.get('MIGRATION_MONITORING_PAUSE_LIMIT_SECONDS', '3600'))
# After this many attempts that could not finish within the pause, the switch is
# tried once a day instead of every hour.
MAX_MONITORING_ATTEMPTS = 4
DEFER_SECONDS = 86400
# The pause is a lease the backend honours only while it is current, so a
# migration that is killed cannot leave monitors paused.
LEASE_SECONDS = 300
RENEW_SECONDS = 60
PAUSE_FIELD = 'syntheticMonitoringMigrationPausedUntil'
# The end of one attempt's pause; renewal never extends the lease past it.
DEADLINE_FIELD = 'syntheticMonitoringMigrationPauseDeadline'
# How often free space and the pause deadline are checked while a copy runs.
GUARD_SECONDS = 2
# Bundle staging directories this service creates in the results volume.
STAGING_PREFIX = '.incoming-results-migration-'


def now():
    return dt.datetime.now(dt.timezone.utc)


def log(message):
    print(f'{now().isoformat(timespec="seconds")} {message}', flush=True)


def free_space_needed(total):
    """Keep room for the application: never fill the results disk with copies."""
    return max(5 * 1024 ** 3, total // 20)


class DiskLow(Exception):
    """Free space fell below the reserve while a copy ran; it is retried later."""


class PauseLimit(Exception):
    """The monitoring copy ran past the pause deadline; it is retried later."""


# Errors in the data are not retried by the same version. These ValueErrors mean
# something changed while the copy ran, so a later pass can succeed.
CONFLICTS = ('changed during', 'changed concurrently', 'changed before', 'disappeared during',
             'no longer finalized')


def failure_kind(exc):
    if isinstance(exc, DiskLow):
        return 'disk'
    if isinstance(exc, FileExistsError):
        return 'conflict'
    if isinstance(exc, ValueError):
        return 'conflict' if any(c in str(exc) for c in CONFLICTS) else 'permanent'
    return 'connectivity'


class Progress:
    """The status page reads these documents; they never hold customer data.

    The summary document holds counts only. Every left-out or failed test has its
    own document in results_migration_tests, so the summary stays small however
    many tests an installation has."""

    def __init__(self, db, pass_id=None):
        self.col = db.config
        self.tests = db[DETAILS]
        # Every detail written or confirmed in a pass carries its id, so details
        # of tests that were deleted since are found and removed.
        self.pass_id = pass_id or os.urandom(8).hex()

    def set(self, values):
        self.col.update_one({'_id': PROGRESS_ID}, {'$set': {**values, 'updated_at': now()}}, upsert=True)

    def customer(self, cid, values):
        self.set({f'customers.{cid}.{k}': v for k, v in values.items()})

    def get(self):
        return self.col.find_one({'_id': PROGRESS_ID}) or {}

    def test(self, cid, key, kind, values):
        self.tests.replace_one({'_id': key}, {'customer_id': cid, 'kind': kind, **values, 'at': now(),
                                              'pass': self.pass_id}, upsert=True)

    def keep_test(self, key):
        self.tests.update_one({'_id': key}, {'$set': {'pass': self.pass_id}})

    def forget_unseen(self, cid):
        self.tests.delete_many({'customer_id': cid, 'pass': {'$ne': self.pass_id}})

    def clear_test(self, key):
        self.tests.delete_one({'_id': key})

    def failures(self, cid):
        return {d['_id']: d for d in self.tests.find({'customer_id': cid, 'kind': 'failed'})}

    def outstanding(self):
        return self.tests.count_documents({'kind': 'failed'})


def disk():
    """A copy starts with twice the reserve free (needed_bytes), so it has room
    to work in; disk_guard stops it before free space falls below the reserve."""
    usage = shutil.disk_usage(ROOT)
    reserve = free_space_needed(usage.total)
    return {'free_bytes': usage.free, 'total_bytes': usage.total, 'reserve_bytes': reserve,
            'needed_bytes': 2 * reserve}


def room_to_start(space):
    return space['free_bytes'] >= space['needed_bytes']


@contextlib.contextmanager
def disk_guard(deadline=None):
    """Stop the running copy when free space falls below the reserve, or at the
    monotonic deadline.

    Live tests write to the same disk. The exception stops the copy in Python;
    the copier then stops and waits for the processes it writes through (the
    staging service, a segment writer) and removes its private files and a
    partial monitoring import, as reclaim_work does after a crash."""
    stop = threading.Event()
    main_thread = threading.main_thread().ident
    reason = []

    def watch():
        while not stop.wait(GUARD_SECONDS):
            space = disk()
            if space['free_bytes'] < space['reserve_bytes']:
                reason.append('disk')
            elif deadline is not None and time.monotonic() >= deadline:
                reason.append('deadline')
            else:
                continue
            signal.pthread_kill(main_thread, signal.SIGUSR1)
            return

    def low(*_):
        if reason and reason[0] == 'deadline':
            raise PauseLimit('the monitoring copy ran past the pause limit')
        raise DiskLow('free disk space fell below the reserve')
    previous = signal.signal(signal.SIGUSR1, low)
    watcher = threading.Thread(target=watch, daemon=True)
    watcher.start()
    try:
        yield
    finally:
        stop.set()
        watcher.join()
        signal.signal(signal.SIGUSR1, previous)


def clean_attempt(attempt, keep_failure):
    """Remove one attempt's private work files; a failure keeps only its error and log."""
    if not keep_failure:
        shutil.rmtree(attempt, ignore_errors=True)
        return
    for item in attempt.iterdir():
        if item.name in ('failed.json', 'service.log'):
            continue
        if item.is_dir():
            shutil.rmtree(item, ignore_errors=True)
        else:
            item.unlink(missing_ok=True)


def clean_attempts(key, keep_failure):
    for attempt in WORK.glob(key + '-*'):
        if attempt.is_dir():
            clean_attempt(attempt, keep_failure)


def reclaim_work():
    """Remove what an interrupted run left behind, before the disk is checked.

    Runs under the migration lock, so no copy of this service is using them:
    its private attempts and the bundle staging directories it publishes from."""
    for attempt in WORK.iterdir():
        if attempt.is_dir():
            clean_attempt(attempt, keep_failure=(attempt / 'failed.json').exists())
    for staging in ROOT.glob(STAGING_PREFIX + '*'):
        if staging.is_dir() and not staging.is_symlink():
            shutil.rmtree(staging, ignore_errors=True)


def reclaim_monitoring(db, cid):
    """Remove segments an interrupted monitoring import wrote but never published.

    Only for a customer whose monitoring has not moved yet: nothing else writes
    its catalog then. The catalog lock serializes with the service's readers."""
    from segments import catalog, initial, locked, sweep
    tenant = ROOT / '.monitoring' / cid
    if not (tenant / '.migration.lock').exists() or monitoring_moved(db, cid):
        return
    with locked(tenant, True):
        state = catalog(tenant) if (tenant / 'native.json').exists() else initial(cid)
        sweep(tenant, state)
        # The staging directory a catalog is published from.
        for stage in tenant.glob('tmp*'):
            if stage.is_dir() and not stage.is_symlink():
                shutil.rmtree(stage, ignore_errors=True)


def monitoring_moved(db, cid):
    customer = db.customers.find_one({'_id': ObjectId(cid)},
                                     {'syntheticMonitoringStorageBackend': 1, 'syntheticMonitoringMigratedAt': 1})
    return bool(customer and (customer.get('syntheticMonitoringMigratedAt')
                              or customer.get('syntheticMonitoringStorageBackend') == 'breaktest-db'))


def copy_tests(db, progress, cid, config, version):
    """Copy every finished TimescaleDB test of one customer.

    Returns 'stopped' when it stopped early (disk, connectivity), 'retry' when a
    test changed while it was copied and is tried again soon, else 'done'."""
    a = SimpleNamespace(main_url=os.environ['BREAKTEST_DB_URL'], main_root=ROOT, test=None,
                        copy_legacy_monitoring=True, enable_customer_selection=True,
                        reverify_existing=False, target_owner=None, staging_prefix=STAGING_PREFIX)
    failures = progress.failures(cid)
    counts = {'copied': 0, 'already_verified': 0, 'empty': 0, 'failed': 0, 'not_copied': 0, 'retry': 0,
              'never_copied': 0}
    for t in db.tests.find({'customer_id': cid}).sort('_id', 1):
        if t.get('resultsStorageBackend', 'timescaledb') != 'timescaledb':
            continue
        key = str(t['_id'])
        name = t.get('testName') or (t.get('scenario') or {}).get('name') or key
        if not copy_customer.copy_eligible(t):
            reason, may_change = copy_customer.skip_reason(t)
            counts['not_copied'] += 1
            # Its results stay only in TimescaleDB: the customer needs attention.
            if not may_change:
                counts['never_copied'] += 1
            progress.test(cid, key, 'left_out', {'name': name, 'reason': reason})
            continue
        record = db.results_storage_migrations.find_one({'_id': key}, {'state': 1, 'application_available': 1})
        if record and record.get('state') == 'verified' and record.get('application_available'):
            counts['already_verified'] += 1
            if key in failures:
                progress.clear_test(key)
            continue
        failure = failures.get(key)
        # A copy refused for a reason in the data is not retried by the same version.
        if failure and failure.get('permanent') and failure.get('version') == version:
            counts['failed'] += 1
            progress.keep_test(key)
            continue
        space = disk()
        if not room_to_start(space):
            progress.set({'state': 'waiting_for_disk', 'disk': space})
            log(f'{cid}: waiting for free disk space before copying more tests')
            progress.customer(cid, {'tests': counts})
            return 'stopped'
        progress.set({'state': 'running', 'current': {'customer_id': cid, 'test_id': key, 'test_name': name,
                                                      'started_at': now()}, 'disk': space})
        try:
            with disk_guard():
                result = copy_customer.copy_test(a, db, t, cid, config, version, WORK)
        except Exception as exc:
            kind = failure_kind(exc)
            clean_attempts(key, keep_failure=kind != 'disk')
            progress.customer(cid, {'tests': counts})
            if kind == 'disk':
                log(f'{cid}: stopped copying {key}: free disk space fell below the reserve')
                progress.set({'state': 'waiting_for_disk', 'disk': disk()})
                return 'stopped'
            message = copy_customer.failure_message(exc)
            log(f'{key}: {message}')
            failures[key] = {'name': name, 'reason': message, 'permanent': kind == 'permanent',
                             'version': version}
            progress.test(cid, key, 'failed', failures[key])
            counts['failed'] += 1
            if kind == 'conflict':
                counts['retry'] += 1
            if kind == 'connectivity':
                # Stop this customer and retry later rather than fail every test.
                progress.customer(cid, {'tests': counts})
                return 'stopped'
            continue
        clean_attempts(key, keep_failure=False)
        progress.clear_test(key)
        failures.pop(key, None)
        counts[result] += 1
        progress.customer(cid, {'tests': counts})
    # Every current test was visited: details of tests deleted since go.
    progress.forget_unseen(cid)
    progress.customer(cid, {'tests': counts, 'tests_checked_at': now()})
    return 'retry' if counts['retry'] else 'done'


def unfinished_monitor_runs(db, cid, dsn):
    """Monitoring runs that may still write to TimescaleDB, as in check_monitoring_drained."""
    monitors = {'customer_id': {'$in': [cid, ObjectId(cid)]}, 'is_synthetic_monitoring': True}
    lifetimes = {str(m['_id']): m.get('duration') for m in db.scenarios.find(monitors, {'duration': 1})}
    count = 0
    with closing(psycopg2.connect(dsn)) as pg, pg.cursor() as cur:
        cur.execute("SELECT to_regclass('public.sm_runs') IS NOT NULL")
        if not cur.fetchone()[0]:
            return 0
        cur.execute('SELECT scenario_id,max(start_time),now() FROM sm_runs WHERE end_time IS NULL GROUP BY scenario_id')
        for sid, last, current in cur:
            duration = lifetimes.get(sid)
            lifetime = duration if isinstance(duration, int) and duration > 0 else 86400
            if (current - last).total_seconds() <= lifetime + 14400:
                count += 1
    return count


def source_clock(dsn):
    """The TimescaleDB clock, which also stamps sm_runs."""
    with closing(psycopg2.connect(dsn)) as pg, pg.cursor() as cur:
        cur.execute("SELECT to_regclass('public.sm_runs') IS NOT NULL, now()")
        return cur.fetchone()


def runs_since(dsn, moment):
    """Runs that started or ended at or after moment: their data may be missing
    from a copy that began then."""
    with closing(psycopg2.connect(dsn)) as pg, pg.cursor() as cur:
        cur.execute("SELECT to_regclass('public.sm_runs') IS NOT NULL")
        if not cur.fetchone()[0]:
            return 0
        cur.execute('SELECT count(*) FROM sm_runs WHERE start_time >= %s OR end_time >= %s', (moment, moment))
        return cur.fetchone()[0]


class Paused:
    """Holds a customer's new monitoring runs back with a renewable lease.

    The lease is set and renewed with the MongoDB clock, which the backend also
    compares against. Renewal only extends a lease that is still current: once it
    has lapsed, runs may have started, so the attempt can no longer switch."""

    def __init__(self, db, cid, limit=None):
        self.db, self.id = db, ObjectId(cid)
        self.limit = PAUSE_LIMIT_SECONDS if limit is None else limit
        self.stop = threading.Event()
        self.lapsed = threading.Event()

    def _until(self):
        # Never past the attempt's deadline, so a stalled migration resumes
        # monitors when its pause limit ends.
        return [{'$set': {PAUSE_FIELD: {'$min': [{'$add': ['$$NOW', LEASE_SECONDS * 1000]}, '$' + DEADLINE_FIELD]}}}]

    def current(self):
        return {'_id': self.id, '$expr': {'$gt': ['$' + PAUSE_FIELD, '$$NOW']}}

    def _renew(self):
        while not self.stop.wait(RENEW_SECONDS):
            try:
                if not self.db.customers.update_one(self.current(), self._until()).matched_count:
                    self.lapsed.set()
                    return
            except Exception:
                # The lease keeps running out on its own; the next renewal may succeed.
                continue

    def __enter__(self):
        self.db.customers.update_one({'_id': self.id}, [
            {'$set': {DEADLINE_FIELD: {'$add': ['$$NOW', int(self.limit * 1000)]}}}, *self._until()])
        self.thread = threading.Thread(target=self._renew, daemon=True)
        self.thread.start()
        return self

    def held(self):
        return not self.lapsed.is_set()

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join()
        self.db.customers.update_one({'_id': self.id}, {'$unset': {PAUSE_FIELD: '', DEADLINE_FIELD: ''}})


def pause_from_minute(attempts):
    """Each switch that missed the hour because a run crossed it starts 10 minutes
    earlier the next time, so a monitor that runs over the hour cannot block it."""
    return max(PAUSE_FROM_MINUTE - 10 * attempts, 30)


def missed(progress, cid, attempts, message):
    """Record an attempt that could not switch within its pause. After a few, the
    switch is tried once a day so monitors are not paused every hour."""
    attempts += 1
    values = {'monitoring_missed_hours': attempts}
    if attempts >= MAX_MONITORING_ATTEMPTS:
        retry = now() + dt.timedelta(seconds=DEFER_SECONDS)
        values['monitoring_retry_at'] = retry
        values['monitoring'] = {'state': 'deferred', 'at': now(), 'message': (
            f'{message}. The automatic pause is limited to {PAUSE_LIMIT_SECONDS // 60} minutes and runs '
            f'from minute {pause_from_minute(attempts)}; it is tried again {retry:%Y-%m-%d %H:%M} UTC. '
            'Shorter monitors, disabling long monitors for an hour, or a higher '
            'MIGRATION_MONITORING_PAUSE_LIMIT_SECONDS let it finish.')}
        progress.customer(cid, values)
        return 'attention'
    values['monitoring'] = {'state': 'waiting_for_runs', 'at': now(), 'message': message + '; trying again in a later hour'}
    progress.customer(cid, values)
    return 'waiting'


def migrate_monitoring(db, progress, cid, dsn):
    """Move one customer's Synthetic Monitoring to BreakTest DB.

    Returns 'done', 'waiting' (retried soon) or 'attention' (retried in a day)."""
    state = progress.get().get('customers', {}).get(cid, {})
    # Done once: an administrator who switches back keeps that choice.
    if monitoring_moved(db, cid):
        progress.customer(cid, {'monitoring': {'state': 'done', 'at': state.get('monitoring', {}).get('at') or now()}})
        return 'done'
    retry_at = state.get('monitoring_retry_at')
    if retry_at and retry_at.replace(tzinfo=dt.timezone.utc) > now():
        return 'attention'
    root = str(ROOT)
    attempts = state.get('monitoring_missed_hours', 0)
    customer = db.customers.find_one({'_id': ObjectId(cid)}, {'syntheticMonitoringEnabled': 1})
    running = customer.get('syntheticMonitoringEnabled') and db.scenarios.find_one(
        {'customer_id': {'$in': [cid, ObjectId(cid)]}, 'is_synthetic_monitoring': True, 'enabled': True}, {'_id': 1})
    deadline = time.monotonic() + PAUSE_LIMIT_SECONDS
    # Without running monitors nothing writes, so the switch needs no hour boundary.
    # New runs are still held back while it copies, so none is missed.
    if not running:
        with Paused(db, cid) as pause:
            return activate_monitoring(db, progress, cid, dsn, root, pause, deadline, attempts)
    lead = pause_from_minute(attempts)
    if now().minute < lead:
        progress.customer(cid, {'monitoring': {
            'state': 'waiting_for_hour', 'at': now(),
            'message': f'Switches in the last minutes of the hour (from minute {lead})'}})
        start = now().replace(minute=lead, second=0, microsecond=0)
        while now() < start:
            time.sleep(min(60, max(1, (start - now()).total_seconds())))
    log(f'{cid}: pausing monitors to switch Synthetic Monitoring to BreakTest DB')
    hour = now().replace(minute=0, second=0, microsecond=0)
    deadline = time.monotonic() + PAUSE_LIMIT_SECONDS
    with Paused(db, cid) as pause:
        progress.customer(cid, {'monitoring': {'state': 'paused', 'paused_at': now()}})
        started = time.monotonic()
        while unfinished_monitor_runs(db, cid, dsn):
            if time.monotonic() - started > min(DRAIN_LIMIT_SECONDS, PAUSE_LIMIT_SECONDS):
                return missed(progress, cid, attempts, 'Monitoring runs did not finish while monitors were paused')
            time.sleep(10)
        boundary = hour + dt.timedelta(hours=1)
        if now() >= boundary:
            # A run wrote into the new hour, which has not closed: start earlier next time.
            return missed(progress, cid, attempts, 'A monitoring run continued past the hour')
        if time.monotonic() + (boundary - now()).total_seconds() + 5 >= deadline:
            return missed(progress, cid, attempts, 'The pause limit ends before the hour closes')
        # Every TimescaleDB write is now in a closed hour once the next one starts.
        while now() < boundary + dt.timedelta(seconds=5):
            time.sleep(min(10, max(1, (boundary - now()).total_seconds() + 5)))
        return activate_monitoring(db, progress, cid, dsn, root, pause, deadline, attempts)


def activate_monitoring(db, progress, cid, dsn, root, pause, deadline, attempts):
    """Copy the finished hours and select BreakTest DB for reads and new runs.

    Called with new runs held back. A run that started or ended once the copy
    began may be missing from it, so the switch then waits for a later attempt."""
    import copy_monitoring
    if unfinished_monitor_runs(db, cid, dsn):
        progress.customer(cid, {'monitoring': {
            'state': 'waiting_for_runs', 'at': now(),
            'message': 'A monitoring run in TimescaleDB has not finished yet'}})
        return 'waiting'
    space = disk()
    if not room_to_start(space):
        progress.set({'disk': space})
        progress.customer(cid, {'monitoring': {'state': 'waiting_for_disk', 'at': now()}})
        return 'waiting'
    _, began = source_clock(dsn)
    log(f'{cid}: copying Synthetic Monitoring history')
    progress.customer(cid, {'monitoring': {'state': 'copying', 'at': now()}})
    try:
        with disk_guard(deadline):
            copy_monitoring.copy(dsn, cid, root)
    except DiskLow:
        progress.set({'disk': disk()})
        progress.customer(cid, {'monitoring': {'state': 'waiting_for_disk', 'at': now()}})
        return 'waiting'
    except PauseLimit:
        return missed(progress, cid, attempts, 'Copying the monitoring history took longer than the pause allows')
    info = copy_customer.post(os.environ['BREAKTEST_DB_URL'], f'/monitoring/{cid}/initialize', {},
                              os.environ['BREAKTEST_DB_ADMIN_TOKEN'])
    cutoff = info.get('cutoff')
    if cutoff and dt.datetime.fromisoformat(cutoff) > now():
        progress.customer(cid, {'monitoring': {'state': 'waiting_for_hour', 'at': now(),
                                               'message': 'The last copied hour had not closed yet'}})
        return 'waiting'
    if unfinished_monitor_runs(db, cid, dsn) or runs_since(dsn, began):
        progress.customer(cid, {'monitoring': {
            'state': 'waiting_for_runs', 'at': now(),
            'message': 'A monitoring run started during the copy; trying again later'}})
        return 'waiting'
    # One update selects BreakTest DB, records that it moved and lifts the pause,
    # and only while the pause has held without a gap: otherwise a run may have
    # started in TimescaleDB after the checks above.
    switched = pause.held() and db.customers.update_one(
        pause.current(),
        {'$set': {'syntheticMonitoringStorageBackend': 'breaktest-db', 'syntheticMonitoringMigratedAt': now()},
         '$unset': {PAUSE_FIELD: ''}}).matched_count
    if not switched:
        # The lease lapsed or reached the attempt's deadline.
        return missed(progress, cid, attempts, 'The pause ended before the switch')
    log(f'{cid}: Synthetic Monitoring now uses BreakTest DB')
    progress.customer(cid, {'monitoring': {'state': 'done', 'at': now()}})
    return 'done'


def resume_paused(db):
    """A restart during the monitoring switch must never leave monitors paused.

    The older flag is removed too; the backend no longer reads it."""
    db.customers.update_many({PAUSE_FIELD: {'$exists': True}}, {'$unset': {PAUSE_FIELD: '', DEADLINE_FIELD: ''}})
    db.customers.update_many({'syntheticMonitoringMigrationPaused': {'$exists': True}},
                             {'$unset': {'syntheticMonitoringMigrationPaused': ''}})


def switch_new_tests(db, progress, customers):
    """Send every customer's new tests to BreakTest DB before any history is copied.

    Each customer is switched once: the choice and its marker are one update of
    the customer, so an administrator who switches back later keeps that choice."""
    for cid, name in customers:
        progress.customer(cid, {'name': name})
        switched = db.customers.update_one(
            {'_id': ObjectId(cid), 'resultsMigrationSwitchedAt': {'$exists': False}},
            {'$set': {'resultsStorageBackend': 'breaktest-db', 'resultsMigrationSwitchedAt': now()}})
        if switched.modified_count:
            log(f'{cid}: new tests now use BreakTest DB')


def run_pass(db, progress, version):
    """One pass over every customer. Returns the overall state."""
    url, token = os.environ['BREAKTEST_DB_URL'], os.environ['BREAKTEST_DB_ADMIN_TOKEN']
    health = copy_customer.post(url, '/health', {}, token)
    if not health.get('retained_timescaledb_v1'):
        raise ValueError('BreakTest DB must be upgraded before results can be copied')
    reclaim_work()
    try:
        copy_customer.recover_publications(db, url, ROOT)
    except Exception as exc:
        log(f'Could not finish an interrupted publication: {copy_customer.failure_message(exc)}')
    configured = [ObjectId(c) for c in db.timescaledb.distinct('customer_id') if ObjectId.is_valid(c)]
    customers = [(str(c['_id']), c.get('name', '')) for c in
                 db.customers.find({'_id': {'$in': configured}}, {'name': 1}).sort('_id', 1)]
    progress.set({'state': 'running', 'started_at': now(), 'version': version,
                  'customer_count': len(customers), 'disk': disk(), 'message': None})
    switch_new_tests(db, progress, customers)
    # done: nothing left; attention: only failures a retry by this version cannot fix;
    # waiting: something is retried soon (disk, connectivity, monitoring hour).
    overall = 'done'
    for cid, name in customers:
        configs = list(db.timescaledb.find({'customer_id': cid}))
        if len(configs) != 1:
            progress.customer(cid, {'state': 'blocked',
                                    'message': 'The customer has more than one TimescaleDB database'})
            overall = 'attention' if overall == 'done' else overall
            continue
        config = configs[0]
        dsn = source_dsn(config, os.environ)
        os.environ['MIGRATION_PG_DSN'] = dsn
        progress.customer(cid, {'state': 'copying'})
        try:
            reclaim_monitoring(db, cid)
        except Exception as exc:
            log(f'{cid}: could not remove an interrupted monitoring import: {copy_customer.failure_message(exc)}')
        tests = copy_tests(db, progress, cid, config, version)
        if tests == 'stopped':
            # Disk or connectivity: the other customers still get their turn.
            progress.customer(cid, {'state': 'waiting'})
            overall = 'waiting'
            continue
        try:
            monitoring = migrate_monitoring(db, progress, cid, dsn)
        except Exception as exc:
            message = copy_customer.failure_message(exc)
            log(f'{cid}: Synthetic Monitoring: {message}')
            progress.customer(cid, {'monitoring': {'state': 'failed', 'message': message, 'at': now()}})
            monitoring = 'waiting'
        counts = progress.get().get('customers', {}).get(cid, {}).get('tests', {})
        failed = counts.get('failed', 0) + counts.get('never_copied', 0)
        # A test that changed while it was copied, or monitoring that switches in a
        # later hour, is retried soon; refused tests and a deferred switch wait.
        if tests == 'retry' or monitoring == 'waiting':
            progress.customer(cid, {'state': 'waiting'})
            overall = 'waiting'
        elif failed or monitoring == 'attention':
            progress.customer(cid, {'state': 'attention'})
            overall = 'attention' if overall == 'done' else overall
        else:
            progress.customer(cid, {'state': 'done'})
    progress.set({'state': overall, 'finished_at': now(), 'current': None})
    return overall


def main():
    for key in ('BREAKTEST_DB_URL', 'BREAKTEST_DB_ADMIN_TOKEN'):
        if not os.environ.get(key):
            raise SystemExit(f'{key} is required')
    # A stop runs the cleanup in finally blocks, which resumes paused monitors.
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    WORK.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(WORK, 0o700)
    version = os.environ.get('BREAKTEST_VERSION', 'unknown')
    os.environ['MIGRATION_MONITORING_PG_DSN'] = source_dsn({'database': 'breaktest_monitoring'}, os.environ)
    with (WORK / '.migration.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        while True:
            wait = IDLE_SECONDS
            try:
                with MongoClient(mongo_uri(os.environ), serverSelectionTimeoutMS=10000) as client:
                    db = client[os.environ.get('MONGO_DATABASE', 'breakingit')]
                    progress = Progress(db)
                    db[DETAILS].create_index([('customer_id', 1), ('kind', 1), ('_id', 1)])
                    db[DETAILS].create_index([('customer_id', 1), ('pass', 1)])
                    resume_paused(db)
                    # Only temporary conditions are retried soon; refused tests wait for a new release.
                    if run_pass(db, progress, version) == 'waiting':
                        wait = RETRY_SECONDS
            except Exception as exc:
                message = copy_customer.failure_message(exc)
                log(f'Results migration pass failed: {message}')
                if os.environ.get('MIGRATION_DEBUG') == '1':
                    traceback.print_exc()
                try:
                    with MongoClient(mongo_uri(os.environ), serverSelectionTimeoutMS=10000) as client:
                        Progress(client[os.environ.get('MONGO_DATABASE', 'breakingit')]).set(
                            {'state': 'retrying', 'message': message})
                except Exception:
                    pass
                wait = RETRY_SECONDS
            time.sleep(wait)


if __name__ == '__main__':
    main()
