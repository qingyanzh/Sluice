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
        store.list_accounts_by("", "", 300, limit, offset, &account_order(sort, ascending)).unwrap().into_iter().map(|r| (r.email, r.paid)).collect::<Vec<_>>()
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
    let listed: std::collections::HashMap<String, String> = store.list_accounts("", "", now, 50, 0).unwrap().into_iter().map(|r| (r.email, r.state)).collect();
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
