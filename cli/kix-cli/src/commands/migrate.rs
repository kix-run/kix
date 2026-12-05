//! `kix migrate domain <cluster>`: move a cluster's Kix records off a
//! retired API group.
//!
//! Uses the compatibility layer in `cli/kix/src/legacy_domain/`.

use std::io::Write;

use miette::{IntoDiagnostic, Result, miette};

use crate::client;
use kix::cluster::head::Purpose;
use kix::legacy_domain::{KubeMigrationOps, migrate};
use kix::manifest::keys;

use crate::cli::MigrateArgs;
use crate::output;

use super::CommandContext;

pub fn run(args: &MigrateArgs, ctx: &mut CommandContext) -> Result<()> {
    let session = ctx
        .runtime()?
        .block_on(client::connect(&ctx.session()))
        .map_err(|e| miette!("failed to connect to cluster: {e}"))?;
    let client = session.client().clone();
    // A lock another run holds is settled before the migration plan is read.
    if !args.dry_run {
        ctx.runtime()?.block_on(super::lock::settle(
            &client,
            &args.cluster,
            "kix migrate domain",
            Purpose::Migrate,
        ))?;
    }
    let ops = KubeMigrationOps::new(client.clone());

    // Run a dry-run pass first so we can display the migration plan before
    // prompting for confirmation.
    let plan = ctx
        .runtime()?
        .block_on(migrate::run(&ops, &args.cluster, true))
        .map_err(|e| miette!("{e}"))?;

    if !plan.needed() {
        println!(
            "Cluster '{}' has no Kix records under a retired API group. Nothing to do.",
            output::bold(&args.cluster)
        );
        return Ok(());
    }

    let from = plan.from_group.clone().unwrap_or_default();
    print_plan(&args.cluster, &from, &plan);

    if args.dry_run {
        return Ok(());
    }
    if !confirm(args, &from)? {
        return Ok(());
    }

    // The migration writes the cluster's records, so it holds the cluster's
    // deploy lock while it runs and writes through the lock's client.
    let report = ctx.runtime()?.block_on(async {
        let lock = super::lock::take(
            &client,
            &args.cluster,
            "kix migrate domain",
            Purpose::Migrate,
            None,
            None,
        )
        .await?;
        let ops = KubeMigrationOps::new(lock.guarded(&client));
        let report = migrate::run(&ops, &args.cluster, false)
            .await
            .map_err(|e| miette!("{e}"));
        super::lock::release(&lock).await;
        report
    })?;

    print_report(&args.cluster, &report);
    Ok(())
}

fn print_plan(cluster: &str, from: &str, plan: &migrate::Report) {
    let to = keys::GROUP;
    let pi_crd = migrate::crd_name(migrate::PACKAGE_INSTANCE, from);
    let act_crd = migrate::crd_name(migrate::ACTIVATION, from);
    println!();
    println!(
        "{} on '{}': {from} -> {to}",
        output::bold("Domain migration"),
        output::bold(cluster),
    );
    println!();
    println!(
        "  {} deployment record(s) to copy to {to}:",
        plan.activations.len()
    );
    for name in &plan.activations {
        println!("    {name}");
    }
    println!();
    println!("  Then, in the same run:");
    println!("    - remove any Kix operator marks from the old {from} records");
    println!(
        "    - delete the old {pi_crd} and {act_crd} resource types (package records under {pi_crd} are not copied; the next `kix deploy {cluster}` recreates them from the build)"
    );
    println!();
    println!("  Before answering `y`:");
    println!(
        "    If the Kix operator runs on this cluster, scale its Deployment to 0 replicas first. While an older operator watches {from}, deleting {act_crd} would cause it to delete every live workload in the deployment."
    );
    if plan.finalizers_present {
        println!();
        println!("  Note on operator marks:");
        println!(
            "    Some of these deployment records carry a mark written by the Kix operator. Any record the operator ever touched keeps that mark, so the mark alone does not mean an operator is running now. Before copying or deleting anything, this migration clears the marks on the old {from} records, waits briefly, and checks them again. If any mark comes back, an operator is running and the migration stops before copying or deleting anything."
        );
    }
    if plan.current_records.len() > 1 {
        println!();
        println!(
            "  {} ({} records are marked Active or Degraded at once: {}):",
            output::yellow("Warning"),
            plan.current_records.len(),
            plan.current_records.join(", "),
        );
        println!(
            "    The migration copies each deployment record as it is. When more than one record is Active or Degraded, the next `kix deploy {cluster}` compares against the most recently deployed one. If an older record is the one you want as current, or to clean this up before migrating, mark each record that should not be current as Superseded:"
        );
        for name in &plan.current_records {
            println!(
                "      kubectl patch {act_crd}/{name} --subresource=status --type=merge -p '{{\"status\":{{\"phase\":\"Superseded\"}}}}'"
            );
        }
    }
}

fn print_report(cluster: &str, report: &migrate::Report) {
    println!();
    println!(
        "{} {} deployment record(s) copied, {} already present, {} old resource type(s) deleted.",
        output::bold(&format!("Migrated '{cluster}':")),
        report.copied.len(),
        report.already_present.len(),
        report.crds_deleted.len(),
    );
    println!();
    println!("Next:");
    println!(
        "  1. If this cluster runs the Kix operator, upgrade its image to match this version of Kix (so it watches `{}`) and scale it back up.",
        keys::GROUP
    );
    println!(
        "  2. Run `kix deploy {cluster}`. Every resource is applied once to update its Kix tracking annotations. Only pods whose template hashes a ConfigMap or Secret (such as `valkey` or `coredns`) restart."
    );
}

/// Prompt the user for confirmation unless `--yes` was passed.
///
/// Stops with exit code 1 when stdin is not interactive and `--yes` is absent.
fn confirm(args: &MigrateArgs, from: &str) -> Result<bool> {
    if args.yes {
        return Ok(true);
    }
    if !output::is_interactive() {
        return Err(output::refuse_unconfirmed(
            output::Unconfirmed::MigrateDomain,
            &args.cluster,
        ));
    }
    print!(
        "\nCopy the deployment records and delete the old {} resource types? [y/N] ",
        from
    );
    std::io::stdout().flush().into_diagnostic()?;
    let mut input = String::new();
    std::io::stdin().read_line(&mut input).into_diagnostic()?;
    let input = input.trim().to_lowercase();
    if input != "y" && input != "yes" {
        println!("Migration cancelled.");
        return Ok(false);
    }
    Ok(true)
}
