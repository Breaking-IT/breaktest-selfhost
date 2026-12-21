# Upgrade worker

Run `./upgrade.sh` from the installation directory. The launcher uses the
pinned v26.12.3 bundle to run `auto.py` against MongoDB and TimescaleDB. It
copies results and monitoring data to BreakTest DB and records verification
in MongoDB. Keep this directory available until the upgrade finishes.

If the launcher reports a pending copy, check the results-migration
container logs and run `./upgrade.sh` again after the copy completes.
The launcher checks the copy before it moves metadata and files to SQLite.

See [the upgrade instructions](../README.md#move-from-mongodb-to-the-embedded-store).
