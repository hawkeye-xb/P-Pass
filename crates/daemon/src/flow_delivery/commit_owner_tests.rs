use super::*;

// Keep the actual commit guard alive past the timeout. No sleep or scheduler race.
async fn check_commit_owner(suspend: bool) {
    let tasks = FlowTaskRegistry::default();
    let key = TupleSlotKey {
        peer: [3; 32],
        pairing_id: "epoch".into(),
        queue_sequence: 9,
    };
    let generation = tasks.next_gen();
    let mut slot = TupleAttemptSlot::empty();
    slot.reserved_gen = generation;
    tasks.slots.lock().unwrap().insert(key.clone(), slot);
    let (_, cancel, exited) = tasks
        .install_task_if_reserved(
            &key,
            generation,
            "old".into(),
            TupleOwnerPhase::ActiveDelivery,
        )
        .unwrap();
    let guard = tasks.enter_commit(&key, generation).unwrap();
    let exit = TaskExit {
        tasks: tasks.clone(),
        key: key.clone(),
        owner_gen: generation,
        exited: exited.clone(),
    };
    tokio::time::timeout(std::time::Duration::from_secs(3), async {
        if suspend {
            assert!(matches!(
                tasks.suspend_matching_lease(&key, "old").await,
                Err(DeliveryError::CommitPending)
            ));
        } else {
            let (offer, reserve, cancel) = tokio::join!(
                tasks.wait_until_not_committing(&key),
                tasks.reserve_and_stop_previous(&key),
                tasks.cancel_for_tuple(&key, "old"),
            );
            assert!(matches!(offer, Err(DeliveryError::CommitPending)));
            assert!(matches!(reserve, Err(DeliveryError::CommitPending)));
            assert!(matches!(cancel, Err(DeliveryError::CommitPending)));
        }
    })
    .await
    .expect("commit wait must stay bounded");
    assert!(
        !cancel.is_cancelled(),
        "a timeout cannot revoke commit ownership"
    );
    assert!(!exited.is_cancelled(), "a timeout is not an exit");
    assert!(tasks.slots.lock().unwrap()[&key].committing);
    assert!(tasks.enter_commit(&key, generation).is_none());
    drop(guard);
    drop(exit);
    assert!(exited.is_cancelled());
    assert!(!tasks.slots.lock().unwrap().contains_key(&key));
    let next = tasks.reserve_and_stop_previous(&key).await.unwrap();
    assert!(tasks
        .install_task_if_reserved(&key, next, "new".into(), TupleOwnerPhase::ActiveDelivery)
        .is_some());
    assert!(tasks.enter_commit(&key, next).is_some());
}

#[tokio::test]
async fn commit_owner_survives_offer_timeout() {
    check_commit_owner(false).await;
}

#[tokio::test]
async fn commit_owner_survives_suspend_timeout() {
    check_commit_owner(true).await;
}
