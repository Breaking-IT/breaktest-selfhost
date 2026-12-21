"""Source connections for the automatic upgrade worker."""
from urllib.parse import quote

import psycopg2.extensions


def mongo_uri(env):
    if env.get('RUST_API_MONGO_URI'):
        return env['RUST_API_MONGO_URI']
    return 'mongodb://{}:{}@mongodb:27017/?authSource=admin'.format(
        quote(env['MONGO_INITDB_ROOT_USERNAME'], safe=''),
        quote(env['MONGO_INITDB_ROOT_PASSWORD'], safe=''))


def source_dsn(config, env, *, writable=False):
    # Same customer/admin connection precedence as application backup/export.
    def setting(key, variable, default=''):
        return config.get(key) or env.get(variable) or default
    return psycopg2.extensions.make_dsn(
        host=setting('host', 'POSTGRES_HOST', 'timescaledb'),
        port=setting('port', 'POSTGRES_PORT', '5432'),
        user=setting('admin_user', 'POSTGRES_USER'),
        password=setting('admin_password', 'POSTGRES_PASSWORD'),
        dbname=config['database'],
        sslmode=env.get('PG_SSLMODE', 'prefer'),
        connect_timeout=10,
        options='-c default_transaction_read_only=off' if writable else '-c default_transaction_read_only=on')
