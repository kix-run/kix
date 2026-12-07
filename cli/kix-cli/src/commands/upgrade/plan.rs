//! The parts of `kix upgrade` that only read the release index and the
//! change records: which release to move to, the steps between, and which
//! records apply to the project.

use std::collections::BTreeSet;

use chrono::NaiveDate;
use kix::changes::{Document, Record};
use kix::release::index::Release;
use kix::version::Version;
use kix::version::policy::{Requirement, satisfies};

/// Return the releases in the index that have an archive for `system` and
/// are not prereleases, oldest first.
pub fn usable<'a>(releases: &'a [Release], system: &str) -> Vec<&'a Release> {
    let mut out: Vec<&Release> = releases
        .iter()
        .filter(|r| !r.version.is_prerelease() && r.systems.iter().any(|s| s == system))
        .collect();
    out.sort_by(|a, b| a.version.cmp(&b.version));
    out
}

/// Return whether `release` is at least `min_age` days old on `today`. A
/// release without a readable date never counts as old enough.
fn old_enough(release: &Release, min_age: Option<u32>, today: NaiveDate) -> bool {
    let Some(days) = min_age else { return true };
    release
        .date
        .as_deref()
        .and_then(|d| NaiveDate::parse_from_str(d, "%Y-%m-%d").ok())
        .is_some_and(|date| (today - date).num_days() >= i64::from(days))
}

/// Return how many days old the newest of `releases` is on `today`, when
/// its date can be read.
pub fn newest_age(releases: &[&Release], today: NaiveDate) -> Option<i64> {
    let newest = releases.iter().max_by(|a, b| a.version.cmp(&b.version))?;
    let date = NaiveDate::parse_from_str(newest.date.as_deref()?, "%Y-%m-%d").ok()?;
    Some((today - date).num_days())
}

/// Return the release to upgrade to. `to` is the `--to` value as a
/// requirement, or `None` for the newest release. `min_age` skips releases
/// younger than that many days, except a version named exactly.
pub fn choose_target(
    releases: &[&Release],
    to: Option<&Requirement>,
    min_age: Option<u32>,
    today: NaiveDate,
) -> Option<Version> {
    if let Some(Requirement::Exact(v)) = to {
        return releases
            .iter()
            .find(|r| &r.version == v)
            .map(|r| r.version.clone());
    }
    releases
        .iter()
        .filter(|r| to.is_none_or(|req| satisfies(req, &r.version)))
        .filter(|r| old_enough(r, min_age, today))
        .map(|r| r.version.clone())
        .max()
}

/// Return the steps a stepping upgrade from `from` to `to` takes: the newest
/// patch of each minor after `from`'s, up to `to`, which is the last step.
/// When `from` is a prerelease, the newest release of its own minor comes
/// first, since that release is newer than `from`.
pub fn steps(releases: &[&Release], from: &Version, to: &Version) -> Vec<Version> {
    let mut out: Vec<Version> = Vec::new();
    for r in releases {
        let v = &r.version;
        let own_minor = v.minor_key() == from.minor_key() && from.is_prerelease() && v > from;
        if (v.minor_key() <= from.minor_key() && !own_minor) || v.minor_key() >= to.minor_key() {
            continue;
        }
        match out.last_mut() {
            Some(last) if last.minor_key() == v.minor_key() => {
                if v > last {
                    *last = v.clone();
                }
            }
            _ => out.push(v.clone()),
        }
    }
    out.push(to.clone());
    out
}

/// The change records of one release.
#[derive(Debug, Clone)]
pub struct ReleaseRecords {
    pub version: Version,
    /// `None` when the release ships no change records.
    pub document: Option<Document>,
}

/// Return whether `record`, shipped in `release`, is one that the
/// prerelease `from` already shipped unchanged. A prerelease ships every
/// record written since the last release, and each later prerelease and the
/// release of the same version ship them again. Only records of that same
/// version count, since a later release may reuse a name, and only an
/// identical record, since a record edited after `from` says something new.
fn already_shipped(release: &Version, record: &Record, from: &Version, shipped: &[Record]) -> bool {
    from.is_prerelease()
        && (release.major, release.minor, release.patch) == (from.major, from.minor, from.patch)
        && shipped.contains(record)
}

/// Return the earliest release after `from` and before `target` with a
/// record that asks clusters to deploy it before upgrading further, and the
/// version the upgrade stops at for it: the newest patch of that release's
/// minor, no newer than `target`. Return `None` when no stop falls before
/// `target`.
pub fn required_stop(
    releases: &[&Release],
    records: &[ReleaseRecords],
    from: &Version,
    target: &Version,
) -> Option<(Version, Version)> {
    let stop = records
        .iter()
        .filter(|r| &r.version > from && &r.version < target)
        .filter(|r| {
            r.document
                .as_ref()
                .is_some_and(|d| d.records.iter().any(|rec| rec.required_stop))
        })
        .map(|r| r.version.clone())
        .min()?;
    let until = releases
        .iter()
        .map(|r| &r.version)
        .filter(|v| v.minor_key() == stop.minor_key() && *v <= target)
        .max()
        .cloned()
        .unwrap_or_else(|| stop.clone());
    (&until < target).then_some((stop, until))
}

/// Return whether `record` names a package in `in_use`, the ids of Kix's
/// own packages that the project's clusters install. Both use the same ids,
/// such as `harbor` or `experimental/coredns`, so the match is exact. Return
/// false when `in_use` is unknown.
pub fn names_package_in_use(record: &Record, in_use: Option<&BTreeSet<String>>) -> bool {
    !packages_in_use(record, in_use).is_empty()
}

/// Return the packages `record` names that are in `in_use`, in the
/// record's order. None are when `in_use` is unknown.
pub fn packages_in_use(record: &Record, in_use: Option<&BTreeSet<String>>) -> Vec<String> {
    let Some(in_use) = in_use else {
        return Vec::new();
    };
    record
        .packages
        .iter()
        .filter(|p| in_use.contains(*p))
        .cloned()
        .collect()
}

/// Return whether `record` can change the project's clusters. A record
/// whose only subject is packages the clusters do not install cannot. Any
/// other record can, and so can every record when `in_use` is unknown.
///
/// `in_use` holds the ids that the builds before and after the upgrade
/// install. A package whose id changes within the range, such as one that
/// graduates from `experimental/<name>` to `<name>`, appears under each id.
pub fn touches_project(record: &Record, in_use: Option<&BTreeSet<String>>) -> bool {
    let only_packages = !record.packages.is_empty()
        && record.library.is_empty()
        && record.cli.is_empty()
        && !record.state;
    in_use.is_none() || !only_packages || names_package_in_use(record, in_use)
}

/// Return whether `record` can make a build of the project fail. A record
/// that changes only `kix` commands or flags cannot, because `kix upgrade`
/// only builds. Its readers must check their scripts and CI instead.
pub fn can_fail_build(record: &Record) -> bool {
    let cli_only = !record.cli.is_empty()
        && record.packages.is_empty()
        && record.library.is_empty()
        && !record.state;
    !cli_only
}

/// One record in the range of an upgrade, with the release that shipped it.
#[derive(Debug, Clone)]
pub struct Applying {
    pub release: Version,
    pub record: Record,
    /// The packages the record names that the project's clusters install,
    /// in the record's order.
    pub packages_in_use: Vec<String>,
    /// The record [can change the project's clusters](touches_project).
    pub touches_project: bool,
}

impl Applying {
    /// Return the id, or the name for a record without one.
    pub fn reference(&self) -> String {
        self.record
            .id
            .clone()
            .unwrap_or_else(|| self.record.name.clone())
    }

    /// Return whether the record names a package that the project's
    /// clusters install.
    pub fn names_package_in_use(&self) -> bool {
        !self.packages_in_use.is_empty()
    }
}

/// Return every record of the releases after `from` up to `to`, each
/// with the [packages in use](Applying::packages_in_use) it names. Leave out
/// the records that a prerelease `from` [already shipped](already_shipped),
/// given as `shipped`.
pub fn applying(
    records: &[ReleaseRecords],
    from: &Version,
    to: &Version,
    in_use: Option<&BTreeSet<String>>,
    shipped: &[Record],
) -> Vec<Applying> {
    records
        .iter()
        .filter(|r| &r.version > from && &r.version <= to)
        .flat_map(|r| {
            r.document
                .iter()
                .flat_map(|d| &d.records)
                .filter(|rec| !already_shipped(&r.version, rec, from, shipped))
                .map(|rec| Applying {
                    release: r.version.clone(),
                    record: rec.clone(),
                    packages_in_use: packages_in_use(rec, in_use),
                    touches_project: touches_project(rec, in_use),
                })
        })
        .collect()
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use kix::changes::Kind;

    fn release(version: &str, date: &str) -> Release {
        Release {
            version: version.parse().unwrap(),
            systems: vec!["x86_64-linux".into()],
            sums: String::new(),
            signature: None,
            download: String::new(),
            date: Some(date.into()),
        }
    }

    fn index() -> Vec<Release> {
        vec![
            release("0.9.0", "2026-09-01"),
            release("0.9.1", "2026-09-10"),
            release("0.10.0", "2026-10-01"),
            release("0.10.1", "2026-10-05"),
            release("0.11.0-rc.1", "2026-10-20"),
            release("0.11.0", "2026-11-01"),
            release("0.11.1", "2026-11-09"),
        ]
    }

    fn v(s: &str) -> Version {
        s.parse().unwrap()
    }

    fn today() -> NaiveDate {
        NaiveDate::from_ymd_opt(2026, 11, 11).unwrap()
    }

    #[test]
    fn only_a_record_about_commands_alone_cannot_fail_a_build() {
        let fails = |header: &str| {
            can_fail_build(&record(
                "r",
                &format!("+++\nkind = \"error\"\nid = \"K0001\"\n{header}+++\nBody.\n"),
            ))
        };
        assert!(!fails("cli = [\"kix apply\"]\n"));
        assert!(fails("cli = [\"--old-flag\"]\npackages = [\"web\"]\n"));
        assert!(fails("cli = [\"kix apply\"]\nlibrary = [\"kix.mkEnv\"]\n"));
        assert!(fails("cli = [\"kix apply\"]\nstate = true\n"));
        assert!(fails(""));
    }

    #[test]
    fn usable_skips_prereleases_and_other_systems() {
        let mut all = index();
        all.push(Release {
            systems: vec!["aarch64-darwin".into()],
            ..release("0.12.0", "2026-11-10")
        });
        let got: Vec<String> = usable(&all, "x86_64-linux")
            .iter()
            .map(|r| r.version.release())
            .collect();
        assert_eq!(
            got,
            ["0.9.0", "0.9.1", "0.10.0", "0.10.1", "0.11.0", "0.11.1"]
        );
    }

    #[test]
    fn the_target_is_the_newest_release_unless_asked_otherwise() {
        let all = index();
        let r = usable(&all, "x86_64-linux");
        assert_eq!(choose_target(&r, None, None, today()), Some(v("0.11.1")));
        assert_eq!(choose_target(&r, None, Some(7), today()), Some(v("0.11.0")));
        assert_eq!(choose_target(&r, None, Some(60), today()), Some(v("0.9.1")));
        assert_eq!(choose_target(&r, None, Some(365), today()), None);
        let minor = Requirement::Minor(0, 10);
        assert_eq!(
            choose_target(&r, Some(&minor), None, today()),
            Some(v("0.10.1"))
        );
        let exact = Requirement::Exact(v("0.10.0"));
        assert_eq!(
            choose_target(&r, Some(&exact), Some(365), today()),
            Some(v("0.10.0"))
        );
        let missing = Requirement::Exact(v("0.10.7"));
        assert_eq!(choose_target(&r, Some(&missing), None, today()), None);
    }

    #[test]
    fn steps_take_the_newest_patch_of_each_minor_between() {
        let all = index();
        let r = usable(&all, "x86_64-linux");
        let s = |from: &str, to: &str| -> Vec<String> {
            steps(&r, &v(from), &v(to))
                .iter()
                .map(Version::release)
                .collect()
        };
        assert_eq!(s("0.9.0", "0.11.1"), ["0.10.1", "0.11.1"]);
        assert_eq!(s("0.9.0", "0.11.0"), ["0.10.1", "0.11.0"]);
        assert_eq!(s("0.9.0", "0.9.1"), ["0.9.1"]);
        assert_eq!(s("0.10.0", "0.11.1"), ["0.11.1"]);
    }

    #[test]
    fn from_0_8_0_rc_1_to_0_9_1() {
        let all = vec![
            release("0.8.0-rc.1", "2026-08-01"),
            release("0.8.0", "2026-08-10"),
            release("0.8.2", "2026-08-20"),
            release("0.9.0", "2026-09-01"),
            release("0.9.1", "2026-09-10"),
        ];
        let r = usable(&all, "x86_64-linux");
        let from = v("0.8.0-rc.1");
        assert!(from < v("0.8.0"));
        let target = choose_target(&r, None, None, today()).unwrap();
        assert_eq!(target, v("0.9.1"));
        assert!(target > from);
        let got: Vec<String> = steps(&r, &from, &target)
            .iter()
            .map(Version::release)
            .collect();
        assert_eq!(got, ["0.8.2", "0.9.1"]);

        // Without a 0.8 release newer than the prerelease, 0.9.1 is the only step.
        let only = vec![
            release("0.8.0-rc.1", "2026-08-01"),
            release("0.9.1", "2026-09-10"),
        ];
        let r = usable(&only, "x86_64-linux");
        let got: Vec<String> = steps(&r, &from, &v("0.9.1"))
            .iter()
            .map(Version::release)
            .collect();
        assert_eq!(got, ["0.9.1"]);
    }

    #[test]
    fn a_prerelease_upgrades_through_its_own_minor() {
        let all = index();
        let r = usable(&all, "x86_64-linux");
        let s = |from: &str, to: &str| -> Vec<String> {
            steps(&r, &v(from), &v(to))
                .iter()
                .map(Version::release)
                .collect()
        };
        assert_eq!(s("0.9.0-rc.1", "0.11.1"), ["0.9.1", "0.10.1", "0.11.1"]);
        assert_eq!(s("0.9.0-rc.1", "0.9.1"), ["0.9.1"]);
        assert_eq!(s("0.11.0-rc.1", "0.11.1"), ["0.11.1"]);
        // A prerelease is older than its release, so the release is newer.
        assert!(v("0.9.0-rc.1") < v("0.9.0"));
        assert_eq!(choose_target(&r, None, None, today()), Some(v("0.11.1")));
        // Every release of its minor counts as after it.
        let records = vec![doc(
            "0.9.0",
            vec![record("r", "+++\nkind = \"added\"\n+++\nNew.\n")],
        )];
        assert_eq!(
            applying(&records, &v("0.9.0-rc.1"), &v("0.9.1"), None, &[]).len(),
            1
        );
    }

    pub(in crate::commands::upgrade) fn doc(version: &str, records: Vec<Record>) -> ReleaseRecords {
        ReleaseRecords {
            version: v(version),
            document: Some(Document {
                schema: kix::changes::SCHEMA.into(),
                version: version.into(),
                records,
            }),
        }
    }

    /// Read a record from the file form, a TOML header between `+++` lines
    /// and a body, through the JSON form a release publishes.
    pub(in crate::commands::upgrade) fn record(name: &str, text: &str) -> Record {
        let mut parts = text.splitn(3, "+++\n");
        parts.next();
        let header: toml::Table = toml::from_str(parts.next().unwrap()).unwrap();
        let mut json = serde_json::json!({
            "name": name,
            "touchesData": false,
            "requiredStop": false,
            "body": parts.next().unwrap_or_default(),
        });
        for (key, value) in header {
            let key = match key.as_str() {
                "touches-data" => "touchesData".to_string(),
                "required-stop" => "requiredStop".to_string(),
                "older-cannot-read" => "olderCannotRead".to_string(),
                other => other.to_string(),
            };
            json[key] = serde_json::to_value(value).unwrap();
        }
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn a_required_stop_ends_the_upgrade_at_its_minor() {
        let all = index();
        let r = usable(&all, "x86_64-linux");
        let stop = record(
            "move-state",
            "+++\nkind = \"note\"\nstate = true\nrequired-stop = true\n+++\nMoved.\n",
        );
        let records = vec![
            doc("0.10.0", vec![stop]),
            ReleaseRecords {
                version: v("0.10.1"),
                document: None,
            },
        ];
        assert_eq!(
            required_stop(&r, &records, &v("0.9.0"), &v("0.11.1")),
            Some((v("0.10.0"), v("0.10.1")))
        );
        // The stop's own minor is the target, so the upgrade goes there.
        assert_eq!(required_stop(&r, &records, &v("0.9.0"), &v("0.10.1")), None);
        // A stop the project has passed does not count.
        assert_eq!(
            required_stop(&r, &records, &v("0.10.0"), &v("0.11.1")),
            None
        );
    }

    #[test]
    fn every_record_counts_and_matches_are_marked() {
        let general = record("general", "+++\nkind = \"added\"\n+++\nNew.\n");
        let echo = record(
            "echo",
            "+++\nkind = \"error\"\nid = \"K0001\"\npackages = [\"echo-server\"]\n+++\nRenamed.\n",
        );
        let in_use: BTreeSet<String> = ["caddy".to_string(), "echo-server".to_string()].into();
        assert!(names_package_in_use(&echo, Some(&in_use)));
        assert!(!names_package_in_use(&general, Some(&in_use)));
        assert!(!names_package_in_use(&echo, None));

        let experimental = record(
            "experimental",
            "+++\nkind = \"silent\"\npackages = [\"experimental/dns-exporter\"]\n+++\nMoved.\n",
        );
        let stable = record(
            "stable",
            "+++\nkind = \"silent\"\npackages = [\"dns-exporter\"]\n+++\nMoved.\n",
        );
        let uses_experimental: BTreeSet<String> = ["experimental/dns-exporter".to_string()].into();
        assert!(names_package_in_use(
            &experimental,
            Some(&uses_experimental)
        ));
        assert!(!names_package_in_use(&stable, Some(&uses_experimental)));
        let uses_stable: BTreeSet<String> = ["dns-exporter".to_string()].into();
        assert!(names_package_in_use(&stable, Some(&uses_stable)));
        assert!(!names_package_in_use(&experimental, Some(&uses_stable)));

        let records = vec![
            doc("0.9.1", vec![general.clone()]),
            doc("0.10.0", vec![echo.clone(), general.clone()]),
            doc("0.11.0", vec![echo]),
        ];
        let got = applying(&records, &v("0.9.1"), &v("0.10.1"), Some(&in_use), &[]);
        assert_eq!(got.len(), 2);
        assert_eq!(got[0].reference(), "K0001");
        assert!(got[0].names_package_in_use());
        assert!(!got[1].names_package_in_use());
        let all = applying(&records, &v("0.9.0"), &v("0.11.1"), None, &[]);
        assert_eq!(all.len(), 4);
        assert!(all.iter().all(|a| !a.names_package_in_use()));
        assert_eq!(
            all.iter().filter(|a| a.record.kind == Kind::Error).count(),
            2
        );
    }
    #[test]
    fn a_record_about_unused_packages_does_not_touch_the_project() {
        let harbor = record(
            "bump-harbor",
            "+++\nkind = \"silent\"\ntouches-data = true\npackages = [\"harbor\"]\n+++\nMoves data.\n",
        );
        let general = record(
            "general",
            "+++\nkind = \"silent\"\ntouches-data = true\n+++\nMoves data.\n",
        );
        let with_state = record(
            "with-state",
            "+++\nkind = \"silent\"\nstate = true\npackages = [\"harbor\"]\n+++\nMoves state.\n",
        );
        let caddy: BTreeSet<String> = ["caddy".to_string()].into();
        let uses_harbor: BTreeSet<String> = ["harbor".to_string()].into();
        assert!(!touches_project(&harbor, Some(&caddy)));
        assert!(touches_project(&harbor, Some(&uses_harbor)));
        assert!(touches_project(&harbor, None));
        assert!(touches_project(&general, Some(&caddy)));
        assert!(touches_project(&with_state, Some(&caddy)));
        let got = applying(
            &[doc("0.10.0", vec![harbor, general])],
            &v("0.9.2"),
            &v("0.10.0"),
            Some(&caddy),
            &[],
        );
        let touching: Vec<String> = got
            .iter()
            .filter(|a| a.touches_project)
            .map(Applying::reference)
            .collect();
        assert_eq!(touching, ["general"]);
    }

    #[test]
    fn records_a_prerelease_shipped_are_not_listed_again() {
        let early = record("early", "+++\nkind = \"silent\"\n+++\nA.\n");
        let edited = record(
            "early",
            "+++\nkind = \"silent\"\ntouches-data = true\n+++\nNow moves data.\n",
        );
        let late = record(
            "late",
            "+++\nkind = \"silent\"\ntouches-data = true\n+++\nB.\n",
        );
        let stop = record(
            "stop",
            "+++\nkind = \"note\"\nstate = true\nrequired-stop = true\n+++\nDeploy first.\n",
        );
        let shipped = vec![early.clone(), stop.clone()];
        let names = |got: Vec<Applying>| -> Vec<(String, String)> {
            got.into_iter()
                .map(|a| (a.release.release(), a.record.name))
                .collect()
        };
        let from = v("0.10.0-rc.6");

        // From rc.6 to rc.8: only what rc.6 did not ship.
        let rc = vec![doc(
            "0.10.0-rc.8",
            vec![early.clone(), late.clone(), stop.clone()],
        )];
        assert_eq!(
            names(applying(&rc, &from, &v("0.10.0-rc.8"), None, &shipped)),
            [("0.10.0-rc.8".into(), "late".into())]
        );

        // A record edited after rc.6 says something new, so it counts.
        let rc = vec![doc("0.10.0-rc.8", vec![edited.clone()])];
        assert_eq!(
            names(applying(&rc, &from, &v("0.10.0-rc.8"), None, &shipped)).len(),
            1
        );

        // A later release may reuse a name.
        let past = vec![
            doc("0.10.0", vec![early.clone()]),
            doc("0.10.1", vec![early.clone()]),
        ];
        assert_eq!(
            names(applying(&past, &from, &v("0.10.1"), None, &shipped)),
            [("0.10.1".into(), "early".into())]
        );

        // From a release, nothing is left out.
        let released = vec![doc("0.10.1", vec![early.clone()])];
        assert_eq!(
            applying(&released, &v("0.10.0"), &v("0.10.1"), None, &shipped).len(),
            1
        );

        // The route still sees a required stop that rc.6 shipped.
        let all = index();
        let r = usable(&all, "x86_64-linux");
        let records = vec![doc("0.10.0", vec![stop])];
        assert_eq!(
            required_stop(&r, &records, &from, &v("0.11.1")),
            Some((v("0.10.0"), v("0.10.1")))
        );
    }
}
