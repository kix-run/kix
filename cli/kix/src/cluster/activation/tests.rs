mod phase_tests {
    use super::super::*;
    use crate::manifest::lifecycle::PHASE_PARTIAL;

    #[test]
    fn begin_marks_anything_that_is_not_already_current() {
        for phase in [
            "",
            PHASE_QUEUED,
            PHASE_SUPERSEDED,
            PHASE_FAILED,
            PHASE_PARTIAL,
            PHASE_DEPLOYING,
        ] {
            assert_eq!(
                phase_on_begin(phase),
                Some(PHASE_DEPLOYING),
                "phase {phase:?} should be marked Deploying",
            );
        }
    }

    #[test]
    fn begin_leaves_the_current_record_alone() {
        // Re-deploying the closure that is already running reuses its record.
        // Demoting it to Deploying and then dying would leave the cluster
        // with no current record at all, and the next deploy would plan as a
        // first deploy: no orphans, no repairs.
        assert_eq!(phase_on_begin(PHASE_ACTIVE), None);
        assert_eq!(phase_on_begin(PHASE_DEGRADED), None);
    }

    #[test]
    fn abort_only_fails_a_record_this_run_marked() {
        assert_eq!(phase_on_abort(PHASE_DEPLOYING), Some(PHASE_FAILED));
        // A record created but never marked can only be ours: `begin` creates
        // it and marks it in two round trips, and a run that dies between the
        // two would otherwise leave it invisible to every reader.
        assert_eq!(phase_on_abort(""), Some(PHASE_FAILED));
        for phase in [
            PHASE_QUEUED,
            PHASE_ACTIVE,
            PHASE_DEGRADED,
            PHASE_SUPERSEDED,
            PHASE_FAILED,
            PHASE_PARTIAL,
        ] {
            assert_eq!(
                phase_on_abort(phase),
                None,
                "phase {phase:?} is not ours to fail",
            );
            assert_eq!(phase_on_end_partial(phase), None, "phase {phase:?}");
        }
        assert_eq!(phase_on_end_partial(PHASE_DEPLOYING), Some(PHASE_PARTIAL));
        assert_eq!(phase_on_end_partial(""), Some(PHASE_PARTIAL));
    }

    #[test]
    fn a_record_that_never_deployed_sorts_by_when_it_failed() {
        let mut record = Record {
            name: "demo-abc".into(),
            failed_at: Some("2026-09-09T10:00:00Z".into()),
            created_at: parse_time("2026-09-09T09:00:00Z"),
            ..Default::default()
        };
        assert_eq!(
            record.retention_time().map(|t| t.to_rfc3339()),
            Some("2026-09-09T10:00:00+00:00".to_string()),
        );

        // No failure timestamp either: fall back to creation, so it is still
        // not retired as UnknownAge on the first gc.
        record.failed_at = None;
        assert_eq!(
            record.retention_time().map(|t| t.to_rfc3339()),
            Some("2026-09-09T09:00:00+00:00".to_string()),
        );

        record.created_at = None;
        assert_eq!(record.retention_time(), None);
    }

    #[test]
    fn deployed_at_wins_over_the_fallbacks() {
        let record = Record {
            name: "demo-abc".into(),
            deployed_at: Some("2026-09-01T00:00:00Z".into()),
            failed_at: Some("2026-09-09T10:00:00Z".into()),
            created_at: parse_time("2026-09-09T09:00:00Z"),
            ..Default::default()
        };
        assert_eq!(
            record.retention_time().map(|t| t.to_rfc3339()),
            Some("2026-09-01T00:00:00+00:00".to_string()),
        );
    }

    #[test]
    fn the_newest_current_record_wins_and_ties_break_on_name() {
        use chrono::{TimeZone, Utc};
        let at = |h| Some(Utc.with_ymd_and_hms(2026, 9, 9, h, 0, 0).unwrap());

        assert_eq!(
            pick_current(vec![
                ("older", at(9), "b".to_string()),
                ("newer", at(11), "a".to_string()),
            ]),
            Some("newer"),
        );

        // Same timestamp: the name decides, so the plan does not depend on
        // the order the apiserver happened to list them in.
        assert_eq!(
            pick_current(vec![
                ("bee", at(9), "b".to_string()),
                ("ay", at(9), "a".to_string()),
            ]),
            Some("ay"),
        );

        // A record with no usable timestamp sorts oldest rather than winning
        // by accident.
        assert_eq!(
            pick_current(vec![
                ("unstamped", None, "a".to_string()),
                ("stamped", at(9), "z".to_string()),
            ]),
            Some("stamped"),
        );

        assert_eq!(pick_current(Vec::<(&str, _, String)>::new()), None);
    }

    /// Superseded and Failed records stay on the cluster beside the current
    /// one; the current one is chosen by phase, then by deploy time.
    #[test]
    fn current_record_skips_records_that_are_not_current() {
        let record = |name: &str, phase: &str, deployed_at: &str| DynamicObject {
            metadata: kube::api::ObjectMeta {
                name: Some(name.into()),
                annotations: Some(
                    [(keys::DEPLOYED_AT.to_string(), deployed_at.to_string())].into(),
                ),
                ..Default::default()
            },
            types: None,
            data: json!({"status": {"phase": phase}}),
        };
        let records = [
            record("c-new-failed", PHASE_FAILED, "2026-09-09T12:00:00Z"),
            record("c-old", PHASE_SUPERSEDED, "2026-09-09T08:00:00Z"),
            record("c-live", PHASE_ACTIVE, "2026-09-09T10:00:00Z"),
            record("c-older", PHASE_SUPERSEDED, "2026-09-09T09:00:00Z"),
        ];
        let current = current_record(&records).and_then(|r| r.metadata.name.as_deref());
        assert_eq!(current, Some("c-live"));
        assert!(current_record(&records[..2]).is_none());
    }

    /// `kix snapshot` and a comparison with the live cluster keep the
    /// current record and every object that is not a record.
    #[test]
    fn keep_current_record_drops_the_other_records() {
        let object = |kind: &str, name: &str, phase: &str| -> DynamicObject {
            let api_version = if kind == crate::manifest::lifecycle::RECORD_KIND {
                keys::API_VERSION
            } else {
                "v1"
            };
            serde_json::from_value(json!({
                "apiVersion": api_version, "kind": kind,
                "metadata": {"name": name},
                "status": {"phase": phase},
            }))
            .unwrap()
        };
        let record = crate::manifest::lifecycle::RECORD_KIND;
        let mut objects = vec![
            object(record, "c-old", PHASE_SUPERSEDED),
            object("ConfigMap", "web", ""),
            object(record, "c-live", PHASE_ACTIVE),
            object(record, "c-failed", PHASE_FAILED),
        ];
        let current = keep_current_record(&mut objects);
        assert_eq!(current.and_then(|r| r.metadata.name), Some("c-live".into()));
        let names: Vec<_> = objects
            .iter()
            .filter_map(|o| o.metadata.name.as_deref())
            .collect();
        assert_eq!(names, ["web", "c-live"]);
    }
}

mod orphans_kept_from_tests {
    use std::collections::BTreeMap;

    use super::super::*;

    /// The status list round-trips through JSON and a malformed entry is
    /// dropped without losing the others.
    #[test]
    fn reads_the_list_and_skips_malformed_entries() {
        let written = vec![KeptOrphanSource {
            activation: "c-v1".into(),
            identity_hash: "abc".into(),
            built_via: Some("/nix/store/abc-activation".into()),
        }];
        let obj: DynamicObject = serde_json::from_value(json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": { "name": "c-v2" },
            "status": {
                "phase": PHASE_ACTIVE,
                (keys::ORPHANS_KEPT_FROM_FIELD): [written[0], { "activation": "no-hash" }],
            },
        }))
        .unwrap();
        assert_eq!(Record::of(&obj).orphans_kept_from, written);
        assert_eq!(
            json!(written[0]),
            json!({"activation": "c-v1", "identityHash": "abc", "builtVia": "/nix/store/abc-activation"})
        );
    }

    /// The Kix that made a deploy is read off its receipt: the deployer's
    /// for a bundle, else the builder's, and none without a receipt.
    #[test]
    fn reads_the_kix_that_deployed() {
        let with = |receipt: serde_json::Value| {
            let obj: DynamicObject = serde_json::from_value(json!({
                "apiVersion": keys::API_VERSION,
                "kind": "Activation",
                "metadata": { "name": "c-v1" },
                "status": { (keys::RECEIPT_FIELD): receipt },
            }))
            .unwrap();
            Record::of(&obj).deployed_with
        };
        assert_eq!(
            with(json!({"builder": {"kixVersion": "0.10.0"}})).as_deref(),
            Some("0.10.0")
        );
        assert_eq!(
            with(json!({"builder": {"kixVersion": "0.9.0"}, "deployer": {"kixVersion": "0.10.1"}}))
                .as_deref(),
            Some("0.10.1")
        );
        assert_eq!(with(json!(null)), None);
    }

    /// The commit of a deploy is read off its receipt's source.
    #[test]
    fn reads_the_commit_that_was_deployed() {
        let obj: DynamicObject = serde_json::from_value(json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": { "name": "c-v1" },
            "status": { (keys::RECEIPT_FIELD): { "source": { "gitCommit": "abc1234def" } } },
        }))
        .unwrap();
        assert_eq!(
            Record::of(&obj).deployed_from.as_deref(),
            Some("abc1234def")
        );
    }

    /// A consumer's pinned interfaces and a platform's published hashes are
    /// read off `spec`; a malformed entry is left out.
    #[test]
    fn reads_interfaces_and_published_hashes() {
        let obj: DynamicObject = serde_json::from_value(json!({
            "apiVersion": keys::API_VERSION,
            "kind": "Activation",
            "metadata": { "name": "c-v1" },
            "spec": {
                "interfaces": {
                    "prod": { "consumer": "acme", "path": "kix-interface/prod.json", "sha256": "aa" },
                    "broken": { "consumer": "acme" },
                },
                "consumers": {
                    "acme": { "interface": "/nix/store/x-kix-interface-acme.json", "sha256": "bb" },
                    "old": { "interface": "/nix/store/y-kix-interface-old.json" },
                },
            },
        }))
        .unwrap();
        let record = Record::of(&obj);
        assert_eq!(
            record.interfaces,
            BTreeMap::from([(
                "prod".to_string(),
                PinnedInterface {
                    consumer: "acme".into(),
                    path: Some("kix-interface/prod.json".into()),
                    sha256: "aa".into(),
                }
            )])
        );
        assert_eq!(
            record.published_interfaces,
            BTreeMap::from([("acme".to_string(), "bb".to_string())])
        );
    }
}

mod retire_plan_tests {
    use super::super::*;
    use chrono::{Duration, TimeZone, Utc};

    fn now() -> chrono::DateTime<Utc> {
        Utc.with_ymd_and_hms(2026, 9, 7, 12, 0, 0).unwrap()
    }

    fn rec(name: &str, deployed_at: &str) -> Record {
        Record {
            name: name.into(),
            deployed_at: Some(deployed_at.into()),
            ..Default::default()
        }
    }

    /// Construct a record deployed `days` days before `now()`.
    fn aged(name: &str, days: i64) -> Record {
        rec(name, &(now() - Duration::days(days)).to_rfc3339())
    }

    fn names(v: &[Record]) -> Vec<&str> {
        v.iter().map(|r| r.name.as_str()).collect()
    }

    fn retired(v: &[Retired]) -> Vec<(&str, RetireReason)> {
        v.iter()
            .map(|r| (r.record.name.as_str(), r.reason.clone()))
            .collect()
    }

    fn older_than_30d() -> RetireReason {
        RetireReason::OlderThan(Duration::days(30))
    }

    fn policy(keep_min: usize, keep_max: usize, keep_for_days: Option<i64>) -> RetentionPolicy {
        RetentionPolicy {
            keep_min,
            keep_max,
            keep_for: keep_for_days.map(Duration::days),
            now: now(),
        }
    }

    #[test]
    fn defaults_keep_ten_and_cap_fifty() {
        assert_eq!((DEFAULT_KEEP_MIN, DEFAULT_KEEP_MAX), (10, 50));
    }

    #[test]
    fn the_floor_keeps_the_newest_whatever_their_age() {
        // Twelve records, one per year: all far older than 30 days.
        let input: Vec<_> = (0..12)
            .map(|i| aged(&format!("c-{i:02}"), 365 * (i + 1)))
            .collect();
        let plan = retire_plan(input, &policy(10, 50, Some(30)));
        assert_eq!(plan.kept.len(), 10);
        assert_eq!(plan.kept[0].name, "c-00", "newest first");
        assert_eq!(
            retired(&plan.retire),
            vec![("c-10", older_than_30d()), ("c-11", older_than_30d())]
        );
    }

    #[test]
    fn the_cap_retires_even_recent_records() {
        // Sixty records deployed in the last hour.
        let input: Vec<_> = (0..60)
            .map(|i| {
                rec(
                    &format!("c-{i:02}"),
                    &(now() - Duration::minutes(i)).to_rfc3339(),
                )
            })
            .collect();
        let plan = retire_plan(input, &policy(10, 50, Some(30)));
        assert_eq!(plan.kept.len(), 50);
        assert_eq!(plan.retire.len(), 10);
        assert!(
            plan.retire
                .iter()
                .all(|r| r.reason == RetireReason::BeyondMax(50))
        );
        assert_eq!(plan.retire[0].record.name, "c-50");
    }

    #[test]
    fn the_age_rule_applies_only_between_floor_and_cap() {
        let input = vec![
            aged("new-a", 1),
            aged("new-b", 2),
            aged("old-c", 40),
            aged("old-d", 400),
        ];
        // Floor 1: new-a kept by floor; new-b kept by age; old-c and old-d
        // retired by age.
        let plan = retire_plan(input.clone(), &policy(1, 50, Some(30)));
        assert_eq!(names(&plan.kept), vec!["new-a", "new-b"]);
        assert_eq!(
            retired(&plan.retire),
            vec![("old-c", older_than_30d()), ("old-d", older_than_30d())]
        );
        // Floor 3: old-c now protected by the floor.
        let plan = retire_plan(input, &policy(3, 50, Some(30)));
        assert_eq!(names(&plan.kept), vec!["new-a", "new-b", "old-c"]);
        assert_eq!(retired(&plan.retire), vec![("old-d", older_than_30d())]);
    }

    #[test]
    fn age_rule_off_keeps_everything_up_to_the_cap() {
        let input: Vec<_> = (0..5)
            .map(|i| aged(&format!("c-{i}"), 1000 * (i + 1)))
            .collect();
        let plan = retire_plan(input, &policy(1, 3, None));
        assert_eq!(names(&plan.kept), vec!["c-0", "c-1", "c-2"]);
        assert_eq!(
            retired(&plan.retire),
            vec![
                ("c-3", RetireReason::BeyondMax(3)),
                ("c-4", RetireReason::BeyondMax(3))
            ]
        );
    }

    /// Construct a record superseded out of `Failed` `days` days before `now()`.
    fn failed(name: &str, days: i64) -> Record {
        Record {
            name: name.into(),
            failed_at: Some((now() - Duration::days(days)).to_rfc3339()),
            ..Default::default()
        }
    }

    /// A good deploy 40 days old, then ten failed deploys. The failed ones
    /// take no place in the floor, so the good one, the only rollback
    /// target, is kept; the failed ones are recent and kept by age.
    #[test]
    fn failed_deploys_do_not_push_the_last_rollback_target_out() {
        let mut input = vec![aged("good", 40)];
        input.extend((1..=10).map(|i| failed(&format!("f{i:02}"), i)));
        let plan = retire_plan(input, &policy(DEFAULT_KEEP_MIN, DEFAULT_KEEP_MAX, Some(30)));
        assert!(plan.retire.is_empty(), "{:?}", retired(&plan.retire));
        assert!(names(&plan.kept).contains(&"good"));

        // Past the age rule a failed record is retired, whatever the floor.
        let plan = retire_plan(
            vec![aged("good", 40), failed("old-failure", 35)],
            &policy(DEFAULT_KEEP_MIN, DEFAULT_KEEP_MAX, Some(30)),
        );
        assert_eq!(names(&plan.kept), vec!["good"]);
        assert_eq!(
            retired(&plan.retire),
            vec![("old-failure", older_than_30d())]
        );
    }

    /// With the age rule off, sixty failed deploys are still capped.
    #[test]
    fn the_cap_holds_for_records_that_never_finished() {
        let input: Vec<_> = (1..=60).map(|i| failed(&format!("f{i:02}"), i)).collect();
        let plan = retire_plan(input, &policy(10, 50, None));
        assert_eq!(plan.kept.len(), 50);
        assert_eq!(plan.retire.len(), 10);
        assert!(
            plan.retire
                .iter()
                .all(|r| r.reason == RetireReason::BeyondMax(50))
        );
        assert_eq!(plan.retire[0].record.name, "f51", "newest first");
    }

    /// Over the cap with both kinds, the failed records go, oldest first,
    /// and no rollback target within the floor is retired.
    #[test]
    fn over_the_cap_the_oldest_failed_records_go_first() {
        let mut input: Vec<_> = (1..=3).map(|i| aged(&format!("good{i}"), i * 10)).collect();
        input.extend((1..=4).map(|i| failed(&format!("f{i}"), i)));
        let plan = retire_plan(input, &policy(2, 4, None));
        assert_eq!(names(&plan.kept), vec!["f1", "good1", "good2", "good3"]);
        let gone: Vec<&str> = plan.retire.iter().map(|r| r.record.name.as_str()).collect();
        assert_eq!(gone, vec!["f2", "f3", "f4"]);
    }

    #[test]
    fn unknown_age_sorts_oldest_and_is_retired_by_the_age_rule_only() {
        let input = vec![
            rec("untimed", ""),
            aged("new", 1),
            rec("garbage-time", "yesterday"),
        ];
        let plan = retire_plan(input.clone(), &policy(1, 50, Some(30)));
        assert_eq!(names(&plan.kept), vec!["new"]);
        assert_eq!(
            retired(&plan.retire),
            vec![
                ("garbage-time", RetireReason::UnknownAge),
                ("untimed", RetireReason::UnknownAge)
            ]
        );
        // With the age rule off they are kept like anything else.
        let plan = retire_plan(input, &policy(1, 50, None));
        assert_eq!(plan.kept.len(), 3);
    }

    #[test]
    fn exactly_the_floor_retires_nothing_and_zero_floor_with_zero_cap_retires_all() {
        let input: Vec<_> = (0..3).map(|i| aged(&format!("c-{i}"), i + 1)).collect();
        let plan = retire_plan(input.clone(), &policy(3, 50, Some(30)));
        assert!(plan.retire.is_empty());
        let plan = retire_plan(input, &policy(0, 0, None));
        assert!(plan.kept.is_empty());
        assert_eq!(plan.retire.len(), 3);
    }

    #[test]
    fn cap_below_floor_is_raised_to_the_floor() {
        let input: Vec<_> = (0..5).map(|i| aged(&format!("c-{i}"), i + 1)).collect();
        let plan = retire_plan(input, &policy(4, 2, None));
        assert_eq!(plan.kept.len(), 4);
        assert_eq!(plan.retire.len(), 1);
    }

    #[test]
    fn order_is_by_parsed_time_not_by_string_or_name() {
        // Different offsets and precision for the timestamps, and names
        // that run the other way round.
        let input = || {
            vec![
                rec("z-oldest", "2026-01-01T00:00:00+00:00"),
                rec("m-middle", "2026-05-01T02:00:00+02:00"),
                rec("a-newest", "2026-09-01T00:00:00.123456+00:00"),
            ]
        };
        // Age rule off, cap not reached: everything kept, newest first.
        let plan = retire_plan(input(), &policy(1, 50, None));
        assert_eq!(names(&plan.kept), vec!["a-newest", "m-middle", "z-oldest"]);
        assert!(plan.retire.is_empty());
        // Cap of one: the two older ones go, oldest last.
        let plan = retire_plan(input(), &policy(1, 1, None));
        assert_eq!(names(&plan.kept), vec!["a-newest"]);
        let rest: Vec<&str> = plan.retire.iter().map(|r| r.record.name.as_str()).collect();
        assert_eq!(rest, vec!["m-middle", "z-oldest"]);
    }

    #[test]
    fn ties_break_on_name() {
        let same = "2026-09-01T00:00:00Z";
        let input = vec![rec("b", same), rec("c", same), rec("a", same)];
        let plan = retire_plan(input, &policy(2, 2, None));
        assert_eq!(names(&plan.kept), vec!["a", "b"]);
        assert_eq!(plan.retire[0].record.name, "c");
    }
}

mod retire_plan_properties {
    use super::super::*;
    use chrono::{Duration, TimeZone, Utc};
    use proptest::prelude::*;

    /// Construct a test record by kind (`0` for a finished deploy, `1` for a
    /// failed deploy, and `2` for a record with only a creation timestamp) and
    /// age in hours before `now()`.
    fn record(i: usize, kind: u8, hours: i64) -> Record {
        let now = Utc.with_ymd_and_hms(2026, 9, 7, 12, 0, 0).unwrap();
        let at = now - Duration::hours(hours);
        let mut record = Record {
            name: format!("r{i:03}"),
            ..Default::default()
        };
        match kind {
            0 => record.deployed_at = Some(at.to_rfc3339()),
            1 => record.failed_at = Some(at.to_rfc3339()),
            _ => record.created_at = Some(at),
        }
        record
    }

    proptest! {
        /// Whatever the mix: every record is kept or retired, once; no more
        /// than the cap is kept; and the floor's newest rollback targets
        /// are kept.
        #[test]
        fn retention_keeps_the_floor_and_the_cap(
            records in prop::collection::vec((0u8..3, 0i64..3000), 0..90),
            keep_min in 0usize..15,
            keep_max in 0usize..60,
            keep_for_days in prop::option::of(0i64..60),
        ) {
            let input: Vec<Record> = records
                .iter()
                .enumerate()
                .map(|(i, (kind, hours))| record(i, *kind, *hours))
                .collect();
            let policy = RetentionPolicy {
                keep_min,
                keep_max,
                keep_for: keep_for_days.map(Duration::days),
                now: Utc.with_ymd_and_hms(2026, 9, 7, 12, 0, 0).unwrap(),
            };
            let plan = retire_plan(input.clone(), &policy);

            let mut seen: Vec<&str> = plan
                .kept
                .iter()
                .map(|r| r.name.as_str())
                .chain(plan.retire.iter().map(|r| r.record.name.as_str()))
                .collect();
            seen.sort();
            let mut all: Vec<&str> = input.iter().map(|r| r.name.as_str()).collect();
            all.sort();
            prop_assert_eq!(seen, all);

            prop_assert!(plan.kept.len() <= keep_min.max(keep_max));

            let mut targets: Vec<Record> =
                input.into_iter().filter(Record::was_ever_current).collect();
            sort_newest_first(&mut targets);
            for floor in targets.iter().take(keep_min) {
                prop_assert!(plan.kept.contains(floor), "{} retired", floor.name);
            }
        }
    }
}

mod listing_tests {
    use super::super::*;

    /// Records are found by their cluster label, in any phase, and a cluster
    /// label nothing carries finds none.
    #[tokio::test]
    async fn records_exist_finds_records_by_their_cluster_label() {
        let api = crate::cluster::fake_api::FakeApi::new([serde_json::json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": {
                "name": "rec-a1",
                "labels": {
                    "app.kubernetes.io/managed-by": "kix",
                    (keys::CLUSTER_LABEL): "test-harbor",
                },
            },
            "status": { "phase": PHASE_SUPERSEDED },
        })]);
        let client = api.client();
        assert!(records_exist(&client, "test-harbor").await.unwrap());
        assert!(!records_exist(&client, "harbor").await.unwrap());
    }

    /// A record superseded out of `Failed` still carries its failure. It is
    /// listed, so `kix gc` can retire it by when it failed, and it is not a
    /// rollback target. A record that finished a deploy and then carries a
    /// failure, as an interrupted rollback to it leaves, is listed and is a
    /// rollback target.
    #[tokio::test]
    async fn a_record_superseded_out_of_failed_is_listed_for_retention() {
        let record = |name: &str, status: serde_json::Value, deployed_at: Option<&str>| {
            let mut annotations = serde_json::Map::new();
            if let Some(at) = deployed_at {
                annotations.insert(keys::DEPLOYED_AT.into(), json!(at));
            }
            json!({
                "apiVersion": keys::API_VERSION,
                "kind": crate::manifest::lifecycle::RECORD_KIND,
                "metadata": {
                    "name": name,
                    "labels": {
                        "app.kubernetes.io/managed-by": "kix",
                        (keys::CLUSTER_LABEL): "c",
                    },
                    "annotations": annotations,
                },
                "status": status,
            })
        };
        let api = crate::cluster::fake_api::FakeApi::new([
            record(
                "c-ran",
                json!({ "phase": PHASE_SUPERSEDED }),
                Some("2026-09-01T00:00:00Z"),
            ),
            record(
                "c-failed",
                json!({
                    "phase": PHASE_SUPERSEDED,
                    "failure": { "reason": "cancelled", "at": "2026-08-01T00:00:00Z" },
                }),
                None,
            ),
            record(
                "c-interrupted",
                json!({
                    "phase": PHASE_SUPERSEDED,
                    "failure": { "reason": "cancelled", "at": "2026-09-20T00:00:00Z" },
                }),
                Some("2026-09-15T00:00:00Z"),
            ),
        ]);
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        let records = Records::open_installed(&client, &discovery).unwrap();
        let listed = records.superseded("c").await.unwrap();
        let names: Vec<&str> = listed.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, vec!["c-interrupted", "c-ran", "c-failed"]);

        // Past the floor and older than the age rule, it is retired by when
        // it failed, not kept forever.
        let now = chrono::DateTime::parse_from_rfc3339("2026-10-01T00:00:00Z")
            .unwrap()
            .with_timezone(&chrono::Utc);
        let policy = RetentionPolicy {
            keep_min: 1,
            keep_max: 50,
            keep_for: Some(chrono::Duration::days(30)),
            now,
        };
        let plan = retire_plan(listed, &policy);
        assert_eq!(plan.retire.len(), 1);
        assert_eq!(plan.retire[0].record.name, "c-failed");
        assert_eq!(
            plan.retire[0].reason,
            RetireReason::OlderThan(chrono::Duration::days(30))
        );
        let targets = records.rollback_targets("c").await.unwrap();
        let names: Vec<&str> = targets.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, vec!["c-interrupted", "c-ran"]);
    }

    /// A failed rollback marks its target `Failed`, and the target keeps its
    /// place before the older ones, so the next rollback tries it again. A
    /// record that failed and was never current is no target.
    #[tokio::test]
    async fn a_failed_record_is_a_rollback_target_only_when_it_was_current() {
        let record = |name: &str, phase: &str, deployed_at: Option<&str>| {
            let mut r = json!({
                "apiVersion": keys::API_VERSION,
                "kind": crate::manifest::lifecycle::RECORD_KIND,
                "metadata": {
                    "name": name,
                    "labels": {
                        "app.kubernetes.io/managed-by": "kix",
                        (keys::CLUSTER_LABEL): "c",
                    },
                    "annotations": {},
                },
                "status": { "phase": phase },
            });
            if let Some(at) = deployed_at {
                r["metadata"]["annotations"][keys::DEPLOYED_AT] = json!(at);
            }
            r
        };
        let api = crate::cluster::fake_api::FakeApi::new([
            record("c-older", PHASE_SUPERSEDED, Some("2026-09-01T00:00:00Z")),
            record("c-target", PHASE_SUPERSEDED, Some("2026-09-02T00:00:00Z")),
            record("c-now", PHASE_ACTIVE, Some("2026-09-03T00:00:00Z")),
            record("c-never", PHASE_DEPLOYING, None),
        ]);
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        let records = Records::open_installed(&client, &discovery).unwrap();
        records.fail_deploy("c-never", "boom").await.unwrap();
        records
            .begin_deploy("c-target", "c", 1, None)
            .await
            .unwrap();
        records.fail_deploy("c-target", "boom").await.unwrap();
        for name in ["c-target", "c-never"] {
            let phase = records.get(name).await.unwrap().unwrap().phase;
            assert_eq!(phase, PHASE_FAILED, "{name}");
        }
        let targets = records.rollback_targets("c").await.unwrap();
        let names: Vec<&str> = targets.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(names, ["c-target", "c-older"]);
    }

    /// A record constructed in memory without server metadata has an empty
    /// `uid` and `resourceVersion`, which `retire` still sends as
    /// preconditions so the live record of that name on the cluster is not
    /// deleted.
    #[tokio::test]
    async fn a_record_not_read_from_the_cluster_is_not_retired() {
        let api = crate::cluster::fake_api::FakeApi::new([json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": { "name": "c-made-up" },
            "status": { "phase": PHASE_SUPERSEDED },
        })]);
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        let records = Records::open_installed(&client, &discovery).unwrap();
        let made_up = Record {
            name: "c-made-up".into(),
            ..Default::default()
        };
        let err = records.retire(&made_up).await.unwrap_err();
        assert!(
            crate::cluster::errors::classify(&err.source)
                == crate::cluster::errors::FailureClass::Conflict,
            "{err}"
        );
        assert_eq!(
            api.names(crate::manifest::lifecycle::RECORD_KIND),
            vec!["c-made-up"]
        );
    }

    /// A record that changed after it was read is not deleted, and the
    /// error says which operation on which record failed.
    #[tokio::test]
    async fn a_failed_retire_names_the_delete_and_the_record() {
        let api = crate::cluster::fake_api::FakeApi::new([json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": { "name": "c-old" },
            "status": { "phase": PHASE_SUPERSEDED },
        })]);
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        let records = Records::open_installed(&client, &discovery).unwrap();
        let read = records.get("c-old").await.unwrap().unwrap();
        api.after_get("c-old", |o| o["status"]["phase"] = json!(PHASE_ACTIVE));
        records.get("c-old").await.unwrap();
        let err = records.retire(&read).await.unwrap_err().to_string();
        assert!(
            err.starts_with("failed to delete deploy record 'c-old': "),
            "{err}"
        );
        assert_eq!(
            api.names(crate::manifest::lifecycle::RECORD_KIND),
            vec!["c-old"]
        );
    }

    fn discovery_with(groups: &[&str]) -> Vec<(ApiResource, Scope)> {
        groups
            .iter()
            .map(|group| {
                let gvk = kube::api::GroupVersionKind::gvk(
                    group,
                    "v1alpha1",
                    crate::manifest::lifecycle::RECORD_KIND,
                );
                (
                    ApiResource::from_gvk_with_plural(&gvk, "activations"),
                    Scope::Cluster,
                )
            })
            .collect()
    }

    /// Records open only past the gate: a cluster whose records sit under a
    /// retired group, alone or beside the current one, is refused. Without
    /// the kind there are no records, which is not an error until a command
    /// needs them.
    #[tokio::test]
    async fn records_open_only_past_the_domain_gate() {
        let client = crate::cluster::fake_api::FakeApi::new([]).client();
        let retired = crate::legacy_domain::DOMAINS[0];

        let opened = Records::open(&client, &discovery_with(&[keys::GROUP])).unwrap();
        assert_eq!(
            opened.records().unwrap().watch_resource().group,
            keys::GROUP
        );

        assert!(matches!(
            Records::open(&client, &discovery_with(&[retired])),
            Err(LegacyDomainError::NotMigrated { .. })
        ));
        assert!(matches!(
            Records::open(&client, &discovery_with(&[retired, keys::GROUP])),
            Err(LegacyDomainError::BothGroups { .. })
        ));

        assert!(Records::open(&client, &[]).unwrap().records().is_none());
        assert!(matches!(
            Records::open_installed(&client, &[]),
            Err(OpenError::NotInstalled)
        ));
        assert!(matches!(
            Records::open_installed(&client, &discovery_with(&[retired])),
            Err(OpenError::Domain(_))
        ));
    }
}

mod revision_map_tests {
    use super::super::*;
    use crate::cluster::fake_api::FakeApi;
    use crate::cluster::revision::RevisionMap;
    use crate::eval::package_index::{FORMAT, IndexedPackage, RecordPackageIndex};
    use std::collections::BTreeMap;

    fn map(kept: Option<&str>) -> RevisionMap {
        RevisionMap {
            instances: BTreeMap::from([
                ("app/web".to_string(), "c-1".to_string()),
                ("data/db".to_string(), "c-2".to_string()),
            ]),
            cluster_level: "c-3".into(),
            kept_orphans: kept.map(str::to_string),
        }
    }

    async fn records_with(api: &FakeApi) -> Records {
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        Records::open_installed(&client, &discovery).unwrap()
    }

    fn record(name: &str) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": { "name": name },
        })
    }

    /// `begin_deploy` writes the map of revisions, with its format number,
    /// in the same write as the phase, and no package index. The record
    /// reads the map back.
    #[tokio::test]
    async fn begin_deploy_writes_the_revisions_and_no_package_index() {
        let api = FakeApi::new([record("c-new")]);
        let records = records_with(&api).await;
        records
            .begin_deploy("c-new", "c", 1, Some(&map(None)))
            .await
            .unwrap();
        let read = records.get("c-new").await.unwrap().unwrap();
        assert_eq!(read.phase, PHASE_DEPLOYING);
        assert_eq!(read.revisions, Some(Ok(map(None))));

        let status = &records.api().get("c-new").await.unwrap().data["status"];
        assert_eq!(status["revisions"]["format"], json!(2));
        assert_eq!(status["revisions"]["clusterLevel"], "c-3");
        assert_eq!(status["revisions"]["instances"]["app/web"], "c-1");
        assert!(status.get(keys::PACKAGE_INDEX_FIELD).is_none(), "{status}");
        let patches = |api: &FakeApi| -> Vec<String> {
            api.requests()
                .into_iter()
                .filter(|r| r.starts_with("PATCH"))
                .collect()
        };
        assert_eq!(patches(&api).len(), 2, "labels, then status");

        // A second begin finds the labels and writes only the status.
        let api = FakeApi::new([record("c-new")]);
        let records = records_with(&api).await;
        records
            .begin_deploy("c-new", "c", 1, Some(&map(None)))
            .await
            .unwrap();
        records
            .begin_deploy("c-new", "c", 1, Some(&map(None)))
            .await
            .unwrap();
        assert_eq!(patches(&api).len(), 3, "{:?}", patches(&api));
    }

    /// `begin_deploy` gives a record without Kix's labels both of them, so
    /// the cleanup of revisions, which lists records by the cluster label,
    /// sees the record. A record applied by hand may lack them.
    #[tokio::test]
    async fn begin_deploy_labels_a_record_that_lacks_the_labels() {
        let api = FakeApi::new([record("c-new")]);
        let records = records_with(&api).await;
        records.begin_deploy("c-new", "c", 1, None).await.unwrap();
        let labels = &records.api().get("c-new").await.unwrap().metadata.labels;
        let labels = labels.clone().unwrap_or_default();
        assert_eq!(
            labels.get(keys::CLUSTER_LABEL).map(String::as_str),
            Some("c")
        );
        assert_eq!(
            labels
                .get("app.kubernetes.io/managed-by")
                .map(String::as_str),
            Some("kix")
        );
        assert_eq!(records.of_cluster("c").await.unwrap().len(), 1);
    }

    /// Clearing the kept orphans after gc deleted them also removes the
    /// kept-orphans revision from the record's map, and leaves the rest of
    /// the map. A record with no map does not gain one.
    #[tokio::test]
    async fn clearing_the_kept_orphans_removes_their_revision_from_the_map() {
        let api = FakeApi::new([record("c-new"), record("c-old")]);
        let records = records_with(&api).await;
        records
            .record_finish("c", "c-new", None, None, Some(&map(Some("c-4"))))
            .await
            .unwrap();
        let read = records.get("c-new").await.unwrap().unwrap();
        records.clear_orphans_kept_from(&read).await.unwrap();
        let read = records.get("c-new").await.unwrap().unwrap();
        assert_eq!(read.revisions, Some(Ok(map(None))));

        let old = records.get("c-old").await.unwrap().unwrap();
        records.clear_orphans_kept_from(&old).await.unwrap();
        let status = &records.api().get("c-old").await.unwrap().data["status"];
        assert!(status.get("revisions").is_none(), "{status}");
    }

    /// Naming a kept-orphans revision in a map that a release reading only
    /// format 1 wrote sets the map's format to 2, because the map now names
    /// a revision in this release's format. The rest of the map stays.
    #[tokio::test]
    async fn naming_kept_orphans_sets_the_format_of_the_map() {
        let mut older = record("c-new");
        let mut written = map(None).to_value();
        written["format"] = json!(1);
        older["status"] = json!({ "revisions": written });
        let api = FakeApi::new([older]);
        let records = records_with(&api).await;
        records.name_kept_orphans("c-new", "c-4").await.unwrap();
        let status = &records.api().get("c-new").await.unwrap().data["status"];
        assert_eq!(status["revisions"]["format"], json!(2));
        let read = records.get("c-new").await.unwrap().unwrap();
        assert_eq!(read.revisions, Some(Ok(map(Some("c-4")))));
    }

    /// Superseding a record clears its map, because a Superseded record
    /// keeps no revisions. A requeued record then has no map until a run
    /// deploys it.
    #[tokio::test]
    async fn superseding_a_record_clears_its_map() {
        let api = FakeApi::new([record("c-new")]);
        let records = records_with(&api).await;
        records
            .record_finish("c", "c-new", None, None, Some(&map(Some("c-4"))))
            .await
            .unwrap();
        records.supersede("c-new").await.unwrap();
        assert_eq!(records.get("c-new").await.unwrap().unwrap().revisions, None);
        records.requeue("c-new", "r1").await.unwrap();
        assert_eq!(records.get("c-new").await.unwrap().unwrap().revisions, None);
    }

    /// A deploy that begins again on a record keeps the kept orphans a
    /// finished deploy named. `record_finish` replaces them, and a map
    /// that names none clears them.
    #[tokio::test]
    async fn only_a_finished_deploy_changes_the_kept_orphans() {
        let api = FakeApi::new([record("c-new")]);
        let records = records_with(&api).await;
        records
            .record_finish("c", "c-new", None, None, Some(&map(Some("c-4"))))
            .await
            .unwrap();
        records
            .begin_deploy("c-new", "c", 1, Some(&map(None)))
            .await
            .unwrap();
        let read = records.get("c-new").await.unwrap().unwrap();
        assert_eq!(read.revisions, Some(Ok(map(Some("c-4")))));

        records
            .record_finish("c", "c-new", None, None, Some(&map(None)))
            .await
            .unwrap();
        let read = records.get("c-new").await.unwrap().unwrap();
        assert_eq!(read.revisions, Some(Ok(map(None))));
    }

    /// The replaces a handoff accepted belong to the deploy that was handed
    /// over, so every way a deploy ends removes the list: a finish, a
    /// failure, a failure before anything was applied, an operator that
    /// gives up, and the end of a `--only` deploy. A later plan of the
    /// record accepts none of them.
    #[tokio::test]
    async fn every_end_of_a_deploy_removes_the_accepted_replaces() {
        let store = ResourceId::new("", "PersistentVolumeClaim", "app", "store");
        for end in ["finish", "fail", "fail_queued", "give_up", "partial"] {
            let mut marked = record("c-new");
            marked["metadata"]["annotations"] = json!({
                (keys::ACCEPTED_REPLACES): serde_json::to_string(&[&store]).unwrap(),
            });
            let api = FakeApi::new([marked]);
            let records = records_with(&api).await;
            let read = || -> DynamicObject {
                serde_json::from_value(
                    api.object(crate::manifest::lifecycle::RECORD_KIND, "c-new")
                        .unwrap(),
                )
                .unwrap()
            };
            assert_eq!(accepted_replaces(&read()), [store.clone()].into());
            match end {
                "finish" => records.record_finish("c", "c-new", None, None, None).await,
                "fail" => records.fail_deploy("c-new", "stopped").await,
                "fail_queued" => records.fail_queued("c-new", "bound elsewhere").await,
                "give_up" => records
                    .fail_attempt("c-new", 3, "stopped", true)
                    .await
                    .map(|_| ()),
                _ => records.end_partial("c-new", &["app/a".to_string()]).await,
            }
            .unwrap();
            assert!(accepted_replaces(&read()).is_empty(), "{end}");
        }
    }

    /// A call that leaves the phase as it is leaves the list too, so a
    /// late `fail_queued` does not strip the list of a deploy in progress.
    #[tokio::test]
    async fn an_end_that_leaves_the_phase_leaves_the_accepted_replaces() {
        let store = ResourceId::new("", "PersistentVolumeClaim", "app", "store");
        let mut deploying = record("c-new");
        deploying["metadata"]["annotations"] = json!({
            (keys::ACCEPTED_REPLACES): serde_json::to_string(&[&store]).unwrap(),
        });
        deploying["status"] = json!({ "phase": PHASE_DEPLOYING });
        let api = FakeApi::new([deploying]);
        let records = records_with(&api).await;
        records
            .fail_queued("c-new", "bound elsewhere")
            .await
            .unwrap();
        let read: DynamicObject = serde_json::from_value(
            api.object(crate::manifest::lifecycle::RECORD_KIND, "c-new")
                .unwrap(),
        )
        .unwrap();
        assert_eq!(accepted_replaces(&read), [store].into());
    }

    /// A record an earlier Kix wrote has a package index and no map. The
    /// index still reads, and a map in a format this release does not know
    /// reads as unreadable, not as no map.
    #[tokio::test]
    async fn an_earlier_records_index_still_reads() {
        let index = RecordPackageIndex {
            format: FORMAT,
            packages: BTreeMap::from([(
                "app/web".to_string(),
                IndexedPackage {
                    instance: format!("{:0>32}", 0),
                    resources: vec![format!("{:0>32}", 1)],
                },
            )]),
            cluster_level: Vec::new(),
            names: BTreeMap::new(),
            groups: None,
            imports: Default::default(),
        };
        let mut old = record("c-old");
        old["status"] = json!({
            (keys::PACKAGE_INDEX_FIELD): index.to_value(),
            "revisions": { "format": 3, "instances": {}, "clusterLevel": "c-9" },
        });
        let api = FakeApi::new([old]);
        let records = records_with(&api).await;
        let read = records.get("c-old").await.unwrap().unwrap();
        assert_eq!(read.package_index, Some(index));
        let unreadable = read.revisions.unwrap().unwrap_err().to_string();
        assert!(unreadable.contains("format 3"), "{unreadable}");
    }
}

mod attempt_tests {
    use super::super::*;
    use crate::cluster::fake_api::FakeApi;

    async fn records_with(api: &FakeApi) -> Records {
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        Records::open_installed(&client, &discovery).unwrap()
    }

    fn record(name: &str, phase: &str) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": { "name": name },
            "status": { "phase": phase, (FAILED_ATTEMPTS_FIELD): 4 },
        })
    }

    /// Giving up marks a Queued or Deploying record Failed, and leaves a
    /// current record's phase alone.
    #[tokio::test]
    async fn giving_up_fails_a_record_that_has_not_deployed() {
        for (phase, fails) in [
            (PHASE_QUEUED, true),
            (PHASE_DEPLOYING, true),
            (PHASE_ACTIVE, false),
        ] {
            let api = FakeApi::new([record("r", phase)]);
            let records = records_with(&api).await;
            assert_eq!(
                records.fail_attempt("r", 5, "boom", true).await.unwrap(),
                fails,
                "{phase}"
            );
            let after = records.get("r").await.unwrap().unwrap();
            let want = if fails { PHASE_FAILED } else { phase };
            assert_eq!(after.phase, want);
            assert_eq!(after.failed_attempts, 5);
        }
    }

    /// Starting a request, or queueing a record again for one, clears the
    /// count of failed attempts.
    #[tokio::test]
    async fn a_new_request_clears_the_count() {
        let api = FakeApi::new([record("q", PHASE_QUEUED), record("f", PHASE_FAILED)]);
        let records = records_with(&api).await;
        records.start_request("q", "r1").await.unwrap();
        records.requeue("f", "r2").await.unwrap();
        for name in ["q", "f"] {
            let after = records.get(name).await.unwrap().unwrap();
            assert_eq!(after.failed_attempts, 0, "{name}");
        }
        let untouched = FakeApi::new([record("q", PHASE_QUEUED)]);
        let after = records_with(&untouched)
            .await
            .get("q")
            .await
            .unwrap()
            .unwrap();
        assert_eq!(after.failed_attempts, 4);
    }
}

mod partial_tests {
    use super::super::*;
    use crate::cluster::fake_api::FakeApi;
    use crate::manifest::lifecycle::PHASE_PARTIAL;

    async fn records_with(api: &FakeApi) -> Records {
        let client = api.client();
        let discovery = crate::cluster::discovery::discover_resources(&client)
            .await
            .unwrap();
        Records::open_installed(&client, &discovery).unwrap()
    }

    fn record(name: &str, status: Value) -> Value {
        json!({
            "apiVersion": keys::API_VERSION,
            "kind": crate::manifest::lifecycle::RECORD_KIND,
            "metadata": {
                "name": name,
                "labels": {
                    "app.kubernetes.io/managed-by": "kix",
                    (keys::CLUSTER_LABEL): "c",
                },
                "annotations": { (keys::IDENTITY_HASH): format!("hash-{name}") },
            },
            "status": status,
        })
    }

    fn status(api: &FakeApi, name: &str) -> Value {
        api.object("Activation", name).unwrap()["status"].clone()
    }

    /// A deploy with `--only` of a build that is not current marks its
    /// Deploying record Partial and names the instances, without a failure.
    /// A second such deploy of the same build gets the first one's list from
    /// `begin_deploy`, which clears it from the record while the run is in
    /// flight.
    #[tokio::test]
    async fn a_partial_deploy_marks_its_record_partial_and_names_the_instances() {
        let api = FakeApi::new([record("new", json!({ "phase": PHASE_DEPLOYING }))]);
        let records = records_with(&api).await;
        records
            .end_partial("new", &["web/b".into(), "app/a".into()])
            .await
            .unwrap();
        let after = status(&api, "new");
        assert_eq!(after["phase"], PHASE_PARTIAL);
        assert_eq!(after["partial"]["only"], json!(["app/a", "web/b"]));
        assert!(after["partial"]["at"].is_string(), "{after}");
        assert!(after.get("failure").is_none(), "{after}");

        let earlier = records.begin_deploy("new", "c", 1, None).await.unwrap();
        assert_eq!(earlier, ["app/a", "web/b"]);
        let during = status(&api, "new");
        assert_eq!(during["phase"], PHASE_DEPLOYING);
        assert!(during.get("partial").is_none(), "{during}");

        let mut only = earlier;
        only.extend(["app/a".to_string(), "db/c".to_string()]);
        records.end_partial("new", &only).await.unwrap();
        let read = records.get("new").await.unwrap().unwrap();
        assert_eq!(read.phase, PHASE_PARTIAL);
        let partial = read.partial.clone().unwrap();
        assert_eq!(partial.only, ["app/a", "db/c", "web/b"]);
        assert_eq!(read.stopped_at(), partial.at.as_deref());
    }

    /// Every run that starts sets `status.unfinishedSince`, and only a whole
    /// deploy without failures removes it. A failed one, a Degraded one, and
    /// one with `--only` leave the time the first of them started.
    #[tokio::test]
    async fn only_a_deploy_that_ends_well_removes_unfinished_since() {
        let api = FakeApi::new([record("rec", json!({ "phase": PHASE_ACTIVE }))]);
        let records = records_with(&api).await;
        let since = || status(&api, "rec").get("unfinishedSince").cloned();
        assert!(since().is_none());

        records.begin_deploy("rec", "c", 1, None).await.unwrap();
        let first = since().expect("the run that started is on the record");
        records.fail_deploy("rec", "boom").await.unwrap();
        assert_eq!(status(&api, "rec")["phase"], PHASE_ACTIVE);
        assert_eq!(since().as_ref(), Some(&first));

        records.begin_deploy("rec", "c", 1, None).await.unwrap();
        records.end_partial("rec", &["app/a".into()]).await.unwrap();
        assert_eq!(since().as_ref(), Some(&first));

        records.begin_deploy("rec", "c", 1, None).await.unwrap();
        records.settle_phases("rec", None, true, &[]).await.unwrap();
        assert_eq!(status(&api, "rec")["phase"], PHASE_DEGRADED);
        assert_eq!(since().as_ref(), Some(&first));

        records.begin_deploy("rec", "c", 1, None).await.unwrap();
        records
            .settle_phases("rec", None, false, &[])
            .await
            .unwrap();
        assert_eq!(status(&api, "rec")["phase"], PHASE_ACTIVE);
        assert!(since().is_none(), "{:?}", since());
    }

    /// A run that begins on a Partial record and stops ends `Failed` with
    /// its failure and no `status.partial`, whether it deploys the whole
    /// build or uses `--only`.
    #[tokio::test]
    async fn a_run_that_stops_on_a_partial_record_ends_failed() {
        let partial = json!({ "only": ["lab/solo"], "at": "2026-11-25T10:00:00Z" });
        let api = FakeApi::new([record(
            "rec",
            json!({ "phase": PHASE_PARTIAL, "partial": partial }),
        )]);
        let records = records_with(&api).await;
        records.begin_deploy("rec", "c", 1, None).await.unwrap();
        records
            .fail_deploy("rec", "Job/migrate failed")
            .await
            .unwrap();
        let after = status(&api, "rec");
        assert_eq!(after["phase"], PHASE_FAILED);
        assert!(after.get("partial").is_none(), "{after}");
        assert_eq!(after["failure"]["reason"], "Job/migrate failed");
    }

    /// A deploy with `--only` of the build that is current leaves its
    /// record's phase alone and writes no `status.partial`.
    #[tokio::test]
    async fn a_partial_deploy_of_the_current_build_leaves_its_record() {
        for phase in [PHASE_ACTIVE, PHASE_DEGRADED] {
            let api = FakeApi::new([record("cur", json!({ "phase": phase }))]);
            let records = records_with(&api).await;
            records.end_partial("cur", &["app/a".into()]).await.unwrap();
            let after = status(&api, "cur");
            assert_eq!(after["phase"], phase);
            assert!(after.get("partial").is_none(), "{after}");
        }
    }

    /// The deploy that finishes the build clears `status.partial` and
    /// makes the record current, and superseding a partly deployed record
    /// clears it too.
    #[tokio::test]
    async fn finishing_or_superseding_a_partial_record_clears_it() {
        let partial = json!({ "only": ["app/a"], "at": "2026-11-25T10:00:00Z" });
        let api = FakeApi::new([
            record("old", json!({ "phase": PHASE_ACTIVE })),
            record(
                "new",
                json!({ "phase": PHASE_DEPLOYING, "partial": partial.clone() }),
            ),
            record(
                "other",
                json!({ "phase": PHASE_PARTIAL, "partial": partial }),
            ),
        ]);
        let records = records_with(&api).await;
        let old = records.get("old").await.unwrap();
        records
            .finalize_deploy("c", "new", old.as_ref(), false, None, &["other".into()])
            .await
            .unwrap();
        let new = status(&api, "new");
        assert_eq!(new["phase"], PHASE_ACTIVE);
        assert!(new.get("partial").is_none(), "{new}");
        for name in ["old", "other"] {
            let after = status(&api, name);
            assert_eq!(after["phase"], PHASE_SUPERSEDED, "{name}");
            assert!(after.get("partial").is_none(), "{name}: {after}");
        }
    }

    /// Failed and Partial records fold into a plan oldest first. A Partial
    /// record has no `status.failure.at`, so its `status.partial.at` orders
    /// it. Records in other phases are left out.
    #[tokio::test]
    async fn stopped_records_are_ordered_by_when_they_stopped() {
        let api = FakeApi::new([
            record(
                "late",
                json!({ "phase": PHASE_FAILED, "failure": { "reason": "x", "at": "2026-11-25T12:00:00Z" } }),
            ),
            record(
                "early",
                json!({ "phase": PHASE_PARTIAL, "partial": { "only": ["app/a"], "at": "2026-11-25T09:00:00Z" } }),
            ),
            record("gone", json!({ "phase": PHASE_SUPERSEDED })),
        ]);
        let records = records_with(&api).await;
        let names: Vec<String> = records
            .stopped("c")
            .await
            .unwrap()
            .into_iter()
            .map(|r| r.name)
            .collect();
        assert_eq!(names, ["early", "late"]);
    }
}
