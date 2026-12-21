//! Objects saved from a Kubernetes cluster, served to Kix's readers by a
//! read-only API server inside this process.
//!
//! The saved objects come from files such as `kubectl get -o json` or
//! `-o yaml` writes: a `List` of objects, one object, or several YAML
//! documents. [`SavedObjects::client`] gives a `kube::Client` whose requests never
//! leave the process, so code that reads a live cluster reads the saved
//! objects the same way and opens no connection.
//!
//! The server answers GET and LIST, and refuses every other request. It
//! serves the kinds the saved objects hold, and Kix's own kinds, even with no
//! object of them. A LIST of a kind it serves gives every saved object of that
//! kind, so a kind the files hold is taken to be listed in full. Discovery of
//! the saved objects lists only some of the kinds a cluster serves, so
//! [`Discovery::partial`] marks it, and a reader counts an object of a kind
//! it lacks as not read rather than missing. `/version` answers 404, because a
//! listing does not say the Kubernetes version.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use bytes::Bytes;
use http_body_util::Full;
use kube::Client;
use kube::core::{ApiResource, GroupVersionKind};
use serde_json::{Value, json};

use crate::manifest::keys;
use crate::manifest::lifecycle::{PACKAGE_INSTANCE_KIND, RECORD_KIND};

/// What went wrong reading saved objects.
#[derive(Debug, thiserror::Error)]
pub enum SavedError {
    #[error("Cannot read saved objects from {path}: {source}")]
    Read {
        path: String,
        source: std::io::Error,
    },
    #[error("{path} is not JSON or YAML that Kix can read: {message}")]
    Parse { path: String, message: String },
    #[error(
        "Object {number} of {path} has no apiVersion or kind, so Kix cannot tell what it is. \
         Save objects with `kubectl get --show-managed-fields -o json`, which writes both."
    )]
    NoKind { path: String, number: usize },
    #[error("{path} holds no JSON or YAML files.")]
    EmptyDirectory { path: String },
    #[error(
        "None of the saved objects has metadata.managedFields, which Kix needs to tell the \
         objects it deployed from copies and to check them for changes. \
         kubectl leaves the field out unless asked. \
         Next: save the objects again with `kubectl get --show-managed-fields -o json`."
    )]
    NoManagedFields,
}

/// One kind the saved objects hold.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Served {
    group: String,
    version: String,
    kind: String,
    plural: String,
    namespaced: bool,
}

/// Objects saved from a Kubernetes cluster.
#[derive(Debug, Clone, Default)]
pub struct SavedObjects {
    objects: Vec<Value>,
    /// Where the objects came from, as given: file paths, folders, or `-`
    /// for standard input.
    sources: Vec<String>,
}

impl SavedObjects {
    /// Read the objects in `paths`. A path is a file, a folder whose
    /// `.json`, `.yaml`, and `.yml` files are read in name order, or `-` for
    /// standard input. A later copy of an object replaces an earlier one.
    pub fn read(paths: &[PathBuf]) -> Result<SavedObjects, SavedError> {
        let mut saved = SavedObjects::default();
        for path in paths {
            let shown = path.display().to_string();
            if shown == "-" {
                let mut text = String::new();
                std::io::Read::read_to_string(&mut std::io::stdin(), &mut text).map_err(
                    |source| SavedError::Read {
                        path: "standard input".to_string(),
                        source,
                    },
                )?;
                saved.add_text("standard input", &text)?;
            } else if path.is_dir() {
                let files = files_in(path)?;
                if files.is_empty() {
                    return Err(SavedError::EmptyDirectory { path: shown });
                }
                for file in files {
                    saved.add_file(&file)?;
                }
            } else {
                saved.add_file(path)?;
            }
            saved.sources.push(shown);
        }
        let stripped = !saved.objects.is_empty()
            && saved
                .objects
                .iter()
                .all(|o| o["metadata"]["managedFields"].is_null());
        if stripped {
            return Err(SavedError::NoManagedFields);
        }
        Ok(saved)
    }

    /// Return saved objects that hold `objects`, each an object or a
    /// `List` of them.
    pub fn of_values(objects: impl IntoIterator<Item = Value>) -> SavedObjects {
        let mut saved = SavedObjects::default();
        for value in objects {
            for object in flatten(value) {
                saved.insert(object);
            }
        }
        saved
    }

    /// Return where the objects came from, as given.
    pub fn sources(&self) -> &[String] {
        &self.sources
    }

    /// Return the saved objects.
    pub fn objects(&self) -> &[Value] {
        &self.objects
    }

    fn add_file(&mut self, path: &Path) -> Result<(), SavedError> {
        let shown = path.display().to_string();
        let text = std::fs::read_to_string(path).map_err(|source| SavedError::Read {
            path: shown.clone(),
            source,
        })?;
        self.add_text(&shown, &text)
    }

    fn add_text(&mut self, shown: &str, text: &str) -> Result<(), SavedError> {
        let documents: Vec<Value> = match serde_json::from_str::<Value>(text) {
            Ok(value) => vec![value],
            Err(json_error) => {
                crate::yaml::from_multiple::<Value>(text).map_err(|e| SavedError::Parse {
                    path: shown.to_string(),
                    message: if text.trim_start().starts_with(['{', '[']) {
                        json_error.to_string()
                    } else {
                        e.to_string()
                    },
                })?
            }
        };
        let mut index = 0;
        for document in documents.into_iter().filter(|d| !d.is_null()) {
            for object in flatten(document) {
                if object["apiVersion"].as_str().is_none() || object["kind"].as_str().is_none() {
                    return Err(SavedError::NoKind {
                        path: shown.to_string(),
                        number: index + 1,
                    });
                }
                self.insert(object);
                index += 1;
            }
        }
        Ok(())
    }

    fn insert(&mut self, object: Value) {
        let key = |o: &Value| {
            (
                group_of(o["apiVersion"].as_str().unwrap_or_default()).to_string(),
                o["kind"].clone(),
                o["metadata"]["namespace"].clone(),
                o["metadata"]["name"].clone(),
            )
        };
        let wanted = key(&object);
        match self.objects.iter().position(|o| key(o) == wanted) {
            Some(i) => self.objects[i] = object,
            None => self.objects.push(object),
        }
    }

    /// Return the kinds to serve: those of the saved objects, in the order
    /// first seen, then Kix's own kinds that none of them is.
    fn served(&self) -> Vec<Served> {
        let mut served: Vec<Served> = Vec::new();
        for object in &self.objects {
            let api_version = object["apiVersion"].as_str().unwrap_or_default();
            let kind = object["kind"].as_str().unwrap_or_default();
            let group = group_of(api_version);
            let version = api_version.rsplit('/').next().unwrap_or_default();
            let namespaced = object["metadata"]["namespace"].as_str().is_some();
            match served
                .iter_mut()
                .find(|s| s.group == group && s.version == version && s.kind == kind)
            {
                Some(s) => s.namespaced |= namespaced,
                None => served.push(Served {
                    group: group.to_string(),
                    version: version.to_string(),
                    kind: kind.to_string(),
                    plural: plural_of(group, version, kind),
                    namespaced,
                }),
            }
        }
        for (kind, plural, namespaced) in [
            (RECORD_KIND, "activations", false),
            (super::head::KIND, super::head::PLURAL, false),
            (super::revision::KIND, super::revision::PLURAL, false),
            (PACKAGE_INSTANCE_KIND, "packageinstances", true),
        ] {
            if !served
                .iter()
                .any(|s| s.group == keys::GROUP && s.kind == kind)
            {
                served.push(Served {
                    group: keys::GROUP.to_string(),
                    version: "v1alpha1".to_string(),
                    kind: kind.to_string(),
                    plural: plural.to_string(),
                    namespaced,
                });
            }
        }
        served
    }

    /// Return a client whose requests this process answers from the saved
    /// objects. It opens no connection.
    pub fn client(&self) -> Client {
        let server = std::sync::Arc::new(Server {
            served: self.served(),
            objects: self.objects.clone(),
        });
        let service = tower::service_fn(move |req: http::Request<kube::client::Body>| {
            let server = server.clone();
            async move {
                let aggregated = req.headers().get(http::header::ACCEPT).is_some_and(|v| {
                    String::from_utf8_lossy(v.as_bytes()).contains("as=APIGroupDiscoveryList")
                });
                let (status, body) = server.answer(
                    req.method(),
                    req.uri().path(),
                    req.uri().query().unwrap_or_default(),
                    aggregated,
                );
                let response = http::Response::builder()
                    .status(status)
                    .header("content-type", "application/json")
                    .body(Full::new(Bytes::from(body.to_string())))
                    .expect("a response from a status code and a JSON body");
                Ok::<_, std::convert::Infallible>(response)
            }
        });
        // The client talks to the server above, which has no kubeconfig and
        // needs no session.
        #[allow(clippy::disallowed_methods)]
        Client::new(service, "default")
    }
}

/// Return the files of folder `dir` that hold JSON or YAML, in name order.
fn files_in(dir: &Path) -> Result<Vec<PathBuf>, SavedError> {
    let entries = std::fs::read_dir(dir).map_err(|source| SavedError::Read {
        path: dir.display().to_string(),
        source,
    })?;
    let mut files = Vec::new();
    for entry in entries {
        let path = entry
            .map_err(|source| SavedError::Read {
                path: dir.display().to_string(),
                source,
            })?
            .path();
        let wanted = path
            .extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| matches!(e, "json" | "yaml" | "yml"));
        if wanted && path.is_file() {
            files.push(path);
        }
    }
    files.sort();
    Ok(files)
}

/// Return the objects of `value`: the items of a `List`, each flattened in
/// turn, or `value` itself.
fn flatten(value: Value) -> Vec<Value> {
    let is_list =
        value["kind"].as_str().is_some_and(|k| k.ends_with("List")) && value["items"].is_array();
    if !is_list {
        return vec![value];
    }
    match value {
        Value::Object(mut map) => match map.remove("items") {
            Some(Value::Array(items)) => items.into_iter().flat_map(flatten).collect(),
            _ => Vec::new(),
        },
        _ => Vec::new(),
    }
}

fn group_of(api_version: &str) -> &str {
    api_version.rsplit_once('/').map_or("", |(group, _)| group)
}

fn plural_of(group: &str, version: &str, kind: &str) -> String {
    ApiResource::from_gvk(&GroupVersionKind::gvk(group, version, kind)).plural
}

/// The read-only API server [`SavedObjects::client`] talks to.
struct Server {
    served: Vec<Served>,
    objects: Vec<Value>,
}

impl Server {
    fn answer(
        &self,
        method: &http::Method,
        path: &str,
        query: &str,
        aggregated: bool,
    ) -> (u16, Value) {
        if method != http::Method::GET {
            return status(
                405,
                "MethodNotAllowed",
                "saved objects are read-only; this server answers only GET and LIST",
            );
        }
        match path.trim_matches('/') {
            "api" | "apis" if !aggregated => {
                return status(
                    406,
                    "NotAcceptable",
                    "saved objects are served with aggregated discovery only",
                );
            }
            "api" => return (200, self.discovery(true)),
            "apis" => return (200, self.discovery(false)),
            _ => {}
        }
        let Some(target) = self.target(path) else {
            return status(404, "NotFound", &format!("nothing is saved at {path}"));
        };
        let selector = match Selector::parse(query) {
            Ok(selector) => selector,
            Err(message) => return status(400, "BadRequest", &message),
        };
        let mut found = self
            .objects
            .iter()
            .filter(|o| target.holds(o) && selector.matches(o));
        match &target.name {
            Some(name) => match found.next() {
                Some(object) => (200, object.clone()),
                None => status(
                    404,
                    "NotFound",
                    &format!("{} '{name}' not found", target.served.plural),
                ),
            },
            None => (
                200,
                json!({
                    "apiVersion": target.api_version(),
                    "kind": format!("{}List", target.served.kind),
                    "metadata": { "resourceVersion": "" },
                    "items": found.cloned().collect::<Vec<Value>>(),
                }),
            ),
        }
    }

    /// Return the aggregated discovery document of the core group (`core`)
    /// or of the other groups.
    fn discovery(&self, core: bool) -> Value {
        let mut groups: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
        for s in self.served.iter().filter(|s| s.group.is_empty() == core) {
            let versions = groups.entry(&s.group).or_default();
            if !versions.contains(&s.version.as_str()) {
                versions.push(&s.version);
            }
        }
        let items: Vec<Value> = groups
            .into_iter()
            .map(|(group, versions)| {
                let versions: Vec<Value> = versions
                    .into_iter()
                    .map(|version| {
                        let resources: Vec<Value> = self
                            .served
                            .iter()
                            .filter(|s| s.group == group && s.version == version)
                            .map(|s| {
                                json!({
                                    "resource": s.plural,
                                    "responseKind": { "group": "", "version": "", "kind": s.kind },
                                    "scope": if s.namespaced { "Namespaced" } else { "Cluster" },
                                    "verbs": ["get", "list"],
                                })
                            })
                            .collect();
                        json!({ "version": version, "resources": resources, "freshness": "Current" })
                    })
                    .collect();
                let metadata = if group.is_empty() {
                    json!({})
                } else {
                    json!({ "name": group })
                };
                json!({ "metadata": metadata, "versions": versions })
            })
            .collect();
        json!({
            "kind": "APIGroupDiscoveryList",
            "apiVersion": "apidiscovery.k8s.io/v2",
            "metadata": {},
            "items": items,
        })
    }

    /// Return what a resource path asks for, or `None` for a path that
    /// names no served kind.
    fn target(&self, path: &str) -> Option<Target<'_>> {
        let segs: Vec<&str> = path.trim_matches('/').split('/').collect();
        let (group, version, rest) = match segs.as_slice() {
            ["api", v, rest @ ..] => ("", *v, rest),
            ["apis", g, v, rest @ ..] => (*g, *v, rest),
            _ => return None,
        };
        let find = |plural: &str| {
            self.served
                .iter()
                .find(|s| s.group == group && s.version == version && s.plural == plural)
        };
        let (namespace, served, name) = match rest {
            ["namespaces", ns, plural] => (Some(*ns), find(plural)?, None),
            ["namespaces", ns, plural, name] => (Some(*ns), find(plural)?, Some(*name)),
            [plural] => (None, find(plural)?, None),
            [plural, name] => (None, find(plural)?, Some(*name)),
            _ => return None,
        };
        Some(Target {
            served,
            namespace: namespace.map(str::to_string),
            name: name.map(str::to_string),
        })
    }
}

struct Target<'a> {
    served: &'a Served,
    namespace: Option<String>,
    name: Option<String>,
}

impl Target<'_> {
    fn api_version(&self) -> String {
        if self.served.group.is_empty() {
            self.served.version.clone()
        } else {
            format!("{}/{}", self.served.group, self.served.version)
        }
    }

    /// Return whether `o` is an object this target asks for. Any version of
    /// the kind's group answers, as the API server converts between them.
    fn holds(&self, o: &Value) -> bool {
        let meta = &o["metadata"];
        o["kind"] == self.served.kind.as_str()
            && group_of(o["apiVersion"].as_str().unwrap_or_default()) == self.served.group
            && self
                .namespace
                .as_deref()
                .is_none_or(|ns| meta["namespace"] == ns)
            && self.name.as_deref().is_none_or(|n| meta["name"] == n)
    }
}

/// The `labelSelector` and `fieldSelector` of a LIST.
#[derive(Debug, Default, PartialEq, Eq)]
struct Selector {
    labels: Vec<Term>,
    /// `(field, value)` pairs: `metadata.name` or `metadata.namespace`.
    fields: Vec<(String, String)>,
}

/// One term of a label selector, as Kubernetes defines them.
#[derive(Debug, PartialEq, Eq)]
enum Term {
    Exists(String),
    Absent(String),
    In(String, Vec<String>),
    NotIn(String, Vec<String>),
}

impl Selector {
    fn parse(query: &str) -> Result<Selector, String> {
        let mut selector = Selector::default();
        for pair in query.split('&').filter(|p| !p.is_empty()) {
            let (key, value) = pair.split_once('=').unwrap_or((pair, ""));
            let value = decode(value);
            match key {
                "labelSelector" => selector.labels.extend(label_terms(&value)?),
                "fieldSelector" => {
                    for term in value.split(',').filter(|t| !t.is_empty()) {
                        let (field, wanted) = term
                            .split_once("==")
                            .or_else(|| term.split_once('='))
                            .ok_or_else(|| {
                                format!("field selector term {term:?} is not field=value")
                            })?;
                        if !matches!(field, "metadata.name" | "metadata.namespace") {
                            return Err(format!(
                                "saved objects can be selected by metadata.name and metadata.namespace only, not {field}"
                            ));
                        }
                        selector
                            .fields
                            .push((field.to_string(), wanted.to_string()));
                    }
                }
                _ => {}
            }
        }
        Ok(selector)
    }

    fn matches(&self, o: &Value) -> bool {
        let label = |k: &str| o["metadata"]["labels"][k].as_str();
        let labels = self.labels.iter().all(|term| match term {
            Term::Exists(k) => label(k).is_some(),
            Term::Absent(k) => label(k).is_none(),
            Term::In(k, values) => label(k).is_some_and(|v| values.iter().any(|w| w == v)),
            Term::NotIn(k, values) => label(k).is_none_or(|v| !values.iter().any(|w| w == v)),
        });
        let fields = self.fields.iter().all(|(field, wanted)| {
            let key = field.trim_start_matches("metadata.");
            o["metadata"][key].as_str().unwrap_or_default() == wanted
        });
        labels && fields
    }
}

/// Parse a label selector: `k`, `!k`, `k=v`, `k==v`, `k!=v`, `k in (a,b)`,
/// and `k notin (a,b)`, joined by commas.
fn label_terms(selector: &str) -> Result<Vec<Term>, String> {
    let mut terms = Vec::new();
    let mut depth = 0;
    let mut start = 0;
    let mut parts = Vec::new();
    for (i, c) in selector.char_indices() {
        match c {
            '(' => depth += 1,
            ')' => depth -= 1,
            ',' if depth == 0 => {
                parts.push(&selector[start..i]);
                start = i + 1;
            }
            _ => {}
        }
    }
    parts.push(&selector[start..]);
    for part in parts.into_iter().map(str::trim).filter(|p| !p.is_empty()) {
        let set = |rest: &str| -> Result<Vec<String>, String> {
            let inner = rest
                .trim()
                .strip_prefix('(')
                .and_then(|r| r.strip_suffix(')'))
                .ok_or_else(|| format!("label selector term {part:?} has no (values)"))?;
            Ok(inner.split(',').map(|v| v.trim().to_string()).collect())
        };
        let term = if let Some(key) = part.strip_prefix('!') {
            Term::Absent(key.trim().to_string())
        } else if let Some((key, rest)) = part.split_once(" notin ") {
            Term::NotIn(key.trim().to_string(), set(rest)?)
        } else if let Some((key, rest)) = part.split_once(" in ") {
            Term::In(key.trim().to_string(), set(rest)?)
        } else if let Some((key, value)) = part.split_once("!=") {
            Term::NotIn(key.trim().to_string(), vec![value.trim().to_string()])
        } else if let Some((key, value)) = part.split_once("==").or_else(|| part.split_once('=')) {
            Term::In(key.trim().to_string(), vec![value.trim().to_string()])
        } else {
            Term::Exists(part.to_string())
        };
        terms.push(term);
    }
    Ok(terms)
}

/// Decode a URL query value: `%XX` escapes and `+` for a space.
fn decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' => out.push(b' '),
            b'%' if i + 2 < bytes.len() => {
                let hex = std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or_default();
                match u8::from_str_radix(hex, 16) {
                    Ok(b) => {
                        out.push(b);
                        i += 2;
                    }
                    Err(_) => out.push(b'%'),
                }
            }
            b => out.push(b),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn status(code: u16, reason: &str, message: &str) -> (u16, Value) {
    (
        code,
        json!({
            "kind": "Status",
            "apiVersion": "v1",
            "metadata": {},
            "status": "Failure",
            "reason": reason,
            "message": message,
            "code": code,
        }),
    )
}

#[cfg(test)]
#[path = "saved_tests.rs"]
mod tests;
