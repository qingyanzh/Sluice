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
        store.create_order("upgrade", account.id, "lifetime", "upgrade", 2, 18000, "CNY", 100, if change == "legacy" { None } else { Some(revision) }).unwrap();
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
