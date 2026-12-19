//! SQLite storage. One file holds accounts, pending codes, sessions and devices.
//! Times are Unix seconds. Secrets are never stored in plain text.

/// How long a pending order's quoted price holds (seconds).
pub const ORDER_TTL: i64 = 24 * 3600;
/// Pending orders one account may have at once.
pub const MAX_PENDING: i64 = 3;

use std::sync::Mutex;

use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension};

const SCHEMA: &str = r#"
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
CREATE TABLE IF NOT EXISTS accounts (
    id          INTEGER PRIMARY KEY,
    email       TEXT NOT NULL UNIQUE,
    created     INTEGER NOT NULL,
    plan        TEXT NOT NULL DEFAULT 'beta',
    key_hash    TEXT NOT NULL,
    key_tail    TEXT NOT NULL,
    key_issued  INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS codes (
    email       TEXT NOT NULL,
    purpose     TEXT NOT NULL,
    code_mac    TEXT NOT NULL,
    expires     INTEGER NOT NULL,
    attempts    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (email, purpose)
);
CREATE TABLE IF NOT EXISTS devices (
    id          TEXT NOT NULL,
    account_id  INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    name        TEXT NOT NULL,
    model       TEXT NOT NULL DEFAULT '',
    os          TEXT NOT NULL DEFAULT '',
    created     INTEGER NOT NULL,
    last_seen   INTEGER NOT NULL,
    PRIMARY KEY (account_id, id)
);
CREATE TABLE IF NOT EXISTS sessions (
    token_mac   TEXT PRIMARY KEY,
    account_id  INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
    device_id   TEXT,
    created     INTEGER NOT NULL,
    last_seen   INTEGER NOT NULL,
    expires     INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sessions_account ON sessions(account_id);
"#;

/// Schema changes after the first release, applied in order; `PRAGMA user_version` records
/// how many have run, so an existing database upgrades in place at start.
const MIGRATIONS: &[&str] = &[
    // 1: licenses, orders, the admin audit log, and disabling accounts.
    r#"
    ALTER TABLE accounts ADD COLUMN disabled INTEGER NOT NULL DEFAULT 0;
    CREATE TABLE licenses (
        account_id  INTEGER PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
        kind        TEXT NOT NULL,
        seats       INTEGER NOT NULL,
        expires     INTEGER NOT NULL,
        updated     INTEGER NOT NULL
    );
    CREATE TABLE orders (
        id          TEXT PRIMARY KEY,
        account_id  INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
        seats       INTEGER NOT NULL,
        amount      INTEGER NOT NULL,
        currency    TEXT NOT NULL,
        status      TEXT NOT NULL,
        created     INTEGER NOT NULL,
        paid_at     INTEGER,
        method      TEXT NOT NULL DEFAULT '',
        note        TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX orders_account ON orders(account_id);
    CREATE INDEX orders_status ON orders(status, created);
    CREATE TABLE audit (
        id          INTEGER PRIMARY KEY,
        at          INTEGER NOT NULL,
        admin       TEXT NOT NULL,
        action      TEXT NOT NULL,
        target      TEXT NOT NULL,
        detail      TEXT NOT NULL DEFAULT ''
    );
    "#,
    // 2: Macs that have used a free trial, so a new account doesn't restart it on the same Mac.
    // Not tied to the account row: it outlives deleted accounts on purpose.
    r#"
    CREATE TABLE trial_devices (
        device_id   TEXT PRIMARY KEY,
        account_id  INTEGER NOT NULL,
        at          INTEGER NOT NULL
    );
    "#,
    // 3: a private admin note per account.
    r#"
    ALTER TABLE accounts ADD COLUMN note TEXT NOT NULL DEFAULT '';
    "#,
    // 4: lifetime plans; what a paid order replaced, so a refund can restore it.
    r#"
    ALTER TABLE orders ADD COLUMN plan TEXT NOT NULL DEFAULT 'year';
    ALTER TABLE orders ADD COLUMN prev_kind TEXT;
    ALTER TABLE orders ADD COLUMN prev_seats INTEGER;
    ALTER TABLE orders ADD COLUMN prev_expires INTEGER;
    "#,
    // 5: crash and diagnostics reports from the app, daily activity, and the app version
    // each Mac last reported. Deleting an account deletes its reports; `ip` stays empty
    // (the privacy policy promises IPs are never stored).
    r#"
    CREATE TABLE reports (
        id           TEXT PRIMARY KEY,
        created      INTEGER NOT NULL,
        kind         TEXT NOT NULL,
        account_id   INTEGER,
        device_id    TEXT NOT NULL DEFAULT '',
        app_version  TEXT NOT NULL DEFAULT '',
        core_version TEXT NOT NULL DEFAULT '',
        os           TEXT NOT NULL DEFAULT '',
        model        TEXT NOT NULL DEFAULT '',
        summary      TEXT NOT NULL DEFAULT '',
        description  TEXT NOT NULL DEFAULT '',
        file_name    TEXT NOT NULL DEFAULT '',
        file_size    INTEGER NOT NULL DEFAULT 0,
        ip           TEXT NOT NULL DEFAULT '',
        status       TEXT NOT NULL DEFAULT 'open',
        note         TEXT NOT NULL DEFAULT ''
    );
    CREATE INDEX reports_created ON reports(created);
    CREATE INDEX reports_account ON reports(account_id);
    CREATE TABLE report_files (
        id    TEXT PRIMARY KEY REFERENCES reports(id) ON DELETE CASCADE,
        data  BLOB NOT NULL
    );
    CREATE TABLE activity (
        day          INTEGER NOT NULL,
        account_id   INTEGER NOT NULL,
        device_id    TEXT NOT NULL,
        app_version  TEXT NOT NULL DEFAULT '',
        PRIMARY KEY (day, account_id, device_id)
    );
    ALTER TABLE devices ADD COLUMN app_version TEXT NOT NULL DEFAULT '';
    "#,
    // 6: lifetime seats stack on top of a term (trial or yearly) license. Old lifetime
    // licenses (paid, ending 2100-01-01) become lifetime seats with no term.
    r#"
    ALTER TABLE licenses ADD COLUMN lifetime_seats INTEGER NOT NULL DEFAULT 0;
    UPDATE licenses SET lifetime_seats = seats, seats = 0, expires = 0, kind = 'paid' WHERE kind = 'paid' AND expires >= 4102444800;
    ALTER TABLE orders ADD COLUMN prev_lifetime INTEGER;
    "#,
    // 7: a contact address on reports (anonymous users can leave one) and admin replies.
    r#"
    ALTER TABLE reports ADD COLUMN contact TEXT NOT NULL DEFAULT '';
    CREATE TABLE report_replies (
        id         INTEGER PRIMARY KEY,
        report_id  TEXT NOT NULL REFERENCES reports(id) ON DELETE CASCADE,
        at         INTEGER NOT NULL,
        admin      TEXT NOT NULL,
        sent_to    TEXT NOT NULL,
        message    TEXT NOT NULL
    );
    CREATE INDEX report_replies_report ON report_replies(report_id);
    "#,
    // 8: how an order applies: "add" (stack seats or a year) or "upgrade" (lifetime to a
    // target total, paying the difference over what the account already has).
    r#"
    ALTER TABLE orders ADD COLUMN mode TEXT NOT NULL DEFAULT 'add';
    "#,
    // 9: users can remove orders from their own list; the record stays for the books.
    r#"
    ALTER TABLE orders ADD COLUMN hidden INTEGER NOT NULL DEFAULT 0;
    "#,
    // 10: the egress guard presets every installation follows (`guard.rs`): entries, what
    // installations reported, and a revision that changes with every edit.
    r#"
    CREATE TABLE guard_items (
        preset      TEXT NOT NULL,
        kind        TEXT NOT NULL,
        value       TEXT NOT NULL,
        status      TEXT NOT NULL DEFAULT 'active',
        source      TEXT NOT NULL DEFAULT 'seed',
        updated     INTEGER NOT NULL,
        PRIMARY KEY (preset, kind, value)
    );
    CREATE TABLE guard_reports (
        device      TEXT NOT NULL,
        preset      TEXT NOT NULL,
        kind        TEXT NOT NULL,
        value       TEXT NOT NULL,
        first_seen  INTEGER NOT NULL,
        last_seen   INTEGER NOT NULL,
        PRIMARY KEY (device, preset, kind, value)
    );
    CREATE INDEX guard_reports_value ON guard_reports(preset, kind, value, last_seen);
    CREATE TABLE guard_revision (id INTEGER PRIMARY KEY CHECK (id = 1), revision INTEGER NOT NULL, updated INTEGER NOT NULL);
    INSERT INTO guard_revision VALUES (1, 0, 0);
    "#,
    // 11: immutable entitlement operations; licenses is their transactional projection.
    r#"
    CREATE TABLE entitlements (
        id INTEGER PRIMARY KEY,
        account_id INTEGER NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
        at INTEGER NOT NULL,
        kind TEXT NOT NULL,
        order_id TEXT,
        payload TEXT NOT NULL
    );
    CREATE INDEX entitlements_account ON entitlements(account_id, id);
    CREATE UNIQUE INDEX entitlements_order ON entitlements(order_id, kind) WHERE order_id IS NOT NULL;
    ALTER TABLE orders ADD COLUMN manual_review INTEGER NOT NULL DEFAULT 0;
    "#,
    // 12: upgrade quotes belong to one immutable entitlement revision. Existing pending
    // upgrades have no provable quote revision and must be quoted again.
    r#"
    ALTER TABLE orders ADD COLUMN quoted_revision INTEGER;
    "#,
    // 13: account identities outlive deleted accounts, including historical trial users.
    // Keep an allocator rather than rebuilding the parent table and its foreign keys.
    r#"
    CREATE TABLE account_identity (id INTEGER PRIMARY KEY CHECK (id = 1), last_id INTEGER NOT NULL);
    INSERT INTO account_identity SELECT 1, MAX(value) FROM (
        SELECT COALESCE(MAX(id), 0) AS value FROM accounts
        UNION ALL SELECT COALESCE(MAX(account_id), 0) FROM trial_devices
    );
    "#,
    // 14: which egress guard presets installations use (`guard.rs`, `record_usage`): one row
    // per installation and preset, replaced by each daily report, kept 30 days.
    r#"
    CREATE TABLE guard_usage (
        device      TEXT NOT NULL,
        preset      TEXT NOT NULL,
        route       INTEGER NOT NULL DEFAULT 0,
        last_seen   INTEGER NOT NULL,
        PRIMARY KEY (device, preset)
    );
    CREATE INDEX guard_usage_preset ON guard_usage(preset, last_seen);
    "#,
    // 15: website visits (`visits.rs`): daily totals only. `site_salt` and `site_seen` hold
    // the current day's random key and visitor digests and are emptied when the day ends.
    r#"
    CREATE TABLE site_days (
        day         INTEGER PRIMARY KEY,
        views       INTEGER NOT NULL DEFAULT 0,
        visitors    INTEGER NOT NULL DEFAULT 0,
        downloads   INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE site_pages (
        day         INTEGER NOT NULL,
        path        TEXT NOT NULL,
        views       INTEGER NOT NULL DEFAULT 0,
        visitors    INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, path)
    );
    CREATE TABLE site_sources (
        day         INTEGER NOT NULL,
        source      TEXT NOT NULL,
        visits      INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (day, source)
    );
    CREATE TABLE site_seen (
        day         INTEGER NOT NULL,
        scope       TEXT NOT NULL,
        visitor     BLOB NOT NULL,
        PRIMARY KEY (day, scope, visitor)
    ) WITHOUT ROWID;
    CREATE TABLE site_salt (
        day         INTEGER PRIMARY KEY,
        salt        BLOB NOT NULL
    );
    "#,
];

#[derive(Debug, Clone)]
pub struct Account {
    pub id: i64,
    pub email: String,
    pub created: i64,
    pub plan: String,
    pub key_hash: String,
    pub key_tail: String,
    pub key_issued: i64,
    pub disabled: bool,
}

/// A term license (trial or yearly: `kind`, `seats`, `expires`) plus lifetime seats that
/// never end. Lifetime seats replace a trial; yearly seats add to them while they last.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct License {
    /// "trial" or "paid": the term part.
    pub kind: String,
    pub seats: i64,
    pub expires: i64,
    pub lifetime_seats: i64,
}

impl License {
    pub fn term(kind: &str, seats: i64, expires: i64) -> Self {
        License { kind: kind.into(), seats, expires, lifetime_seats: 0 }
    }
    pub fn term_active(&self, now: i64) -> bool {
        self.expires >= now && self.seats > 0 && (self.kind == "paid" || self.lifetime_seats == 0)
    }
    /// Macs this license allows now.
    pub fn seats_now(&self, now: i64) -> i64 {
        self.lifetime_seats + if self.term_active(now) { self.seats } else { 0 }
    }
    /// "trial" only while nothing has been paid for.
    pub fn kind_now(&self) -> &str {
        if self.lifetime_seats > 0 {
            "paid"
        } else {
            &self.kind
        }
    }
    /// When the license stops allowing use (2100-01-01 with lifetime seats).
    pub fn expires_now(&self) -> i64 {
        if self.lifetime_seats > 0 {
            crate::billing::LIFETIME_EXPIRES
        } else {
            self.expires
        }
    }
}

#[derive(Default)]
pub struct OrderFilter<'a> {
    pub status: Option<&'a str>,
    pub query: &'a str,
    pub plan: Option<&'a str>,
    pub from: Option<i64>,
    pub to: Option<i64>,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct Order {
    pub id: String,
    pub email: String,
    pub seats: i64,
    pub amount: i64,
    pub currency: String,
    pub status: String,
    pub created: i64,
    pub paid_at: Option<i64>,
    pub method: String,
    pub note: String,
    /// "year" or "lifetime".
    pub plan: String,
    /// "add" or "upgrade".
    pub mode: String,
    pub manual_review: bool,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct AccountRow {
    pub email: String,
    pub created: i64,
    pub disabled: bool,
    pub kind: Option<String>,
    pub seats: Option<i64>,
    pub expires: Option<i64>,
    pub devices: i64,
    /// Latest use by any Mac or web session.
    pub last_seen: Option<i64>,
    /// The most recently used Mac's model and macOS version.
    pub mac: Option<String>,
    /// The licence's state, from [`license_state_sql`].
    pub state: String,
    /// Fen paid and not refunded.
    pub paid: i64,
    /// Sluice version on the most recently used Mac.
    pub app_version: Option<String>,
}

/// A column the console may sort a list by; anything else keeps the newest first.
pub fn account_order(sort: &str, ascending: bool) -> String {
    // Columns of `list_accounts`'s SELECT by position, so no expression is repeated.
    let column = match sort {
        "email" => 1,
        "state" => 10,
        "expires" => 6,
        "devices" => 7,
        "last" => 8,
        "paid" => 11,
        _ => return "a.created DESC".into(),
    };
    format!("{column} {}, a.created DESC", if ascending { "ASC" } else { "DESC" })
}

/// The one definition of a licence's state, as an SQL expression over `licenses l` with the
/// current time in `now` (a parameter such as `?1`). The account list and the overview's
/// licence mix both use it, so the console names every licence the same way:
/// `none`, `lifetime_year` (lifetime seats plus a live yearly term), `lifetime`, `trial`,
/// `trial_expired`, `year`, `paid_expired`.
pub fn license_state_sql(now: &str) -> String {
    format!(
        "CASE WHEN l.account_id IS NULL THEN 'none'
              WHEN l.lifetime_seats > 0 AND l.kind = 'paid' AND l.expires >= {now} THEN 'lifetime_year'
              WHEN l.lifetime_seats > 0 THEN 'lifetime'
              WHEN l.kind = 'trial' AND l.expires >= {now} THEN 'trial'
              WHEN l.kind = 'trial' THEN 'trial_expired'
              WHEN l.expires >= {now} THEN 'year'
              ELSE 'paid_expired' END"
    )
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct AuditEntry {
    pub at: i64,
    pub admin: String,
    pub action: String,
    pub target: String,
    pub detail: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, serde::Serialize)]
pub struct Stats {
    pub accounts: i64,
    pub trials_active: i64,
    pub paid_active: i64,
    pub expired: i64,
    pub orders_pending: i64,
    pub revenue_30d: i64,
    pub revenue_total: i64,
    pub new_7d: i64,
    pub expiring_7d: i64,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub last: i64,
    /// Mac model identifier (e.g. Mac15,3) and macOS version, as the app reported them.
    pub model: String,
    pub os: String,
    pub created: i64,
}

#[derive(Debug, Clone)]
pub struct Session {
    pub account_id: i64,
    pub device_id: Option<String>,
}

/// Everything needed to commit a verified login without a key/seat race.
pub(crate) struct LoginRequest<'a> {
    pub account: &'a Account,
    pub token_mac: &'a str,
    pub device: Option<LoginDevice<'a>>,
    pub now: i64,
    pub expires: i64,
    pub trial_seconds: i64,
}

pub(crate) struct LoginDevice<'a> {
    pub id: &'a str,
    pub name: &'a str,
    pub model: &'a str,
    pub os: &'a str,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum LoginOutcome {
    SignedIn { new_device: bool },
    InvalidCredentials,
    Disabled,
    SeatsFull,
    TrialUsed,
}

pub struct Store {
    db: Mutex<Connection>,
}

/// What happened to a code check.
#[derive(Debug, PartialEq, Eq)]
pub enum CodeCheck {
    Ok,
    Wrong,
    Expired,
    TooManyAttempts,
}

impl Store {
    pub fn open(path: &str) -> Result<Self> {
        let mut db = if path == ":memory:" { Connection::open_in_memory()? } else { Connection::open(path)? };
        db.execute_batch(SCHEMA)?;
        let version: usize = db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))? as usize;
        for (i, migration) in MIGRATIONS.iter().enumerate().skip(version) {
            let tx = db.transaction()?;
            tx.execute_batch(migration)?;
            if i == 10 {
                crate::entitlement::migrate(&tx)?;
            }
            tx.pragma_update(None, "user_version", i64::try_from(i + 1)?)?;
            tx.commit()?;
        }
        Ok(Store { db: Mutex::new(db) })
    }

    pub(crate) fn db(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.db.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn account(&self, email: &str) -> Result<Option<Account>> {
        Ok(self
            .db()
            .query_row("SELECT id, email, created, plan, key_hash, key_tail, key_issued, disabled FROM accounts WHERE email = ?1", [email], row_account)
            .optional()?)
    }

    pub fn account_by_id(&self, id: i64) -> Result<Option<Account>> {
        Ok(self
            .db()
            .query_row("SELECT id, email, created, plan, key_hash, key_tail, key_issued, disabled FROM accounts WHERE id = ?1", [id], row_account)
            .optional()?)
    }

    pub fn create_account(&self, email: &str, key_hash: &str, key_tail: &str, now: i64) -> Result<Account> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let id: i64 =
            tx.query_row("UPDATE account_identity SET last_id = last_id + 1 WHERE id = 1 AND last_id < 9223372036854775807 RETURNING last_id", [], |r| {
                r.get(0)
            })?;
        tx.execute(
            "INSERT INTO accounts (id, email, created, key_hash, key_tail, key_issued) VALUES (?5, ?1, ?2, ?3, ?4, ?2)",
            params![email, now, key_hash, key_tail, id],
        )?;
        tx.commit()?;
        drop(db);
        Ok(self.account_by_id(id)?.expect("inserted account"))
    }

    /// Revalidate the key snapshot and (for rotation) the live caller before replacement.
    /// The retained device session keeps its registration and occupied seat.
    pub fn replace_key(&self, account: &Account, key_hash: &str, key_tail: &str, now: i64, keep: Option<&str>) -> Result<bool> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let account_id = account.id;
        let current = tx
            .query_row("SELECT key_hash, disabled FROM accounts WHERE id = ?1", [account_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)))
            .optional()?;
        if current != Some((account.key_hash.clone(), false)) {
            return Ok(false);
        }
        let device: Option<String> = if let Some(mac) = keep {
            let session = tx
                .query_row("SELECT device_id FROM sessions WHERE token_mac = ?1 AND account_id = ?2 AND expires >= ?3", params![mac, account_id, now], |r| {
                    r.get::<_, Option<String>>(0)
                })
                .optional()?;
            let Some(device) = session else { return Ok(false) };
            if let Some(id) = &device {
                if !tx.query_row("SELECT EXISTS(SELECT 1 FROM devices WHERE account_id = ?1 AND id = ?2)", params![account_id, id], |r| r.get::<_, bool>(0))? {
                    return Ok(false);
                }
            }
            device
        } else {
            None
        };
        tx.execute("UPDATE accounts SET key_hash = ?2, key_tail = ?3, key_issued = ?4 WHERE id = ?1", params![account_id, key_hash, key_tail, now])?;
        tx.execute("DELETE FROM sessions WHERE account_id = ?1 AND token_mac IS NOT ?2", params![account_id, keep])?;
        tx.execute("DELETE FROM devices WHERE account_id = ?1 AND id IS NOT ?2", params![account_id, device])?;
        tx.commit()?;
        Ok(true)
    }

    // ----- codes -----

    pub fn put_code(&self, email: &str, purpose: &str, code_mac: &str, expires: i64) -> Result<()> {
        self.db().execute(
            "INSERT INTO codes (email, purpose, code_mac, expires, attempts) VALUES (?1, ?2, ?3, ?4, 0)
             ON CONFLICT(email, purpose) DO UPDATE SET code_mac = excluded.code_mac, expires = excluded.expires, attempts = 0",
            params![email, purpose, code_mac, expires],
        )?;
        Ok(())
    }

    /// Checks a code once. A right code is consumed; a wrong one counts an attempt, and
    /// after `max_attempts` the code is discarded.
    pub fn check_code(&self, email: &str, purpose: &str, code_mac: &str, now: i64, max_attempts: i64) -> Result<CodeCheck> {
        let db = self.db();
        let row: Option<(String, i64, i64)> = db
            .query_row("SELECT code_mac, expires, attempts FROM codes WHERE email = ?1 AND purpose = ?2", params![email, purpose], |r| {
                Ok((r.get(0)?, r.get(1)?, r.get(2)?))
            })
            .optional()?;
        let Some((stored, expires, attempts)) = row else { return Ok(CodeCheck::Wrong) };
        if expires < now {
            db.execute("DELETE FROM codes WHERE email = ?1 AND purpose = ?2", params![email, purpose])?;
            return Ok(CodeCheck::Expired);
        }
        if attempts >= max_attempts {
            db.execute("DELETE FROM codes WHERE email = ?1 AND purpose = ?2", params![email, purpose])?;
            return Ok(CodeCheck::TooManyAttempts);
        }
        if crate::crypto::equal(&stored, code_mac) {
            db.execute("DELETE FROM codes WHERE email = ?1 AND purpose = ?2", params![email, purpose])?;
            return Ok(CodeCheck::Ok);
        }
        if attempts + 1 >= max_attempts {
            // The last allowed attempt failed: the code is gone.
            db.execute("DELETE FROM codes WHERE email = ?1 AND purpose = ?2", params![email, purpose])?;
            return Ok(CodeCheck::TooManyAttempts);
        }
        db.execute("UPDATE codes SET attempts = attempts + 1 WHERE email = ?1 AND purpose = ?2", params![email, purpose])?;
        Ok(CodeCheck::Wrong)
    }

    // ----- sessions and devices -----

    /// Recheck the verified key and reserve a device seat in the session transaction.
    /// A rotation/disable that completed during Argon2 verification must win.
    pub(crate) fn login(&self, request: LoginRequest<'_>) -> Result<LoginOutcome> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let account_id = request.account.id;
        let current = tx
            .query_row("SELECT key_hash, disabled FROM accounts WHERE id = ?1", [account_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, bool>(1)?)))
            .optional()?;
        let Some((hash, disabled)) = current else { return Ok(LoginOutcome::InvalidCredentials) };
        if hash != request.account.key_hash {
            return Ok(LoginOutcome::InvalidCredentials);
        }
        if disabled {
            return Ok(LoginOutcome::Disabled);
        }
        let mut new_device = false;
        if let Some(device) = &request.device {
            let known =
                tx.query_row("SELECT 1 FROM devices WHERE account_id = ?1 AND id = ?2", params![account_id, device.id], |_| Ok(())).optional()?.is_some();
            if !known {
                let license = ensure_license(&tx, account_id, request.now, request.trial_seconds)?;
                let count: i64 = tx.query_row("SELECT COUNT(*) FROM devices WHERE account_id = ?1", [account_id], |r| r.get(0))?;
                if count >= license.seats_now(request.now) {
                    return Ok(LoginOutcome::SeatsFull);
                }
                if license.kind_now() == "trial" {
                    let used = tx
                        .query_row("SELECT 1 FROM trial_devices WHERE device_id = ?1 AND account_id != ?2", params![device.id, account_id], |_| Ok(()))
                        .optional()?
                        .is_some();
                    if used {
                        return Ok(LoginOutcome::TrialUsed);
                    }
                    tx.execute(
                        "INSERT OR IGNORE INTO trial_devices (device_id, account_id, at) VALUES (?1, ?2, ?3)",
                        params![device.id, account_id, request.now],
                    )?;
                }
            }
            tx.execute(
                "INSERT INTO devices (id, account_id, name, model, os, created, last_seen) VALUES (?2, ?1, ?3, ?4, ?5, ?6, ?6)
                ON CONFLICT(account_id, id) DO UPDATE SET name = excluded.name, model = excluded.model, os = excluded.os, last_seen = excluded.last_seen",
                params![account_id, device.id, device.name, device.model, device.os, request.now],
            )?;
            new_device = !known;
        }
        tx.execute(
            "INSERT INTO sessions (token_mac, account_id, device_id, created, last_seen, expires) VALUES (?1, ?2, ?3, ?4, ?4, ?5)",
            params![request.token_mac, account_id, request.device.as_ref().map(|d| d.id), request.now, request.expires],
        )?;
        tx.commit()?;
        Ok(LoginOutcome::SignedIn { new_device })
    }

    /// The live session for a token, extending a web session's expiry (sliding window).
    pub fn touch_session(&self, token_mac: &str, now: i64, web_ttl: i64) -> Result<Option<Session>> {
        let db = self.db();
        let row: Option<(i64, Option<String>, i64)> = db
            .query_row("SELECT account_id, device_id, expires FROM sessions WHERE token_mac = ?1", [token_mac], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .optional()?;
        let Some((account_id, device_id, expires)) = row else { return Ok(None) };
        if expires < now {
            db.execute("DELETE FROM sessions WHERE token_mac = ?1", [token_mac])?;
            return Ok(None);
        }
        let next = if device_id.is_none() { now + web_ttl } else { expires };
        db.execute("UPDATE sessions SET last_seen = ?2, expires = ?3 WHERE token_mac = ?1", params![token_mac, now, next])?;
        if let Some(device) = &device_id {
            db.execute("UPDATE devices SET last_seen = ?3 WHERE account_id = ?1 AND id = ?2", params![account_id, device, now])?;
        }
        Ok(Some(Session { account_id, device_id }))
    }

    pub fn delete_session(&self, token_mac: &str) -> Result<()> {
        self.db().execute("DELETE FROM sessions WHERE token_mac = ?1", [token_mac])?;
        Ok(())
    }

    /// Devices (Macs) and, when any web session is live, one "Web" entry.
    pub fn devices(&self, account_id: i64, now: i64) -> Result<Vec<Device>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT id, name, last_seen, model, os, created FROM devices WHERE account_id = ?1 ORDER BY last_seen DESC")?;
        let mut devices: Vec<Device> = stmt
            .query_map([account_id], |r| {
                Ok(Device { id: r.get(0)?, name: r.get(1)?, kind: "mac".into(), last: r.get(2)?, model: r.get(3)?, os: r.get(4)?, created: r.get(5)? })
            })?
            .collect::<Result<_, _>>()?;
        let web: Option<i64> =
            db.query_row("SELECT MAX(last_seen) FROM sessions WHERE account_id = ?1 AND device_id IS NULL AND expires >= ?2", params![account_id, now], |r| {
                r.get(0)
            })?;
        if let Some(last) = web {
            devices.insert(
                0,
                Device { id: "web".into(), name: "Web".into(), kind: "browser".into(), last, model: String::new(), os: String::new(), created: last },
            );
        }
        Ok(devices)
    }

    /// Removes a device and its token.
    pub fn delete_device(&self, account_id: i64, id: &str) -> Result<bool> {
        let db = self.db();
        db.execute("DELETE FROM sessions WHERE account_id = ?1 AND device_id = ?2", params![account_id, id])?;
        Ok(db.execute("DELETE FROM devices WHERE account_id = ?1 AND id = ?2", params![account_id, id])? > 0)
    }

    /// Deletes the account with its sessions, devices and pending codes.
    pub fn delete_account(&self, account_id: i64, email: &str) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        tx.execute("DELETE FROM codes WHERE email = ?1", [email])?;
        tx.execute("DELETE FROM reports WHERE account_id = ?1", [account_id])?;
        tx.execute("DELETE FROM activity WHERE account_id = ?1", [account_id])?;
        tx.execute("DELETE FROM accounts WHERE id = ?1", [account_id])?;
        tx.commit()?;
        Ok(())
    }

    /// Writes a consistent copy of the database to `path` while it stays in use.
    pub fn backup(&self, path: &str) -> Result<()> {
        anyhow::ensure!(!std::path::Path::new(path).exists(), "{path} already exists");
        self.db().execute("VACUUM INTO ?1", [path])?;
        Ok(())
    }

    // ----- licenses -----

    pub fn license(&self, account_id: i64) -> Result<Option<License>> {
        Ok(self
            .db()
            .query_row("SELECT kind, seats, expires, lifetime_seats FROM licenses WHERE account_id = ?1", [account_id], |r| {
                Ok(License { kind: r.get(0)?, seats: r.get(1)?, expires: r.get(2)?, lifetime_seats: r.get(3)? })
            })
            .optional()?)
    }

    /// The account's license, starting a trial the first time one is asked for.
    pub fn ensure_license(&self, account_id: i64, now: i64, trial_seconds: i64) -> Result<License> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let license = ensure_license(&tx, account_id, now, trial_seconds)?;
        tx.commit()?;
        Ok(license)
    }

    /// The license and ledger revision from the same snapshot used to calculate a quote.
    pub fn license_quote(&self, account_id: i64, now: i64, trial_seconds: i64) -> Result<(License, i64)> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let license = ensure_license(&tx, account_id, now, trial_seconds)?;
        let revision = entitlement_revision(&tx, account_id)?;
        tx.commit()?;
        Ok((license, revision))
    }

    pub fn set_license(&self, account_id: i64, license: &License, now: i64) -> Result<()> {
        self.edit_license(account_id, now, |value| *value = license.clone()).map(|_| ())
    }

    /// Read and edit the current entitlement under the same transaction as its ledger entry.
    pub fn edit_license(&self, account_id: i64, now: i64, edit: impl FnOnce(&mut License)) -> Result<(License, License)> {
        let mut db = self.db();
        let tx = db.transaction()?;
        let before = ensure_license(&tx, account_id, now, 0)?;
        let mut after = before.clone();
        edit(&mut after);
        crate::entitlement::append(&tx, account_id, now, None, &crate::entitlement::Entry::Admin(after.clone()))?;
        crate::entitlement::project(&tx, account_id, now)?;
        tx.commit()?;
        Ok((before, after))
    }

    pub fn extend_license(&self, account_id: i64, days: i64, now: i64) -> Result<bool> {
        anyhow::ensure!((1..=3650).contains(&days), "invalid extension");
        let mut db = self.db();
        let tx = db.transaction()?;
        if !crate::entitlement::current(&tx, account_id)?.is_some_and(|l| l.seats > 0) {
            return Ok(false);
        }
        crate::entitlement::append(&tx, account_id, now, None, &crate::entitlement::Entry::Extension(days * 86400))?;
        crate::entitlement::project(&tx, account_id, now)?;
        tx.commit()?;
        Ok(true)
    }

    pub fn device_count(&self, account_id: i64) -> Result<i64> {
        Ok(self.db().query_row("SELECT COUNT(*) FROM devices WHERE account_id = ?1", [account_id], |r| r.get(0))?)
    }

    pub fn note(&self, account_id: i64) -> Result<String> {
        Ok(self.db().query_row("SELECT note FROM accounts WHERE id = ?1", [account_id], |r| r.get(0))?)
    }

    pub fn set_note(&self, account_id: i64, note: &str) -> Result<()> {
        self.db().execute("UPDATE accounts SET note = ?2 WHERE id = ?1", params![account_id, note])?;
        Ok(())
    }

    /// Disables or re-enables an account; disabling ends every session.
    pub fn set_disabled(&self, account_id: i64, disabled: bool) -> Result<()> {
        let db = self.db();
        db.execute("UPDATE accounts SET disabled = ?2 WHERE id = ?1", params![account_id, disabled as i64])?;
        if disabled {
            db.execute("DELETE FROM sessions WHERE account_id = ?1", [account_id])?;
        }
        Ok(())
    }

    // ----- orders -----

    /// Before a new order: expire this account's pending orders older than `ORDER_TTL`, and
    /// cancel the oldest ones so at most `MAX_PENDING - 1` remain.
    pub fn make_room_for_order(&self, account_id: i64, now: i64) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        tx.execute(
            "UPDATE orders SET status = 'expired' WHERE account_id = ?1 AND status = 'pending' AND created < ?2",
            params![account_id, now.saturating_sub(ORDER_TTL)],
        )?;
        tx.execute(
            "UPDATE orders SET status = 'canceled', note = 'replaced by a newer order' WHERE id IN (
            SELECT id FROM orders WHERE account_id = ?1 AND status = 'pending' ORDER BY created DESC, rowid DESC LIMIT -1 OFFSET ?2)",
            params![account_id, MAX_PENDING - 1],
        )?;
        tx.commit()?;
        Ok(())
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_order(
        &self,
        id: &str,
        account_id: i64,
        plan: &str,
        mode: &str,
        seats: i64,
        amount: i64,
        currency: &str,
        now: i64,
        quoted_revision: Option<i64>,
    ) -> Result<()> {
        self.db().execute(
            "INSERT INTO orders (id, account_id, seats, amount, currency, status, created, plan, mode, quoted_revision) VALUES (?1, ?2, ?3, ?4, ?5, 'pending', ?6, ?7, ?8, ?9)",
            params![id, account_id, seats, amount, currency, now, plan, mode, quoted_revision],
        )?;
        Ok(())
    }

    const ORDER_SELECT: &'static str = "SELECT o.id, a.email, o.seats, o.amount, o.currency, o.status, o.created, o.paid_at, o.method, o.note, o.account_id, o.plan, o.mode, o.manual_review FROM orders o JOIN accounts a ON a.id = o.account_id";

    /// An order and the account it belongs to.
    pub fn order(&self, id: &str) -> Result<Option<(Order, i64)>> {
        Ok(self.db().query_row(&format!("{} WHERE o.id = ?1", Self::ORDER_SELECT), [id], |r| Ok((row_order(r)?, r.get(10)?))).optional()?)
    }

    pub fn orders_for(&self, account_id: i64) -> Result<Vec<Order>> {
        let db = self.db();
        let mut stmt = db.prepare(&format!("{} WHERE o.account_id = ?1 ORDER BY o.created DESC LIMIT 50", Self::ORDER_SELECT))?;
        let rows = stmt.query_map([account_id], row_order)?.collect::<Result<_, _>>()?;
        Ok(rows)
    }

    /// Moves an order from `from` to `status`; false when it was no longer in `from`, so two
    /// admins confirming the same payment apply it once.
    pub fn update_order(&self, id: &str, from: &str, status: &str, paid_at: Option<i64>, method: &str, note: &str) -> Result<bool> {
        Ok(self.db().execute(
            "UPDATE orders SET status = ?3, paid_at = COALESCE(?4, paid_at), method = ?5, note = ?6 WHERE id = ?1 AND status = ?2",
            params![id, from, status, paid_at, method, note],
        )? == 1)
    }

    /// Append the payment/refund and project the entitlement in one transaction.
    /// `payment = None` refunds a paid order; otherwise it confirms a pending one.
    pub fn settle_order(&self, id: &str, payment: Option<&str>, note: &str, now: i64, trial_seconds: i64) -> Result<Option<License>> {
        let mut db = self.db();
        let tx = db.transaction()?;
        // A quote holds for ORDER_TTL: an older pending order expires instead of being confirmed.
        if payment.is_some() {
            let created: Option<i64> = tx.query_row("SELECT created FROM orders WHERE id = ?1 AND status = 'pending'", [id], |r| r.get(0)).optional()?;
            if created.is_some_and(|c| now.saturating_sub(c) > ORDER_TTL) {
                tx.execute("UPDATE orders SET status = 'expired' WHERE id = ?1 AND status = 'pending'", [id])?;
                tx.commit()?;
                return Ok(None);
            }
        }
        let order = tx
            .query_row("SELECT account_id, plan, mode, seats, status, manual_review FROM orders WHERE id = ?1", [id], |r| {
                Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, i64>(3)?, r.get::<_, String>(4)?, r.get::<_, bool>(5)?))
            })
            .optional()?;
        let Some((account_id, plan, mode, seats, status, manual_review)) = order else { return Ok(None) };
        if status != if payment.is_some() { "pending" } else { "paid" } {
            return Ok(None);
        }
        let current = ensure_license(&tx, account_id, now, trial_seconds)?;
        if let Some(method) = payment {
            if mode == "upgrade" {
                let quoted: Option<i64> = tx.query_row("SELECT quoted_revision FROM orders WHERE id = ?1", [id], |r| r.get(0))?;
                if quoted != Some(entitlement_revision(&tx, account_id)?) {
                    return Ok(None);
                }
            }
            crate::entitlement::append(&tx, account_id, now, Some(id), &crate::entitlement::Entry::Purchase { plan, mode, seats })?;
            tx.execute(
                "UPDATE orders SET status = 'paid', paid_at = ?2, method = ?3, note = ?4,
                prev_kind = ?5, prev_seats = ?6, prev_expires = ?7, prev_lifetime = ?8 WHERE id = ?1",
                params![id, now, method, note, current.kind, current.seats, current.expires, current.lifetime_seats],
            )?;
        } else {
            let recorded = tx.query_row("SELECT 1 FROM entitlements WHERE order_id = ?1 AND kind = 'purchase'", [id], |_| Ok(())).optional()?.is_some();
            if manual_review || !recorded {
                return Ok(None);
            }
            crate::entitlement::append(&tx, account_id, now, Some(id), &crate::entitlement::Entry::Refund)?;
            tx.execute("UPDATE orders SET status = 'refunded', note = ?2 WHERE id = ?1", params![id, note])?;
        }
        let license = crate::entitlement::project(&tx, account_id, now)?;
        tx.commit()?;
        Ok(Some(license))
    }

    /// The license a paid order replaced, when it was recorded.
    pub fn order_previous(&self, id: &str) -> Result<Option<License>> {
        Ok(self.db().query_row("SELECT prev_kind, prev_seats, prev_expires, prev_lifetime FROM orders WHERE id = ?1", [id], row_previous_license)?)
    }

    /// Orders matching `query` (order number or part of the email), newest first.
    pub fn search_orders(&self, status: Option<&str>, query: &str, limit: i64, offset: i64) -> Result<Vec<Order>> {
        self.search_orders_in(&OrderFilter { status, query, ..Default::default() }, limit, offset)
    }

    /// Orders by status, plan, text and a creation-time range `[from, to)`, newest first.
    pub fn search_orders_in(&self, f: &OrderFilter<'_>, limit: i64, offset: i64) -> Result<Vec<Order>> {
        let db = self.db();
        let escaped = f.query.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
        let mut stmt = db.prepare(&format!(
            "{} WHERE (?1 IS NULL OR o.status = ?1) AND (?2 = '' OR o.id LIKE '%' || ?2 || '%' ESCAPE '\\' OR a.email LIKE '%' || ?2 || '%' ESCAPE '\\')
               AND (?5 IS NULL OR o.plan = ?5) AND (?6 IS NULL OR o.created >= ?6) AND (?7 IS NULL OR o.created < ?7)
             ORDER BY o.created DESC LIMIT ?3 OFFSET ?4",
            Self::ORDER_SELECT
        ))?;
        let rows = stmt.query_map(params![f.status, escaped, limit, offset, f.plan, f.from, f.to], row_order)?.collect::<Result<_, _>>()?;
        Ok(rows)
    }

    /// Changes how an order was paid and its note, whatever its status.
    /// Orders the account removed from its own list.
    pub fn hidden_orders(&self, account_id: i64) -> Result<std::collections::HashSet<String>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT id FROM orders WHERE account_id = ?1 AND hidden = 1")?;
        let rows = stmt.query_map([account_id], |r| r.get::<_, String>(0))?;
        Ok(rows.collect::<Result<_, _>>()?)
    }

    pub fn hide_order(&self, id: &str) -> Result<()> {
        self.db().execute("UPDATE orders SET hidden = 1 WHERE id = ?1", [id])?;
        Ok(())
    }

    pub fn set_order_note(&self, id: &str, method: &str, note: &str) -> Result<bool> {
        Ok(self.db().execute("UPDATE orders SET method = ?2, note = ?3 WHERE id = ?1", params![id, method, note])? == 1)
    }

    /// Ends every session of the account (web and Macs); devices stay registered.
    pub fn end_sessions(&self, account_id: i64) -> Result<usize> {
        Ok(self.db().execute("DELETE FROM sessions WHERE account_id = ?1", [account_id])?)
    }

    // ----- admin -----

    pub fn audit(&self, admin: &str, action: &str, target: &str, detail: &str, now: i64) -> Result<()> {
        self.db().execute("INSERT INTO audit (at, admin, action, target, detail) VALUES (?1, ?2, ?3, ?4, ?5)", params![now, admin, action, target, detail])?;
        Ok(())
    }

    /// The newest entries, optionally only those whose target, admin, action or detail
    /// contains `query`.
    pub fn audit_log(&self, query: &str, limit: i64) -> Result<Vec<AuditEntry>> {
        self.audit_page(query, limit, 0)
    }

    /// One page of the audit log, newest first, for the console's paged view.
    pub fn audit_page(&self, query: &str, limit: i64, offset: i64) -> Result<Vec<AuditEntry>> {
        let db = self.db();
        let escaped = query.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
        let mut stmt = db.prepare(
            "SELECT at, admin, action, target, detail FROM audit
            WHERE ?3 = '' OR (target || ' ' || admin || ' ' || action || ' ' || detail) LIKE '%' || ?3 || '%' ESCAPE '\\'
            ORDER BY id DESC LIMIT ?1 OFFSET ?2",
        )?;
        let rows = stmt
            .query_map(params![limit, offset, escaped], |r| {
                Ok(AuditEntry { at: r.get(0)?, admin: r.get(1)?, action: r.get(2)?, target: r.get(3)?, detail: r.get(4)? })
            })?
            .collect::<Result<_, _>>()?;
        Ok(rows)
    }

    /// Accounts matching `query` (part of the email), newest first.
    /// `filter`: "" (all), "trial", "paid", "expired" or "disabled".
    pub fn list_accounts(&self, query: &str, filter: &str, now: i64, limit: i64, offset: i64) -> Result<Vec<AccountRow>> {
        self.list_accounts_by(query, filter, now, limit, offset, "a.created DESC")
    }

    /// One account's licence state, as [`license_state_sql`] names it.
    pub fn license_state(&self, account_id: i64, now: i64) -> Result<String> {
        Ok(self.db().query_row(
            &format!("SELECT {} FROM accounts a LEFT JOIN licenses l ON l.account_id = a.id WHERE a.id = ?1", license_state_sql("?2")),
            params![account_id, now],
            |r| r.get(0),
        )?)
    }

    /// `order` comes from [`account_order`], never from a request.
    pub fn list_accounts_by(&self, query: &str, filter: &str, now: i64, limit: i64, offset: i64, order: &str) -> Result<Vec<AccountRow>> {
        let condition = match filter {
            "trial" => "l.lifetime_seats = 0 AND l.kind = 'trial' AND l.expires >= ?4 AND a.disabled = 0",
            "paid" => "(l.lifetime_seats > 0 OR (l.kind = 'paid' AND l.expires >= ?4)) AND a.disabled = 0",
            "expired" => "l.lifetime_seats = 0 AND l.expires < ?4 AND a.disabled = 0",
            "disabled" => "a.disabled = 1 AND ?4 = ?4",
            "expiring" => "l.lifetime_seats = 0 AND l.expires >= ?4 AND l.expires < ?4 + 7 * 86400 AND a.disabled = 0",
            _ => "?4 = ?4",
        };
        let db = self.db();
        let mut stmt = db.prepare(&format!(
            "SELECT a.email, a.created, a.disabled,
                    CASE WHEN l.lifetime_seats > 0 THEN 'paid' ELSE l.kind END,
                    l.lifetime_seats + CASE WHEN l.expires >= ?4 AND (l.kind = 'paid' OR l.lifetime_seats = 0) THEN l.seats ELSE 0 END,
                    CASE WHEN l.lifetime_seats > 0 THEN 4102444800 ELSE l.expires END,
                    (SELECT COUNT(*) FROM devices d WHERE d.account_id = a.id),
                    MAX(COALESCE((SELECT MAX(last_seen) FROM devices d WHERE d.account_id = a.id), 0),
                        COALESCE((SELECT MAX(last_seen) FROM sessions s WHERE s.account_id = a.id), 0)),
                    (SELECT d.model || ' · ' || d.os FROM devices d WHERE d.account_id = a.id ORDER BY d.last_seen DESC LIMIT 1),
                    {state},
                    (SELECT COALESCE(SUM(amount), 0) FROM orders o WHERE o.account_id = a.id AND o.status = 'paid'),
                    (SELECT d.app_version FROM devices d WHERE d.account_id = a.id AND d.app_version <> '' ORDER BY d.last_seen DESC LIMIT 1)
             FROM accounts a LEFT JOIN licenses l ON l.account_id = a.id
             WHERE a.email LIKE '%' || ?1 || '%' ESCAPE '\\' AND {condition} ORDER BY {order} LIMIT ?2 OFFSET ?3",
            state = license_state_sql("?4"),
        ))?;
        let escaped = query.replace('\\', "\\\\").replace('%', "\\%").replace('_', "\\_");
        let rows = stmt
            .query_map(params![escaped, limit, offset, now], |r| {
                Ok(AccountRow {
                    email: r.get(0)?,
                    created: r.get(1)?,
                    disabled: r.get::<_, i64>(2)? != 0,
                    kind: r.get(3)?,
                    seats: r.get(4)?,
                    expires: r.get(5)?,
                    devices: r.get(6)?,
                    last_seen: r.get::<_, i64>(7).ok().filter(|t| *t > 0),
                    mac: r.get(8)?,
                    state: r.get(9)?,
                    paid: r.get(10)?,
                    app_version: r.get(11)?,
                })
            })?
            .collect::<Result<_, _>>()?;
        Ok(rows)
    }

    pub fn stats(&self, now: i64) -> Result<Stats> {
        let db = self.db();
        let one = |sql: &str, p: &[&dyn rusqlite::ToSql]| -> Result<i64> { Ok(db.query_row(sql, p, |r| r.get::<_, Option<i64>>(0))?.unwrap_or(0)) };
        Ok(Stats {
            accounts: one("SELECT COUNT(*) FROM accounts", &[])?,
            trials_active: one("SELECT COUNT(*) FROM licenses WHERE lifetime_seats = 0 AND kind = 'trial' AND expires >= ?1", &[&now])?,
            paid_active: one("SELECT COUNT(*) FROM licenses WHERE lifetime_seats > 0 OR (kind = 'paid' AND expires >= ?1)", &[&now])?,
            expired: one("SELECT COUNT(*) FROM licenses WHERE lifetime_seats = 0 AND expires < ?1", &[&now])?,
            orders_pending: one("SELECT COUNT(*) FROM orders WHERE status = 'pending'", &[])?,
            revenue_30d: one("SELECT SUM(amount) FROM orders WHERE status = 'paid' AND paid_at >= ?1", &[&(now - 30 * 86400)])?,
            revenue_total: one("SELECT SUM(amount) FROM orders WHERE status = 'paid'", &[])?,
            new_7d: one("SELECT COUNT(*) FROM accounts WHERE created >= ?1", &[&(now - 7 * 86400)])?,
            // Paid years ending soon. A trial ending needs nothing from the admin, and every
            // sign-up has one, so counting it buried the renewals.
            expiring_7d: one("SELECT COUNT(*) FROM licenses l JOIN accounts a ON a.id = l.account_id WHERE a.disabled = 0 AND l.lifetime_seats = 0 AND l.kind = 'paid' AND l.expires >= ?1 AND l.expires < ?2", &[&now, &(now + 7 * 86400)])?,
        })
    }

    /// Drops expired codes and sessions.
    /// Ends quotes nobody paid in time: a pending order older than `ORDER_TTL` can no longer
    /// be confirmed (`settle_order` refuses it), so it is not waiting on anyone. Without this
    /// the console counted such orders as payments to confirm until their buyer ordered again.
    pub fn expire_quotes(&self, now: i64) -> Result<usize> {
        Ok(self.db().execute("UPDATE orders SET status = 'expired' WHERE status = 'pending' AND created < ?1", [now.saturating_sub(ORDER_TTL)])?)
    }

    pub fn sweep(&self, now: i64) -> Result<()> {
        let db = self.db();
        db.execute("DELETE FROM codes WHERE expires < ?1", [now])?;
        db.execute("DELETE FROM sessions WHERE expires < ?1", [now])?;
        drop(db);
        self.sweep_visits(now)?;
        crate::guard::sweep(self, now)?;
        self.sweep_reports(now)?;
        Ok(())
    }
}

/// Called while the caller holds the database lock (or a transaction).
fn entitlement_revision(db: &Connection, account_id: i64) -> Result<i64> {
    Ok(db.query_row("SELECT COALESCE(MAX(id), 0) FROM entitlements WHERE account_id = ?1", [account_id], |r| r.get(0))?)
}

fn ensure_license(db: &Connection, account_id: i64, now: i64, trial_seconds: i64) -> Result<License> {
    if let Some(license) = crate::entitlement::current(db, account_id)? {
        return Ok(license);
    }
    let trial = License::term("trial", 1, now.saturating_add(trial_seconds));
    crate::entitlement::append(db, account_id, now, None, &crate::entitlement::Entry::Baseline(trial))?;
    crate::entitlement::project(db, account_id, now)
}

fn row_previous_license(r: &rusqlite::Row<'_>) -> rusqlite::Result<Option<License>> {
    row_previous_license_at(r, 0)
}

pub(crate) fn row_previous_license_at(r: &rusqlite::Row<'_>, offset: usize) -> rusqlite::Result<Option<License>> {
    Ok(match (r.get::<_, Option<String>>(offset)?, r.get::<_, Option<i64>>(offset + 1)?, r.get::<_, Option<i64>>(offset + 2)?) {
        // Older lifetime orders recorded the whole license before separate seats existed.
        (Some(kind), Some(seats), Some(expires)) if expires >= crate::billing::LIFETIME_EXPIRES && r.get::<_, Option<i64>>(offset + 3)?.is_none() => {
            Some(License { kind, seats: 0, expires: 0, lifetime_seats: seats })
        }
        (Some(kind), Some(seats), Some(expires)) => Some(License { kind, seats, expires, lifetime_seats: r.get::<_, Option<i64>>(offset + 3)?.unwrap_or(0) }),
        _ => None,
    })
}

fn row_order(r: &rusqlite::Row<'_>) -> rusqlite::Result<Order> {
    Ok(Order {
        id: r.get(0)?,
        email: r.get(1)?,
        seats: r.get(2)?,
        amount: r.get(3)?,
        currency: r.get(4)?,
        status: r.get(5)?,
        created: r.get(6)?,
        paid_at: r.get(7)?,
        method: r.get(8)?,
        note: r.get(9)?,
        plan: r.get(11)?,
        mode: r.get(12)?,
        manual_review: r.get(13)?,
    })
}

fn row_account(r: &rusqlite::Row<'_>) -> rusqlite::Result<Account> {
    Ok(Account {
        id: r.get(0)?,
        email: r.get(1)?,
        created: r.get(2)?,
        plan: r.get(3)?,
        key_hash: r.get(4)?,
        key_tail: r.get(5)?,
        key_issued: r.get(6)?,
        disabled: r.get::<_, i64>(7)? != 0,
    })
}

#[cfg(test)]
mod settlement_tests {
    use super::*;

    #[test]
    fn stale_quotes_expire_and_new_orders_make_room() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("ttl@example.com", "hash", "tail", 100).unwrap();
        store.ensure_license(account.id, 100, 3600).unwrap();
        store.create_order("old", account.id, "year", "add", 1, 3000, "CNY", 100, None).unwrap();
        assert!(store.settle_order("old", Some("bank"), "", 100 + ORDER_TTL + 1, 3600).unwrap().is_none(), "an expired quote is not confirmed");
        assert_eq!(store.order("old").unwrap().unwrap().0.status, "expired");
        let now = 100 + 2 * ORDER_TTL;
        for (i, id) in ["a", "b", "c"].iter().enumerate() {
            store.make_room_for_order(account.id, now + i as i64).unwrap();
            store.create_order(id, account.id, "year", "add", 1, 3000, "CNY", now + i as i64, None).unwrap();
        }
        store.make_room_for_order(account.id, now + 10).unwrap();
        assert_eq!(store.order("a").unwrap().unwrap().0.status, "canceled", "the oldest gives way");
        assert_eq!(store.order("c").unwrap().unwrap().0.status, "pending");
        assert!(store.settle_order("c", Some("bank"), "", now + 20, 3600).unwrap().is_some(), "a fresh quote is confirmed");
    }

    #[test]
    fn unpaid_quotes_stop_waiting_on_the_admin() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("quote@example.com", "hash", "tail", 100).unwrap();
        store.ensure_license(account.id, 100, 3600).unwrap();
        store.create_order("stale", account.id, "year", "add", 1, 3000, "CNY", 100, None).unwrap();
        store.create_order("fresh", account.id, "year", "add", 1, 3000, "CNY", 100 + ORDER_TTL, None).unwrap();
        let now = 100 + ORDER_TTL + 10;
        assert_eq!(store.stats(now).unwrap().orders_pending, 2);
        assert_eq!(store.expire_quotes(now).unwrap(), 1);
        assert_eq!(store.order("stale").unwrap().unwrap().0.status, "expired");
        assert_eq!(store.order("fresh").unwrap().unwrap().0.status, "pending");
        assert_eq!(store.stats(now).unwrap().orders_pending, 1, "only a payable order waits on the admin");
    }

    #[test]
    fn accounts_sort_by_a_listed_column_before_paging() {
        let store = Store::open(":memory:").unwrap();
        for (email, paid) in [("b@x", 100), ("a@x", 300), ("c@x", 200)] {
            let a = store.create_account(email, "hash", "tail", 100).unwrap();
            store.ensure_license(a.id, 100, 3600).unwrap();
            store.create_order(email, a.id, "year", "add", 1, paid, "CNY", 100, None).unwrap();
            store.settle_order(email, Some("bank"), "", 200, 3600).unwrap().unwrap();
        }
        let emails = |sort: &str, ascending: bool, limit, offset| {
            store
                .list_accounts_by("", "", 300, limit, offset, &account_order(sort, ascending))
                .unwrap()
                .into_iter()
                .map(|r| (r.email, r.paid))
                .collect::<Vec<_>>()
        };
        let of = |list: &[(&str, i64)]| list.iter().map(|(e, p)| (e.to_string(), *p)).collect::<Vec<_>>();
        assert_eq!(emails("paid", false, 10, 0), of(&[("a@x", 300), ("c@x", 200), ("b@x", 100)]));
        assert_eq!(emails("email", true, 1, 1), of(&[("b@x", 100)]), "sorted before the page is cut");
        assert_eq!(account_order("email; DROP TABLE accounts", true), "a.created DESC");
        assert_eq!(store.license_state(store.account("a@x").unwrap().unwrap().id, 300).unwrap(), "year");
        let trial = store.create_account("t@x", "hash", "tail", 300).unwrap();
        store.ensure_license(trial.id, 300, 3600).unwrap();
        assert_eq!(store.stats(301).unwrap().expiring_7d, 0, "a trial ending is not a renewal to chase");
    }

    #[test]
    fn the_account_list_and_the_licence_mix_name_licences_alike() {
        let store = Store::open(":memory:").unwrap();
        let now = 10_000;
        for (email, kind, expires, lifetime) in [
            ("trial@x", "trial", now + 1, 0),
            ("ended@x", "trial", now - 1, 0),
            ("year@x", "paid", now + 1, 0),
            ("lapsed@x", "paid", now - 1, 0),
            ("life@x", "paid", now - 1, 2),
            ("both@x", "paid", now + 1, 1),
        ] {
            let a = store.create_account(email, "hash", "tail", 100).unwrap();
            store
                .db()
                .execute(
                    "INSERT INTO licenses (account_id, kind, seats, expires, lifetime_seats, updated) VALUES (?1, ?2, 1, ?3, ?4, 100)",
                    params![a.id, kind, expires, lifetime],
                )
                .unwrap();
        }
        store.create_account("none@x", "hash", "tail", 100).unwrap();
        let listed: std::collections::HashMap<String, String> =
            store.list_accounts("", "", now, 50, 0).unwrap().into_iter().map(|r| (r.email, r.state)).collect();
        let expect = [
            ("trial@x", "trial"),
            ("ended@x", "trial_expired"),
            ("year@x", "year"),
            ("lapsed@x", "paid_expired"),
            ("life@x", "lifetime"),
            ("both@x", "lifetime_year"),
            ("none@x", "none"),
        ];
        for (email, state) in expect {
            assert_eq!(listed[email], state, "{email}");
        }
        let (mix, _) = store.license_breakdown(now).unwrap();
        for (_, state) in expect.iter().filter(|(_, s)| *s != "none") {
            assert!(mix.iter().any(|b| b.label == *state && b.count == 1), "{state} in {mix:?}");
        }
    }

    #[test]
    fn payment_and_refund_failures_roll_back_status_snapshot_and_license() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("settle@example.com", "hash", "tail", 100).unwrap();
        let trial = store.ensure_license(account.id, 100, 3600).unwrap();
        store.create_order("order", account.id, "year", "add", 2, 6000, "CNY", 100, None).unwrap();
        let fail =
            || store.db().execute_batch("CREATE TRIGGER reject_license BEFORE UPDATE ON licenses BEGIN SELECT RAISE(ABORT, 'injected failure'); END;").unwrap();
        let allow = || store.db().execute_batch("DROP TRIGGER reject_license;").unwrap();
        fail();
        assert!(store.settle_order("order", Some("bank"), "paid", 200, 3600).is_err());
        assert_eq!(store.order("order").unwrap().unwrap().0.status, "pending");
        assert!(store.order_previous("order").unwrap().is_none());
        assert_eq!(store.license(account.id).unwrap().unwrap().expires, trial.expires);
        allow();
        let paid = store.settle_order("order", Some("bank"), "paid", 200, 3600).unwrap().unwrap();
        assert_eq!(paid.seats, 2);
        assert!(store.settle_order("order", Some("bank"), "again", 201, 3600).unwrap().is_none());
        fail();
        assert!(store.settle_order("order", None, "refund", 300, 3600).is_err());
        assert_eq!(store.order("order").unwrap().unwrap().0.status, "paid");
        assert_eq!(store.license(account.id).unwrap().unwrap().expires, paid.expires);
        allow();
        let restored = store.settle_order("order", None, "refund", 300, 3600).unwrap().unwrap();
        assert_eq!((restored.kind, restored.seats, restored.expires), (trial.kind, trial.seats, trial.expires));
        assert_eq!(store.order("order").unwrap().unwrap().0.status, "refunded");
    }

    #[test]
    fn refunds_replay_out_of_order_and_preserve_admin_edits_and_extensions() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("refund@example.com", "hash", "tail", 100).unwrap();
        let trial = store.ensure_license(account.id, 100, 3600).unwrap();
        for id in ["first", "second", "legacy"] {
            store.create_order(id, account.id, "lifetime", "add", 1, 10800, "CNY", 100, None).unwrap();
        }
        store.settle_order("first", Some("bank"), "", 200, 3600).unwrap().unwrap();
        store.settle_order("second", Some("bank"), "", 201, 3600).unwrap().unwrap();
        let remaining = store.settle_order("first", None, "", 300, 3600).unwrap().unwrap();
        assert_eq!(remaining.lifetime_seats, 1);
        let edited = License { lifetime_seats: 5, ..remaining };
        store.set_license(account.id, &edited, 301).unwrap();
        assert_eq!(store.settle_order("second", None, "", 302, 3600).unwrap(), Some(edited));
        assert!(store.settle_order("first", None, "", 303, 3600).unwrap().is_none());
        store.set_license(account.id, &trial, 304).unwrap();
        store.create_order("year", account.id, "year", "add", 1, 3600, "CNY", 305, None).unwrap();
        store.settle_order("year", Some("bank"), "", 306, 3600).unwrap();
        assert!(store.extend_license(account.id, 7, 307).unwrap());
        let restored = store.settle_order("year", None, "", 308, 3600).unwrap().unwrap();
        assert_eq!(restored.expires, trial.expires + 7 * 86400);
        store.update_order("legacy", "pending", "paid", Some(200), "bank", "").unwrap();
        assert!(store.settle_order("legacy", None, "", 309, 3600).unwrap().is_none());
    }

    #[test]
    fn legacy_migration_preserves_rights_and_marks_ambiguous_orders() {
        let mut db = Connection::open_in_memory().unwrap();
        db.execute_batch(SCHEMA).unwrap();
        for migration in &MIGRATIONS[..10] {
            db.execute_batch(migration).unwrap();
        }
        db.execute_batch("INSERT INTO accounts (id, email, created, key_hash, key_tail, key_issued) VALUES (1, 'known@example.com', 100, 'hash', 'tail', 100), (2, 'unknown@example.com', 100, 'hash', 'tail', 100);
            INSERT INTO licenses (account_id, kind, seats, expires, updated, lifetime_seats) VALUES (1, 'paid', 0, 0, 200, 2), (2, 'paid', 0, 0, 200, 5);
            INSERT INTO orders (id, account_id, seats, amount, currency, status, created, paid_at, plan, prev_kind, prev_seats, prev_expires, prev_lifetime) VALUES
                ('a', 1, 1, 10800, 'CNY', 'paid', 100, 200, 'lifetime', 'trial', 1, 3700, 0),
                ('b', 1, 1, 10800, 'CNY', 'paid', 100, 201, 'lifetime', 'paid', 0, 0, 1),
                ('unknown', 2, 1, 10800, 'CNY', 'paid', 100, 200, 'lifetime', NULL, NULL, NULL, NULL);").unwrap();
        let tx = db.transaction().unwrap();
        tx.execute_batch(MIGRATIONS[10]).unwrap();
        crate::entitlement::migrate(&tx).unwrap();
        tx.commit().unwrap();
        let store = Store { db: Mutex::new(db) };
        assert!(!store.order("a").unwrap().unwrap().0.manual_review);
        assert!(store.order("unknown").unwrap().unwrap().0.manual_review);
        assert_eq!(store.license(2).unwrap().unwrap().lifetime_seats, 5);
        assert_eq!(store.settle_order("a", None, "", 300, 3600).unwrap().unwrap().lifetime_seats, 1);
        assert_eq!(store.settle_order("b", None, "", 301, 3600).unwrap().unwrap(), License::term("trial", 1, 3700));
        assert!(store.settle_order("unknown", None, "", 302, 3600).unwrap().is_none());
    }

    #[test]
    fn concurrent_payments_stack_without_lost_updates() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("parallel@example.com", "hash", "tail", 100).unwrap();
        for id in ["first", "second"] {
            store.create_order(id, account.id, "lifetime", "add", 1, 10800, "CNY", 100, None).unwrap();
        }
        std::thread::scope(|scope| {
            for id in ["first", "second"] {
                let store = &store;
                scope.spawn(move || assert!(store.settle_order(id, Some("bank"), "", 200, 3600).unwrap().is_some()));
            }
        });
        assert_eq!(store.license(account.id).unwrap().unwrap().lifetime_seats, 2);
    }
}

#[cfg(test)]
mod login_tests {
    use super::*;

    fn login(store: &Store, account: &Account, token: &str, device: Option<&str>) -> Result<LoginOutcome> {
        store.login(LoginRequest {
            account,
            token_mac: token,
            device: device.map(|id| LoginDevice { id, name: "Mac", model: "", os: "" }),
            now: 100,
            expires: 200,
            trial_seconds: 3600,
        })
    }

    #[test]
    fn key_rotation_disable_and_deletion_win_over_an_inflight_verification() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("key@example.com", "old hash", "tail", 10).unwrap();
        assert!(store.replace_key(&account, "new hash", "tail", 20, None).unwrap());
        assert_eq!(login(&store, &account, "stale", Some("Mac")).unwrap(), LoginOutcome::InvalidCredentials);
        let account = store.account_by_id(account.id).unwrap().unwrap();
        store.set_disabled(account.id, true).unwrap();
        assert_eq!(login(&store, &account, "disabled", None).unwrap(), LoginOutcome::Disabled);
        store.delete_account(account.id, &account.email).unwrap();
        assert_eq!(login(&store, &account, "deleted", None).unwrap(), LoginOutcome::InvalidCredentials);
    }

    #[test]
    fn simultaneous_device_logins_cannot_exceed_seats_or_reuse_a_trial() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("seat@example.com", "hash", "tail", 10).unwrap();
        let results = std::thread::scope(|scope| {
            let a = scope.spawn(|| login(&store, &account, "token1", Some("Mac1")).unwrap());
            let b = scope.spawn(|| login(&store, &account, "token2", Some("Mac2")).unwrap());
            [a.join().unwrap(), b.join().unwrap()]
        });
        assert_eq!(results.iter().filter(|r| matches!(r, LoginOutcome::SignedIn { .. })).count(), 1);
        assert!(results.contains(&LoginOutcome::SeatsFull));
        assert_eq!(store.device_count(account.id).unwrap(), 1);
        let a = store.create_account("trial1@example.com", "hash", "tail", 10).unwrap();
        let b = store.create_account("trial2@example.com", "hash", "tail", 10).unwrap();
        let results = std::thread::scope(|scope| {
            let a = scope.spawn(|| login(&store, &a, "trial1", Some("same Mac")).unwrap());
            let b = scope.spawn(|| login(&store, &b, "trial2", Some("same Mac")).unwrap());
            [a.join().unwrap(), b.join().unwrap()]
        });
        assert_eq!(results.iter().filter(|r| matches!(r, LoginOutcome::SignedIn { .. })).count(), 1);
        assert!(results.contains(&LoginOutcome::TrialUsed));
    }

    #[test]
    fn failed_session_insert_rolls_back_the_device_trial_marker_and_license() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("rollback@example.com", "hash", "tail", 10).unwrap();
        store.db().execute_batch("CREATE TRIGGER reject_session BEFORE INSERT ON sessions BEGIN SELECT RAISE(ABORT, 'injected failure'); END;").unwrap();
        assert!(login(&store, &account, "token", Some("Mac")).is_err());
        assert_eq!(store.device_count(account.id).unwrap(), 0);
        assert!(store.license(account.id).unwrap().is_none());
        assert_eq!(store.db().query_row("SELECT COUNT(*) FROM trial_devices", [], |r| r.get::<_, i64>(0)).unwrap(), 0);
        store.db().execute_batch("DROP TRIGGER reject_session").unwrap();
        assert_eq!(login(&store, &account, "token", Some("Mac")).unwrap(), LoginOutcome::SignedIn { new_device: true });
        assert_eq!(login(&store, &account, "again", Some("Mac")).unwrap(), LoginOutcome::SignedIn { new_device: false });
    }

    #[test]
    fn ensuring_a_trial_never_replaces_an_existing_paid_license() {
        let store = Store::open(":memory:").unwrap();
        let account = store.create_account("paid@example.com", "hash", "tail", 10).unwrap();
        let paid = License { kind: "paid".into(), seats: 2, expires: 1000, lifetime_seats: 3 };
        store.set_license(account.id, &paid, 10).unwrap();
        assert_eq!(store.ensure_license(account.id, 100, 3600).unwrap(), paid);
    }
}

#[cfg(test)]
mod review_tests {
    use super::*;

    #[test]
    fn recovery_revocation_expiry_and_disable_win_over_inflight_key_rotation() {
        for action in ["recovery", "revoke", "expire", "disable", "key-change"] {
            let store = Store::open(":memory:").unwrap();
            let account = store.create_account("race@example.com", "old", "tail", 10).unwrap();
            assert!(matches!(
                store.login(LoginRequest { account: &account, token_mac: "caller", device: None, now: 10, expires: 30, trial_seconds: 3600 }).unwrap(),
                LoginOutcome::SignedIn { .. }
            ));
            // Capture the authenticated account before hashing, then let the owner's action
            // complete at precisely the boundary before the replacement transaction.
            match action {
                "recovery" => {
                    assert!(store.replace_key(&account, "recovered", "tail", 20, None).unwrap());
                }
                "revoke" => {
                    store.delete_session("caller").unwrap();
                }
                "expire" => {}
                "disable" => {
                    store.set_disabled(account.id, true).unwrap();
                }
                "key-change" => {
                    store.db().execute("UPDATE accounts SET key_hash = 'changed' WHERE id = ?1", [account.id]).unwrap();
                }
                _ => unreachable!(),
            }
            assert!(!store.replace_key(&account, "attacker", "tail", if action == "expire" { 31 } else { 20 }, Some("caller")).unwrap(), "{action}");
            assert_ne!(store.account_by_id(account.id).unwrap().unwrap().key_hash, "attacker");
        }
    }

    #[test]
    fn trial_identity_survives_deletion_even_when_all_accounts_are_gone() {
        let store = Store::open(":memory:").unwrap();
        for i in 0..3 {
            let account = store.create_account("again@example.com", "hash", "tail", 10).unwrap();
            assert_eq!(account.id, i + 1);
            let outcome = store
                .login(LoginRequest {
                    account: &account,
                    token_mac: "token",
                    device: Some(LoginDevice { id: "same-Mac", name: "Mac", model: "", os: "" }),
                    now: 10,
                    expires: 100,
                    trial_seconds: 3600,
                })
                .unwrap();
            assert_eq!(outcome, if i == 0 { LoginOutcome::SignedIn { new_device: true } } else { LoginOutcome::TrialUsed });
            store.delete_account(account.id, &account.email).unwrap();
        }
    }

    #[test]
    fn old_database_copy_migrates_identity_past_deleted_trial_accounts() {
        let path = std::env::temp_dir().join(format!("sluice-identity-{}.db", rand::random::<u64>()));
        let copy = path.with_extension("copy.db");
        {
            let db = Connection::open(&path).unwrap();
            db.execute_batch(SCHEMA).unwrap();
            for migration in &MIGRATIONS[..11] {
                db.execute_batch(migration).unwrap();
            }
            db.pragma_update(None, "user_version", 11).unwrap();
            db.execute_batch(
                "INSERT INTO accounts (id, email, created, key_hash, key_tail, key_issued) VALUES (1, 'surviving@example.com', 10, 'hash', 'tail', 10);
                INSERT INTO trial_devices VALUES ('historic-Mac', 50, 10);",
            )
            .unwrap();
            db.execute("VACUUM INTO ?1", [copy.to_str().unwrap()]).unwrap();
        }
        let store = Store::open(copy.to_str().unwrap()).unwrap();
        assert_eq!(store.account("surviving@example.com").unwrap().unwrap().id, 1);
        let account = store.create_account("new@example.com", "hash", "tail", 10).unwrap();
        assert_eq!(account.id, 51);
        assert_eq!(
            store
                .login(LoginRequest {
                    account: &account,
                    token_mac: "token",
                    device: Some(LoginDevice { id: "historic-Mac", name: "Mac", model: "", os: "" }),
                    now: 10,
                    expires: 100,
                    trial_seconds: 3600
                })
                .unwrap(),
            LoginOutcome::TrialUsed
        );
        store.delete_account(account.id, &account.email).unwrap();
        drop(store);
        let store = Store::open(copy.to_str().unwrap()).unwrap();
        assert_eq!(store.create_account("later@example.com", "hash", "tail", 10).unwrap().id, 52);
        drop(store);
        for file in [path, copy] {
            std::fs::remove_file(file).unwrap();
        }
    }

    #[test]
    fn upgrade_quotes_reject_every_ledger_change_and_unbound_legacy_orders() {
        for change in ["admin", "refund", "extension", "legacy", "none"] {
            let store = Store::open(":memory:").unwrap();
            let account = store.create_account("quote@example.com", "hash", "tail", 100).unwrap();
            store.create_order("purchase", account.id, "year", "add", 1, 3600, "CNY", 100, None).unwrap();
            store.settle_order("purchase", Some("bank"), "", 100, 3600).unwrap().unwrap();
            let (_, revision) = store.license_quote(account.id, 100, 3600).unwrap();
            store
                .create_order("upgrade", account.id, "lifetime", "upgrade", 2, 18000, "CNY", 100, if change == "legacy" { None } else { Some(revision) })
                .unwrap();
            match change {
                "admin" => {
                    let license = store.license(account.id).unwrap().unwrap();
                    store.set_license(account.id, &license, 100).unwrap();
                }
                "refund" => {
                    store.settle_order("purchase", None, "", 100, 3600).unwrap().unwrap();
                }
                "extension" => {
                    assert!(store.extend_license(account.id, 1, 100).unwrap());
                }
                _ => {}
            }
            let before = store.license(account.id).unwrap().unwrap();
            let settled = store.settle_order("upgrade", Some("bank"), "", 101, 3600).unwrap();
            if change == "none" {
                assert_eq!(settled.unwrap().lifetime_seats, 2);
            } else {
                assert!(settled.is_none(), "{change}");
                assert_eq!(store.order("upgrade").unwrap().unwrap().0.status, "pending");
                assert_eq!(store.license(account.id).unwrap().unwrap(), before);
            }
        }
    }
}
