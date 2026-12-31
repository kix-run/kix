//! `kix list`: the clusters and packages a project defines, and the
//! resources ([`resources`]), container images ([`images`]), and image
//! options ([`image_options`]) of one cluster.

pub mod image_options;
pub mod images;
pub mod resources;

use std::collections::BTreeMap;

use kix::eval::{InstanceInfo, PackageInfo};
use miette::{IntoDiagnostic, Result};

use crate::cli::{ListArgs, ListCommand};
use crate::output::{self, CommandResponse};

use super::CommandContext;

/// The clusters this project defines. JSON and YAML print the bare list of
/// names.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct ClustersResponse {
    clusters: Vec<String>,
    /// The Kix each cluster uses, in a project whose kix.toml has a
    /// [versions] table. The text form shows it.
    #[serde(skip)]
    #[schemars(skip)]
    versions: Option<Vec<ClusterKix>>,
}

/// The version of Kix one cluster uses.
struct ClusterKix {
    /// The release, or what the input follows when it pins none.
    kix: String,
    /// The input of flake.nix that [versions] lists the cluster under.
    input: String,
}

impl CommandResponse for ClustersResponse {
    fn text(&self) -> String {
        let mut table = comfy_table::Table::new();
        table.load_preset(comfy_table::presets::NOTHING);
        match &self.versions {
            None => {
                table.set_header(["NAME"]);
                for c in &self.clusters {
                    table.add_row([c]);
                }
            }
            Some(versions) => {
                table.set_header(["NAME", "KIX", "INPUT"]);
                for (c, v) in self.clusters.iter().zip(versions) {
                    table.add_row([c, &v.kix, &v.input]);
                }
            }
        }
        table.to_string()
    }
}

/// Return the Kix each of `clusters` uses, when the project in `dir` has a
/// `[versions]` table. A cluster the table leaves out shows as not listed,
/// since every command on it fails until it is.
fn cluster_versions(dir: &std::path::Path, clusters: &[String]) -> Option<Vec<ClusterKix>> {
    use kix::flake_lock::{self, ProjectKix};
    let versions = kix::versions::Versions::read(dir).ok()??;
    let lock = flake_lock::read(dir).ok()?;
    let kix_of = |input: &str| match flake_lock::input(&lock, input).map(flake_lock::from_original)
    {
        Ok(Ok(ProjectKix::Release(v))) => v.release(),
        Ok(Ok(ProjectKix::Development(_))) => "development".to_string(),
        _ => "unknown".to_string(),
    };
    Some(
        clusters
            .iter()
            .map(|cluster| match versions.input_of(cluster) {
                Some(input) => ClusterKix {
                    kix: kix_of(input),
                    input: input.to_string(),
                },
                None => ClusterKix {
                    kix: "-".to_string(),
                    input: "not listed in [versions]".to_string(),
                },
            })
            .collect(),
    )
}

/// One package of `kix list packages`.
#[derive(serde::Serialize, schemars::JsonSchema)]
pub(crate) struct PackageRow {
    name: String,
    /// With a cluster: the namespace of the instance. Absent for an
    /// available package and without a cluster.
    #[serde(skip_serializing_if = "Option::is_none")]
    namespace: Option<String>,
    /// The package's version, or `-`.
    version: String,
    /// The package's owner, or `-`.
    owner: String,
    /// The id of one of Kix's own packages (`harbor`,
    /// `experimental/coredns`), the id change records use. `null` for a
    /// project's own package, an inline package, or an import.
    package: Option<String>,
    /// With a cluster: `installed [<namespace>]`, `installed (auto)
    /// [<namespace>]`, `import [<namespace>]`, `inactive (optional)
    /// [<namespace>]`, or `available`. Absent without a cluster.
    #[serde(skip_serializing_if = "Option::is_none")]
    status: Option<String>,
    /// With a cluster: whether the instance is an import. Absent without a
    /// cluster.
    #[serde(rename = "isImport", skip_serializing_if = "Option::is_none")]
    is_import: Option<bool>,
    /// With a cluster: whether the instance is active. An optional instance
    /// that no active instance requires or names in `deps` is `false` and
    /// deploys nothing.
    /// An inactive import that provides the `dns` role still tells the
    /// generated network policies where pods send DNS queries. Absent for an
    /// available package and without a cluster.
    #[serde(skip_serializing_if = "Option::is_none")]
    active: Option<bool>,
}

/// The packages of the project or of one cluster. JSON and YAML print the
/// bare list.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct PackagesResponse {
    packages: Vec<PackageRow>,
}

impl CommandResponse for PackagesResponse {
    fn text(&self) -> String {
        let show_status = self.packages.iter().any(|p| p.status.is_some());
        let mut table = comfy_table::Table::new();
        table.load_preset(comfy_table::presets::NOTHING);
        let has_owners = self.packages.iter().any(|p| p.owner != "-");
        if show_status {
            if has_owners {
                table.set_header(["NAME", "VERSION", "OWNER", "STATUS"]);
                for p in &self.packages {
                    table.add_row([
                        &p.name,
                        &p.version,
                        &p.owner,
                        p.status.as_deref().unwrap_or("-"),
                    ]);
                }
            } else {
                table.set_header(["NAME", "VERSION", "STATUS"]);
                for p in &self.packages {
                    table.add_row([&p.name, &p.version, p.status.as_deref().unwrap_or("-")]);
                }
            }
        } else if has_owners {
            table.set_header(["NAME", "VERSION", "OWNER"]);
            for p in &self.packages {
                table.add_row([&p.name, &p.version, &p.owner]);
            }
        } else {
            table.set_header(["NAME", "VERSION"]);
            for p in &self.packages {
                table.add_row([&p.name, &p.version]);
            }
        }
        table.to_string()
    }
}

pub fn run(args: &ListArgs, ctx: &mut CommandContext) -> Result<()> {
    match &args.command {
        ListCommand::Clusters => run_clusters(ctx),
        ListCommand::Packages(pkg_args) => run_packages(pkg_args.cluster.as_deref(), ctx),
        ListCommand::Resources(args) => resources::run(args, ctx),
        ListCommand::Images(args) => images::run(args, ctx),
        ListCommand::ImageOptions(args) => image_options::run(args, ctx),
    }
}

fn run_clusters(ctx: &mut CommandContext) -> Result<()> {
    let clusters = ctx.evaluator()?.list_clusters().into_diagnostic()?;

    if clusters.is_empty() {
        eprintln!("No clusters found in this flake.");
        return Ok(());
    }

    let versions =
        super::project_dir(&ctx.global.flake).and_then(|dir| cluster_versions(&dir, &clusters));
    let response = ClustersResponse { clusters, versions };
    output::result(&response)
}

fn run_packages(cluster: Option<&str>, ctx: &mut CommandContext) -> Result<()> {
    // Rows sort by name, then by namespace. A row that is not an instance
    // has an empty namespace.
    let mut rows: BTreeMap<(String, String), PackageRow> = BTreeMap::new();

    if let Some(cluster_name) = cluster {
        let cluster_info = ctx
            .evaluator()?
            .list_cluster_packages(cluster_name)
            .into_diagnostic()?;

        for (ns, ns_instances) in &cluster_info.instances {
            for (inst_name, inst_info) in ns_instances {
                let status = if !inst_info.active {
                    format!("inactive (optional) [{ns}]")
                } else if inst_info.is_import {
                    format!("import [{ns}]")
                } else if inst_info.auto {
                    format!("installed (auto) [{ns}]")
                } else {
                    format!("installed [{ns}]")
                };

                rows.insert(
                    (inst_name.clone(), ns.clone()),
                    PackageRow {
                        name: inst_name.clone(),
                        namespace: Some(ns.clone()),
                        version: inst_info.version.as_deref().unwrap_or("-").to_string(),
                        owner: inst_info.owner.as_deref().unwrap_or("-").to_string(),
                        package: inst_info.package.clone(),
                        status: Some(status),
                        is_import: Some(inst_info.is_import),
                        active: Some(inst_info.active),
                    },
                );
            }
        }

        let instances: Vec<(&String, &InstanceInfo)> = cluster_info
            .instances
            .values()
            .flat_map(|by_name| by_name.iter())
            .collect();
        for (name, avail_info) in &cluster_info.available_packages {
            if instances
                .iter()
                .any(|(inst_name, inst)| runs(inst_name, inst, name, avail_info))
            {
                continue;
            }
            rows.insert(
                (name.clone(), String::new()),
                PackageRow {
                    name: name.clone(),
                    namespace: None,
                    version: avail_info.version.as_deref().unwrap_or("-").to_string(),
                    owner: avail_info.owner.as_deref().unwrap_or("-").to_string(),
                    package: avail_info.package.clone(),
                    status: Some("available".to_string()),
                    is_import: Some(false),
                    active: None,
                },
            );
        }
    } else {
        let global_packages = ctx.evaluator()?.list_packages().into_diagnostic()?;

        for (name, info) in &global_packages {
            rows.insert(
                (name.clone(), String::new()),
                PackageRow {
                    name: name.clone(),
                    namespace: None,
                    version: info.version.as_deref().unwrap_or("-").to_string(),
                    owner: info.owner.as_deref().unwrap_or("-").to_string(),
                    package: info.package.clone(),
                    status: None,
                    is_import: None,
                    active: None,
                },
            );
        }
    }

    if rows.is_empty() {
        eprintln!("No packages found.");
        return Ok(());
    }

    let packages: Vec<PackageRow> = rows.into_values().collect();

    let response = PackagesResponse { packages };
    output::result(&response)
}

/// Return whether the instance `inst_name` runs the entry `entry` of
/// `availablePackages`, so the entry is listed as that instance. One of Kix's
/// own packages is known by its id. A project's own package has no id, and
/// Kix cannot compare two package functions, so such an entry matches an
/// instance of the same name.
fn runs(inst_name: &str, inst: &InstanceInfo, entry: &str, entry_info: &PackageInfo) -> bool {
    match &entry_info.package {
        Some(id) => inst.package.as_ref() == Some(id),
        None => inst_name == entry,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn row(namespace: Option<&str>) -> PackageRow {
        PackageRow {
            name: "valkey".into(),
            namespace: namespace.map(str::to_string),
            version: "-".into(),
            owner: "-".into(),
            package: None,
            status: Some("available".into()),
            is_import: Some(false),
            active: None,
        }
    }

    fn instance(package: Option<&str>, auto: bool) -> InstanceInfo {
        InstanceInfo {
            version: None,
            owner: None,
            package: package.map(str::to_string),
            auto,
            active: true,
            is_import: false,
        }
    }

    fn entry(package: Option<&str>) -> PackageInfo {
        PackageInfo {
            version: None,
            owner: None,
            package: package.map(str::to_string),
        }
    }

    /// An entry of Kix's own set is listed as the instance that runs its
    /// package, whatever the instance is called, and an instance that only
    /// shares its name does not hide it.
    #[test]
    fn an_entry_matches_the_instance_that_runs_its_package() {
        let valkey = entry(Some("valkey"));
        assert!(runs(
            "cache",
            &instance(Some("valkey"), false),
            "valkey",
            &valkey
        ));
        assert!(!runs("valkey", &instance(None, false), "valkey", &valkey));
        assert!(!runs(
            "valkey",
            &instance(Some("redis"), true),
            "valkey",
            &valkey
        ));
    }

    /// A project's own entry has no id, so it matches an instance of its
    /// name, declared or added by Kix.
    #[test]
    fn a_project_entry_matches_an_instance_of_its_name() {
        let app = entry(None);
        assert!(runs("app", &instance(None, true), "app", &app));
        assert!(runs("app", &instance(None, false), "app", &app));
        assert!(!runs("other", &instance(None, true), "app", &app));
    }

    /// An instance row names its namespace in JSON, and an available row
    /// leaves the field out.
    #[test]
    fn an_instance_row_names_its_namespace() {
        let instance = serde_json::to_value(row(Some("cache"))).unwrap();
        assert_eq!(instance["namespace"], "cache");
        let available = serde_json::to_value(row(None)).unwrap();
        assert!(available.get("namespace").is_none());
    }
}
