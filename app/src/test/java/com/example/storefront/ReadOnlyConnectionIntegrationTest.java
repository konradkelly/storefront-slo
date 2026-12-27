package com.example.storefront;

import com.zaxxer.hikari.HikariDataSource;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

import javax.sql.DataSource;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.time.Instant;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

/**
 * A pooled connection that lands on a read-only database must leave the pool at its first refused write.
 *
 * In the switchover under load (2026-12-26) one pod reconnected to k3s's database on a cached DNS answer, just as it
 * was demoted. It came back as a replica, which accepts connections and answers reads, so the pool kept all ten
 * connections and every write on them failed for 30 minutes, until their maxLifetime. Here a session made read-only
 * stands in for the replica: Postgres refuses its writes with the same SQLState, 25006.
 */
class ReadOnlyConnectionIntegrationTest extends IntegrationTest {

    @Autowired
    DataSource dataSource;

    @Test
    void aWriteRefusedAsReadOnlyEvictsTheConnection() throws SQLException {
        int pid;
        try (Connection c = dataSource.getConnection(); Statement s = c.createStatement()) {
            pid = backendPid(s);
            s.execute("SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY");
            assertThatThrownBy(() -> s.executeUpdate("UPDATE product SET stock = stock WHERE false"))
                    .isInstanceOf(SQLException.class)
                    .extracting(e -> ((SQLException) e).getSQLState()).isEqualTo("25006");
        }
        assertThat(waitUntilGone(pid)).as("the read-only connection's backend %d is closed", pid).isTrue();
    }

    @Test
    void otherErrorsKeepTheConnection() throws SQLException {
        int pid;
        try (Connection c = dataSource.getConnection(); Statement s = c.createStatement()) {
            pid = backendPid(s);
            assertThatThrownBy(() -> s.executeQuery("SELECT * FROM no_such_table")).isInstanceOf(SQLException.class);
        }
        assertThat(waitUntilGone(pid)).as("backend %d stays open", pid).isFalse();
    }

    @Test
    void theAppsPoolUsesTheOverride() {
        assertThat(((HikariDataSource) dataSource).getExceptionOverrideClassName())
                .isEqualTo("com.example.storefront.db.EvictReadOnlyConnections");
    }

    private static int backendPid(Statement s) throws SQLException {
        try (var r = s.executeQuery("SELECT pg_backend_pid()")) {
            r.next();
            return r.getInt(1);
        }
    }

    /** Hikari closes an evicted connection on another thread, so this watches for its backend for up to 3 s. */
    private boolean waitUntilGone(int pid) throws SQLException {
        Instant end = Instant.now().plus(Duration.ofSeconds(3));
        try (var watcher = java.sql.DriverManager.getConnection(
                POSTGRES.getJdbcUrl(), POSTGRES.getUsername(), POSTGRES.getPassword());
             var q = watcher.prepareStatement("SELECT count(*) FROM pg_stat_activity WHERE pid = ?")) {
            q.setInt(1, pid);
            while (Instant.now().isBefore(end)) {
                try (var r = q.executeQuery()) {
                    r.next();
                    if (r.getInt(1) == 0) {
                        return true;
                    }
                }
                try {
                    Thread.sleep(100);
                } catch (InterruptedException e) {
                    Thread.currentThread().interrupt();
                    return false;
                }
            }
            return false;
        }
    }
}
