"""Rebuild the demo database from the SQL files in database/.

Runs schema.sql, seed.sql and triggers.sql in that order: the same order
the README describes and docker-compose uses. Dropping and recreating the
tables also drops their triggers, so seed data loads before the trip-date
trigger exists.

Used by the /api/demo/reset endpoint, and can be run by hand:

    python demo_reset.py            # uses the MOVERS_DB_* settings from the environment / .env
"""

import os

SQL_FILES = ("schema.sql", "seed.sql", "triggers.sql")


def find_sql_dir():
    """database/ sits next to app.py in the Docker image and one level up in the repo."""
    here = os.path.dirname(os.path.abspath(__file__))
    for candidate in (os.path.join(here, "database"), os.path.join(here, "..", "database")):
        if os.path.isfile(os.path.join(candidate, "schema.sql")):
            return os.path.normpath(candidate)
    raise FileNotFoundError("Could not find the database/ folder with schema.sql")


def split_sql(text):
    """Split a MySQL script into statements, honouring DELIMITER changes.

    The mysql CLI understands DELIMITER but database drivers don't, so the
    trigger file needs this. Statements in these files always end at the
    end of a line, which keeps the parser simple.
    """
    statements = []
    buffer = []
    delimiter = ";"
    for line in text.splitlines():
        stripped = line.strip()
        if not buffer and (not stripped or stripped.startswith("--")):
            continue
        if stripped.upper().startswith("DELIMITER "):
            delimiter = stripped.split(None, 1)[1]
            continue
        if stripped.endswith(delimiter):
            buffer.append(line.rstrip()[: -len(delimiter)])
            statement = "\n".join(buffer).strip()
            if statement:
                statements.append(statement)
            buffer = []
        else:
            buffer.append(line)
    if "\n".join(buffer).strip():
        statements.append("\n".join(buffer).strip())
    return statements


def check_trigger_permission(cursor):
    """Fail before anything is dropped if this account can't create triggers.

    Without this, a reset could reload the data but then fail on triggers.sql,
    leaving a database with none of its business rules.
    """
    cursor.execute("CREATE DATABASE IF NOT EXISTS movers_transport")
    cursor.execute("DROP TABLE IF EXISTS movers_transport._reset_probe")
    cursor.execute("CREATE TABLE movers_transport._reset_probe (id INT PRIMARY KEY)")
    try:
        cursor.execute(
            "CREATE TRIGGER movers_transport._reset_probe_trigger "
            "BEFORE INSERT ON movers_transport._reset_probe FOR EACH ROW SET NEW.id = NEW.id"
        )
    except Exception as exc:
        raise RuntimeError(
            "This MySQL account can't create triggers, so the reset was cancelled and "
            "nothing was changed. Turn on log_bin_trust_function_creators for the server "
            f"(original error: {exc})"
        ) from exc
    finally:
        cursor.execute("DROP TABLE IF EXISTS movers_transport._reset_probe")


def reset_database(connect):
    """Run all SQL files using connect(), a function that returns a connection
    that isn't tied to one database (schema.sql creates the database itself)."""
    sql_dir = find_sql_dir()
    conn = connect()
    try:
        with conn.cursor() as cursor:
            # Stop two resets (for example the nightly job and someone pressing the button) from overlapping.
            cursor.execute("SELECT GET_LOCK('movers_demo_reset', 0)")
            if cursor.fetchone()[0] != 1:
                raise RuntimeError("A reset is already running.")
            try:
                check_trigger_permission(cursor)
                count = 0
                for name in SQL_FILES:
                    with open(os.path.join(sql_dir, name), encoding="utf-8") as handle:
                        for statement in split_sql(handle.read()):
                            cursor.execute(statement)
                            if cursor.with_rows:
                                cursor.fetchall()
                            count += 1
                conn.commit()
                return count
            finally:
                cursor.execute("SELECT RELEASE_LOCK('movers_demo_reset')")
                cursor.fetchall()
    finally:
        conn.close()


if __name__ == "__main__":
    from app import get_server_connection

    print(f"Reset complete: {reset_database(get_server_connection)} statements run.")
