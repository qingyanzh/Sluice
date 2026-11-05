//! SQLite storage. One file holds accounts, pending codes, sessions and devices.
//! Times are Unix seconds. Secrets are never stored in plain text.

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

#[derive(Debug, Clone)]
pub struct Account {
    pub id: i64,
    pub email: String,
    pub created: i64,
    pub plan: String,
    pub key_hash: String,
    pub key_tail: String,
    pub key_issued: i64,
}

#[derive(Debug, Clone, serde::Serialize)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub kind: String,
    pub last: i64,
}

#[derive(Debug, Clone)]
pub struct Session {
    pub account_id: i64,
    pub device_id: Option<String>,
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
        let db = if path == ":memory:" { Connection::open_in_memory()? } else { Connection::open(path)? };
        db.execute_batch(SCHEMA)?;
        Ok(Store { db: Mutex::new(db) })
    }

    fn db(&self) -> std::sync::MutexGuard<'_, Connection> {
        self.db.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn account(&self, email: &str) -> Result<Option<Account>> {
        Ok(self.db().query_row(
            "SELECT id, email, created, plan, key_hash, key_tail, key_issued FROM accounts WHERE email = ?1",
            [email],
            row_account,
        ).optional()?)
    }

    pub fn account_by_id(&self, id: i64) -> Result<Option<Account>> {
        Ok(self.db().query_row(
            "SELECT id, email, created, plan, key_hash, key_tail, key_issued FROM accounts WHERE id = ?1",
            [id],
            row_account,
        ).optional()?)
    }

    pub fn create_account(&self, email: &str, key_hash: &str, key_tail: &str, now: i64) -> Result<Account> {
        let db = self.db();
        db.execute(
            "INSERT INTO accounts (email, created, key_hash, key_tail, key_issued) VALUES (?1, ?2, ?3, ?4, ?2)",
            params![email, now, key_hash, key_tail],
        )?;
        let id = db.last_insert_rowid();
        drop(db);
        Ok(self.account_by_id(id)?.expect("inserted account"))
    }

    /// Replaces the key and ends every session except `keep`.
    pub fn replace_key(&self, account_id: i64, key_hash: &str, key_tail: &str, now: i64, keep: Option<&str>) -> Result<()> {
        let mut db = self.db();
        let tx = db.transaction()?;
        tx.execute("UPDATE accounts SET key_hash = ?2, key_tail = ?3, key_issued = ?4 WHERE id = ?1", params![account_id, key_hash, key_tail, now])?;
        tx.execute("DELETE FROM sessions WHERE account_id = ?1 AND token_mac IS NOT ?2", params![account_id, keep])?;
        tx.execute("DELETE FROM devices WHERE account_id = ?1", [account_id])?;
        tx.commit()?;
        Ok(())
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
        let row: Option<(String, i64, i64)> = db.query_row(
            "SELECT code_mac, expires, attempts FROM codes WHERE email = ?1 AND purpose = ?2",
            params![email, purpose],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        ).optional()?;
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

    pub fn create_session(&self, token_mac: &str, account_id: i64, device_id: Option<&str>, now: i64, expires: i64) -> Result<()> {
        self.db().execute(
            "INSERT INTO sessions (token_mac, account_id, device_id, created, last_seen, expires) VALUES (?1, ?2, ?3, ?4, ?4, ?5)",
            params![token_mac, account_id, device_id, now, expires],
        )?;
        Ok(())
    }

    /// The live session for a token, extending a web session's expiry (sliding window).
    pub fn touch_session(&self, token_mac: &str, now: i64, web_ttl: i64) -> Result<Option<Session>> {
        let db = self.db();
        let row: Option<(i64, Option<String>, i64)> = db.query_row(
            "SELECT account_id, device_id, expires FROM sessions WHERE token_mac = ?1",
            [token_mac],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        ).optional()?;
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

    /// Records a device and reports whether it is new to the account.
    pub fn upsert_device(&self, account_id: i64, id: &str, name: &str, model: &str, os: &str, now: i64) -> Result<bool> {
        let db = self.db();
        let known: bool = db.query_row("SELECT 1 FROM devices WHERE account_id = ?1 AND id = ?2", params![account_id, id], |_| Ok(true)).optional()?.unwrap_or(false);
        db.execute(
            "INSERT INTO devices (id, account_id, name, model, os, created, last_seen) VALUES (?2, ?1, ?3, ?4, ?5, ?6, ?6)
             ON CONFLICT(account_id, id) DO UPDATE SET name = excluded.name, model = excluded.model, os = excluded.os, last_seen = excluded.last_seen",
            params![account_id, id, name, model, os, now],
        )?;
        Ok(!known)
    }

    /// Devices (Macs) and, when any web session is live, one "Web" entry.
    pub fn devices(&self, account_id: i64, now: i64) -> Result<Vec<Device>> {
        let db = self.db();
        let mut stmt = db.prepare("SELECT id, name, last_seen FROM devices WHERE account_id = ?1 ORDER BY last_seen DESC")?;
        let mut devices: Vec<Device> = stmt
            .query_map([account_id], |r| Ok(Device { id: r.get(0)?, name: r.get(1)?, kind: "mac".into(), last: r.get(2)? }))?
            .collect::<Result<_, _>>()?;
        let web: Option<i64> = db.query_row(
            "SELECT MAX(last_seen) FROM sessions WHERE account_id = ?1 AND device_id IS NULL AND expires >= ?2",
            params![account_id, now],
            |r| r.get(0),
        )?;
        if let Some(last) = web {
            devices.insert(0, Device { id: "web".into(), name: "Web".into(), kind: "browser".into(), last });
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

    /// Drops expired codes and sessions.
    pub fn sweep(&self, now: i64) -> Result<()> {
        let db = self.db();
        db.execute("DELETE FROM codes WHERE expires < ?1", [now])?;
        db.execute("DELETE FROM sessions WHERE expires < ?1", [now])?;
        Ok(())
    }
}

fn row_account(r: &rusqlite::Row<'_>) -> rusqlite::Result<Account> {
    Ok(Account { id: r.get(0)?, email: r.get(1)?, created: r.get(2)?, plan: r.get(3)?, key_hash: r.get(4)?, key_tail: r.get(5)?, key_issued: r.get(6)? })
}
