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
