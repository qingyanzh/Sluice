//! Append-only entitlement operations. `licenses` is a projection, never the history.
use crate::store::License;
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};

#[derive(Serialize, Deserialize)]
pub(crate) enum Entry {
    Baseline(License),
    Purchase { plan: String, mode: String, seats: i64 },
    Admin(License),
    Extension(i64),
    Refund,
}

pub(crate) fn current(db: &Connection, account: i64) -> Result<Option<License>> {
    Ok(db
        .query_row("SELECT kind, seats, expires, lifetime_seats FROM licenses WHERE account_id = ?1", [account], |r| {
            Ok(License { kind: r.get(0)?, seats: r.get(1)?, expires: r.get(2)?, lifetime_seats: r.get(3)? })
        })
        .optional()?)
}

pub(crate) fn append(db: &Connection, account: i64, at: i64, order: Option<&str>, entry: &Entry) -> Result<()> {
    let kind = match entry {
        Entry::Baseline(_) => "baseline",
        Entry::Purchase { .. } => "purchase",
        Entry::Admin(_) => "admin",
        Entry::Extension(_) => "extension",
        Entry::Refund => "refund",
    };
    db.execute(
        "INSERT INTO entitlements (account_id, at, kind, order_id, payload) VALUES (?1, ?2, ?3, ?4, ?5)",
        params![account, at, kind, order, serde_json::to_string(entry)?],
    )?;
    Ok(())
}

pub(crate) fn project(db: &Connection, account: i64, now: i64) -> Result<License> {
    let mut license = None;
    // Refunded purchases are omitted even when their refund appears later in the ledger.
    let mut stmt = db.prepare("SELECT e.at, e.payload FROM entitlements e WHERE e.account_id = ?1
        AND NOT (e.kind = 'purchase' AND EXISTS (SELECT 1 FROM entitlements r WHERE r.account_id = e.account_id AND r.order_id = e.order_id AND r.kind = 'refund')) ORDER BY e.id")?;
    let rows = stmt.query_map([account], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
    for row in rows {
        let (at, payload) = row?;
        match serde_json::from_str::<Entry>(&payload)? {
            Entry::Baseline(value) | Entry::Admin(value) => license = Some(value),
            Entry::Purchase { plan, mode, seats } => {
                crate::billing::apply_to(license.as_mut().ok_or_else(|| anyhow::anyhow!("missing entitlement baseline"))?, &plan, &mode, seats, at)
            }
            Entry::Extension(seconds) => {
                let value = license.as_mut().ok_or_else(|| anyhow::anyhow!("missing entitlement baseline"))?;
                // An extension belongs to the term, even if refunding its purchase removes
                // its seats. It cannot turn lifetime seats into a term license.
                value.expires = value.expires.max(at).saturating_add(seconds);
            }
            Entry::Refund => {}
        }
    }
    let license = license.ok_or_else(|| anyhow::anyhow!("missing entitlement baseline"))?;
    db.execute("INSERT INTO licenses (account_id, kind, seats, expires, lifetime_seats, updated) VALUES (?1, ?2, ?3, ?4, ?5, ?6)
        ON CONFLICT(account_id) DO UPDATE SET kind = excluded.kind, seats = excluded.seats, expires = excluded.expires, lifetime_seats = excluded.lifetime_seats, updated = excluded.updated",
        params![account, license.kind, license.seats, license.expires, license.lifetime_seats, now])?;
    Ok(license)
}

/// Old snapshots prove a chain only if each predecessor and the final projection agree.
/// Unknown history is retained as a baseline and explicitly marked, never guessed.
pub(crate) fn migrate(db: &Connection) -> Result<()> {
    let accounts = db
        .prepare("SELECT account_id, updated FROM licenses")?
        .query_map([], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?)))?
        .collect::<Result<Vec<_>, _>>()?;
    for (account, updated) in accounts {
        let current = current(db, account)?.expect("selected license");
        let orders = db.prepare("SELECT id, plan, mode, seats, paid_at, status, prev_kind, prev_seats, prev_expires, prev_lifetime FROM orders WHERE account_id = ?1 AND status IN ('paid', 'refunded') ORDER BY paid_at, rowid")?
            .query_map([account], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, String>(2)?, r.get::<_, i64>(3)?, r.get::<_, Option<i64>>(4)?, r.get::<_, String>(5)?, crate::store::row_previous_license_at(r, 6)?)))?
            .collect::<Result<Vec<_>, _>>()?;
        let baseline = orders.iter().find(|o| o.5 == "paid").and_then(|o| o.6.clone()).unwrap_or_else(|| current.clone());
        let mut computed = baseline.clone();
        let mut known = true;
        for (_, plan, mode, seats, at, status, previous) in &orders {
            if status == "refunded" {
                continue;
            }
            if previous.as_ref() != Some(&computed)
                || at.is_none()
                || !matches!(plan.as_str(), "year" | "lifetime")
                || !matches!(mode.as_str(), "add" | "upgrade")
                || !(1..=3).contains(seats)
            {
                known = false;
                break;
            }
            crate::billing::apply_to(&mut computed, plan, mode, *seats, at.unwrap());
        }
        known &= computed == current;
        append(db, account, updated, None, &Entry::Baseline(if known { baseline } else { current }))?;
        for (id, plan, mode, seats, at, status, previous) in orders {
            if !known || at.is_none() || previous.is_none() {
                db.execute("UPDATE orders SET manual_review = 1 WHERE id = ?1", [&id])?;
                continue;
            }
            append(db, account, at.unwrap(), Some(&id), &Entry::Purchase { plan, mode, seats })?;
            if status == "refunded" {
                append(db, account, updated, Some(&id), &Entry::Refund)?;
            }
        }
        project(db, account, updated)?;
    }
    // Paid records without a license cannot be reconstructed either.
    db.execute("UPDATE orders SET manual_review = 1 WHERE status IN ('paid', 'refunded') AND NOT EXISTS (SELECT 1 FROM entitlements e WHERE e.order_id = orders.id AND e.kind = 'purchase')", [])?;
    Ok(())
}
