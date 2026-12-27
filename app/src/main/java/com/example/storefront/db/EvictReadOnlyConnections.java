package com.example.storefront.db;

import com.zaxxer.hikari.SQLExceptionOverride;

import java.sql.SQLException;

/**
 * Takes a connection out of the pool when Postgres refuses a write on it as read-only (SQLState 25006): it is
 * connected to a replica, and every later write on it would fail too.
 *
 * During a switchover (scripts/db-switchover.sh) the app's database name moves to the new primary, and the old one is
 * demoted to a replica. A connection opened to the old one on a cached DNS answer stays there, and a replica accepts
 * connections and answers reads, so Hikari's own checks find nothing wrong with it. On 2026-12-26 one pod kept ten
 * such connections, and every write on them failed for 30 minutes, until their maxLifetime. Evicted, the connection
 * costs one failed write, and the pool opens a new one, which looks the name up again.
 *
 * Reads on such a connection still work and leave it alone, so the catalog keeps serving while writes are stopped.
 * Every other error is left to Hikari's own judgement.
 */
public class EvictReadOnlyConnections implements SQLExceptionOverride {

    static final String READ_ONLY_SQL_TRANSACTION = "25006";

    @java.lang.Override // in full: SQLExceptionOverride.Override, the return type, hides the annotation
    public Override adjudicate(SQLException e) {
        return READ_ONLY_SQL_TRANSACTION.equals(e.getSQLState()) ? Override.MUST_EVICT : Override.CONTINUE_EVICT;
    }
}
