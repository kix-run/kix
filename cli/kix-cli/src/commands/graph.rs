use kix::cluster::graph::{GraphListing, ResourceGraph};
use miette::{IntoDiagnostic, Result};

use crate::cli::{GraphArgs, OutputFormat};
use crate::output::{self, CommandResponse};

use super::CommandContext;

/// The dependency graph of a cluster's resources. JSON and YAML print the
/// graph's nodes and edges.
#[derive(serde::Serialize, schemars::JsonSchema)]
#[serde(transparent)]
pub(crate) struct GraphResponse<'a> {
    listing: GraphListing,
    /// Rendered only in the format asked for, because the tree of a large
    /// cluster can take hundreds of megabytes.
    #[serde(skip)]
    #[schemars(skip)]
    graph: &'a ResourceGraph<'a>,
}

impl CommandResponse for GraphResponse<'_> {
    fn text(&self) -> String {
        let tree = self.graph.to_tree();
        if tree.is_empty() {
            "(no resources)".to_string()
        } else {
            tree
        }
    }

    fn render(&self, format: OutputFormat) -> Result<String> {
        match format {
            OutputFormat::Tree => Ok(self.text()),
            OutputFormat::Dot => Ok(self.graph.to_dot()),
            other => output::render(self, other),
        }
    }
}

pub fn run(args: &GraphArgs, ctx: &mut CommandContext) -> Result<()> {
    let manifests = match &args.bundle {
        Some(path) => {
            let build = super::read_bundle(path, &[], &args.cluster)?;
            let mut manifests: Vec<serde_json::Value> = build
                .into_graph()
                .resources
                .into_values()
                .map(|r| r.manifest)
                .collect();
            manifests.sort_by_cached_key(kix::eval::cli_backend::manifest_sort_key);
            manifests
        }
        None => ctx.eval_cluster_or_suggest(&args.cluster)?.raw_manifests,
    };

    let graph = ResourceGraph::from_manifests(&manifests).into_diagnostic()?;

    output::result(&GraphResponse {
        listing: graph.listing(),
        graph: &graph,
    })?;

    crate::esay!(
        "{} resources, {} dependencies",
        graph.node_count(),
        graph.edge_count()
    );

    Ok(())
}
