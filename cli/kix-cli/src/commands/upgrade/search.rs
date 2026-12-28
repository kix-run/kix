//! Find the lines in a project's scripts and CI files that run a command or
//! flag a change record says was removed or changed.
//!
//! A record's `cli` entry is written as a user types it, such as
//! `kix deploy --log-format json`. [`needle`] turns an entry into what a
//! script would contain: `kix`, then the command's words, then each flag the
//! entry names with its value. A command named without flags is a needle only
//! when the record is `error` or `silent`, because only those records say
//! that existing uses may break. Every script runs commands whose output
//! merely changed, so searching for those finds nothing to fix.

use std::io::Read;
use std::path::Path;

use kix::changes::Kind;

/// Files larger than this are not searched.
const MAX_BYTES: u64 = 1024 * 1024;

/// What a project line must contain to use a record's `cli` entry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Needle {
    /// The entry as the record wrote it, printed with each hit.
    pub entry: String,
    pattern: Pattern,
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum Pattern {
    /// A `kix` command that names each word of `path` in order and every
    /// flag in `flags`.
    Kix { path: Vec<String>, flags: Vec<Flag> },
    /// A name that is not a command, such as an environment variable.
    Word(String),
}

/// A flag of a needle: every spelling of it, and the value it must have.
#[derive(Debug, Clone, PartialEq, Eq)]
struct Flag {
    spellings: Vec<String>,
    value: Option<String>,
}

/// Return the needle for one `cli` entry of a record of kind `kind`, or
/// `None` when nothing in a script shows that the change affects it. `cli`
/// is the command tree of this Kix, used only to find the other spellings
/// of a flag, such as `-o` for `--output`.
pub fn needle(entry: &str, kind: Kind, cli: &clap::Command) -> Option<Needle> {
    let words: Vec<&str> = entry.split_whitespace().collect();
    let pattern = match words.first() {
        None => return None,
        Some(w) if *w == "kix" || w.starts_with('-') => kix_pattern(&words, kind, cli)?,
        Some(_) => Pattern::Word(entry.trim().to_string()),
    };
    Some(Needle {
        entry: entry.to_string(),
        pattern,
    })
}

/// Return whether `word` stands for a value the user chooses, such as
/// `FILE` or `<cluster>`, rather than a literal word.
fn placeholder(word: &str) -> bool {
    word.starts_with(['<', '['])
        || (word.chars().any(|c| c.is_ascii_uppercase())
            && word
                .chars()
                .all(|c| c.is_ascii_uppercase() || c == '_' || c == '-'))
}

fn kix_pattern(words: &[&str], kind: Kind, cli: &clap::Command) -> Option<Pattern> {
    let rest = words.strip_prefix(&["kix"]).unwrap_or(words);
    let split = rest
        .iter()
        .position(|w| w.starts_with('-'))
        .unwrap_or(rest.len());
    let path: Vec<String> = rest[..split]
        .iter()
        .filter(|w| !placeholder(w))
        .map(|w| w.to_string())
        .collect();
    let mut flags = Vec::new();
    let mut args = rest[split..].iter().peekable();
    while let Some(word) = args.next() {
        if !word.starts_with('-') || *word == "-" || *word == "--" {
            continue;
        }
        let (name, inline) = match word.split_once('=') {
            Some((n, v)) => (n, Some(v.to_string())),
            None => (*word, None),
        };
        let value = inline.or_else(|| args.next_if(|w| !w.starts_with('-')).map(|w| w.to_string()));
        flags.push(Flag {
            spellings: spellings(cli, &path, name),
            value: value.filter(|v| !placeholder(v)),
        });
    }
    let breaks = matches!(kind, Kind::Error | Kind::Silent);
    if flags.is_empty() && (path.is_empty() || !breaks) {
        return None;
    }
    Some(Pattern::Kix { path, flags })
}

/// Return every spelling of the flag `name` (`--output`, `-o`, and their
/// aliases), looked up first on the command `path` and then anywhere in
/// `cli`, or `name` alone when `cli` has no such flag.
fn spellings(cli: &clap::Command, path: &[String], name: &str) -> Vec<String> {
    let mut at = cli;
    for word in path {
        match at.find_subcommand(word) {
            Some(sub) => at = sub,
            None => break,
        }
    }
    let arg = find_arg(at, name).or_else(|| find_arg(cli, name));
    let Some(arg) = arg else {
        return vec![name.to_string()];
    };
    let mut out: Vec<String> = arg
        .get_long_and_visible_aliases()
        .into_iter()
        .flatten()
        .chain(arg.get_all_aliases().into_iter().flatten())
        .map(|l| format!("--{l}"))
        .collect();
    out.extend(
        arg.get_short_and_visible_aliases()
            .into_iter()
            .flatten()
            .chain(arg.get_all_short_aliases().into_iter().flatten())
            .map(|s| format!("-{s}")),
    );
    out.sort();
    out.dedup();
    out
}

/// Return the flag spelled `name` on `cmd` or any command under it.
fn find_arg<'a>(cmd: &'a clap::Command, name: &str) -> Option<&'a clap::Arg> {
    let spelled = |a: &&clap::Arg| match name.strip_prefix("--") {
        Some(long) => {
            a.get_long() == Some(long) || a.get_all_aliases().is_some_and(|v| v.contains(&long))
        }
        None => name.strip_prefix('-').is_some_and(|s| {
            let mut chars = s.chars();
            let (Some(c), None) = (chars.next(), chars.next()) else {
                return false;
            };
            a.get_short() == Some(c) || a.get_all_short_aliases().is_some_and(|v| v.contains(&c))
        }),
    };
    cmd.get_arguments()
        .find(spelled)
        .or_else(|| cmd.get_subcommands().find_map(|s| find_arg(s, name)))
}

impl Needle {
    fn matches(&self, line: &str) -> bool {
        match &self.pattern {
            Pattern::Word(word) => has_word(line, word),
            Pattern::Kix { path, flags } => {
                let tokens = tokens(line);
                tokens.iter().enumerate().any(|(i, t)| {
                    if !is_kix(t) {
                        return false;
                    }
                    let rest = &tokens[i + 1..];
                    let end = rest
                        .iter()
                        .position(|t| is_kix(t) || ["&&", "||", "|", ";"].contains(t))
                        .unwrap_or(rest.len());
                    runs(&rest[..end], path, flags)
                })
            }
        }
    }
}

/// Split a line into shell-like words, dropping the quotes, commas, and
/// brackets that wrap arguments in YAML, JSON, and Nix, and keeping `;` as
/// a word of its own.
fn tokens(line: &str) -> Vec<&str> {
    let mut out = Vec::new();
    for part in line.split(|c: char| c.is_whitespace() || "\"'`,()[]{}".contains(c)) {
        let mut rest = part;
        while let Some(at) = rest.find(';') {
            out.push(&rest[..at]);
            out.push(";");
            rest = &rest[at + 1..];
        }
        out.push(rest);
    }
    out.retain(|t| !t.is_empty());
    out
}

/// Return whether `token` runs Kix: `kix`, a path ending in `/kix`, or a
/// flake output such as `.#kix`.
fn is_kix(token: &str) -> bool {
    token == "kix" || token.ends_with("/kix") || token.ends_with("#kix")
}

/// Return whether the words of one `kix` command name `path` in order and
/// every flag with its value.
fn runs(args: &[&str], path: &[String], flags: &[Flag]) -> bool {
    let mut words = args.iter();
    path.iter().all(|p| words.any(|a| a == p))
        && flags.iter().all(|f| {
            args.iter().enumerate().any(|(i, a)| {
                f.spellings.iter().any(|s| {
                    let next = args.get(i + 1).copied();
                    match (a.strip_prefix(s.as_str()), &f.value) {
                        (Some(""), None) => true,
                        (Some(""), Some(v)) => next == Some(v.as_str()),
                        (Some(tail), value) => tail
                            .strip_prefix('=')
                            .is_some_and(|t| value.as_deref().is_none_or(|v| t == v)),
                        (None, _) => false,
                    }
                })
            })
        })
}

/// Return whether `word` appears in `line` with no letter, digit, or `_`
/// directly before or after it.
fn has_word(line: &str, word: &str) -> bool {
    let ident = |c: char| c.is_alphanumeric() || c == '_';
    line.match_indices(word).any(|(at, _)| {
        !line[..at].chars().next_back().is_some_and(ident)
            && !line[at + word.len()..].chars().next().is_some_and(ident)
    })
}

/// Return whether the file at `rel`, relative to the project, is a script or
/// CI file by its name. The upgrade notes tell users to check these.
fn script_by_name(rel: &str) -> bool {
    const EXTENSIONS: &[&str] = &[
        "sh",
        "bash",
        "zsh",
        "fish",
        "ps1",
        "nix",
        "mk",
        "Dockerfile",
    ];
    const NAMES: &[&str] = &[
        "Makefile",
        "makefile",
        "GNUmakefile",
        "justfile",
        "Justfile",
        ".justfile",
        "Taskfile.yml",
        "Taskfile.yaml",
        "Jenkinsfile",
        ".gitlab-ci.yml",
        ".pre-commit-config.yaml",
        "lefthook.yml",
        "lefthook.yaml",
        "azure-pipelines.yml",
        "bitbucket-pipelines.yml",
        ".drone.yml",
        "Dockerfile",
        "Containerfile",
        ".envrc",
        ".env",
    ];
    const PATHS: &[&str] = &[".circleci/config.yml"];
    const FOLDERS: &[&str] = &[
        ".github/workflows/",
        ".forgejo/workflows/",
        ".gitea/workflows/",
        ".woodpecker/",
        ".github/actions/",
        ".buildkite/",
        ".tekton/",
    ];
    let name = rel.rsplit('/').next().unwrap_or(rel);
    NAMES.contains(&name)
        || PATHS.contains(&rel)
        || name.starts_with(".woodpecker.")
        || name.starts_with("Dockerfile.")
        || name.starts_with(".env.")
        || FOLDERS.iter().any(|f| rel.starts_with(f))
        || name
            .rsplit_once('.')
            .is_some_and(|(_, ext)| EXTENSIONS.contains(&ext))
}

/// Return whether the file at `path` starts with a shell's `#!` line. Only
/// files with no extension are read for it.
fn shell_shebang(rel: &str, path: &Path) -> bool {
    let name = rel.rsplit('/').next().unwrap_or(rel);
    if name.contains('.') {
        return false;
    }
    let mut head = [0u8; 128];
    let Ok(n) = std::fs::File::open(path).and_then(|mut f| f.read(&mut head)) else {
        return false;
    };
    let line = String::from_utf8_lossy(&head[..n]);
    let line = line.lines().next().unwrap_or("");
    line.starts_with("#!")
        && ["sh", "bash", "zsh", "fish", "dash", "ksh"]
            .iter()
            .any(|s| line.split(['/', ' ']).any(|w| w == *s))
}

/// Return the files git tracks under `dir`, relative to it, or `None` when
/// `dir` is not in a git repository.
pub fn tracked(dir: &Path) -> Option<Vec<String>> {
    let out = std::process::Command::new("git")
        .args(["ls-files", "-z"])
        .current_dir(dir)
        .stderr(std::process::Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    Some(
        out.stdout
            .split(|b| *b == 0)
            .filter(|p| !p.is_empty())
            .map(|p| String::from_utf8_lossy(p).into_owned())
            .collect(),
    )
}

/// Return the lines of `text` with each shell continuation (a line ending
/// in `\`) joined to the next, and the number of each joined line's first
/// line.
fn logical_lines(text: &str) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    let mut current: Option<(usize, String)> = None;
    for (n, line) in text.lines().enumerate() {
        let (start, mut joined) = current.take().unwrap_or((n + 1, String::new()));
        match line.trim_end().strip_suffix('\\') {
            Some(head) => {
                joined.push_str(head);
                joined.push(' ');
                current = Some((start, joined));
            }
            None => {
                joined.push_str(line);
                out.push((start, joined));
            }
        }
    }
    out.extend(current);
    out
}

/// A line in a project file that names a command or flag a record changes.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CliHit {
    pub text: String,
    pub file: String,
    pub line: usize,
}

/// Search the scripts and CI files among `files` under `dir` for each of
/// `needles`.
pub fn search(dir: &Path, files: &[String], needles: &[Needle]) -> Vec<CliHit> {
    let mut hits = Vec::new();
    if needles.is_empty() {
        return hits;
    }
    for rel in files {
        let path = dir.join(rel);
        if std::fs::metadata(&path).map_or(true, |m| !m.is_file() || m.len() > MAX_BYTES) {
            continue;
        }
        if !script_by_name(rel) && !shell_shebang(rel, &path) {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(&path) else {
            continue;
        };
        for (line, joined) in logical_lines(&text) {
            for needle in needles {
                if needle.matches(&joined) {
                    hits.push(CliHit {
                        text: needle.entry.clone(),
                        file: rel.clone(),
                        line,
                    });
                }
            }
        }
    }
    hits
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cli() -> clap::Command {
        crate::cli::command()
    }

    fn hits_as(kind: Kind, line: &str, entry: &str) -> bool {
        needle(entry, kind, &cli()).is_some_and(|n| n.matches(line))
    }

    fn hits(line: &str, entry: &str) -> bool {
        hits_as(Kind::Changed, line, entry)
    }

    #[test]
    fn a_bare_command_is_a_needle_only_when_uses_may_break() {
        assert!(hits_as(Kind::Error, "kix diff prod", "kix diff"));
        assert!(hits_as(Kind::Silent, "  kix status prod", "kix status"));
        assert!(!hits_as(
            Kind::Error,
            "echo kix is great at diff",
            "kix plan"
        ));
        for kind in [Kind::Fixed, Kind::Changed, Kind::Added, Kind::Note] {
            assert_eq!(needle("kix diff", kind, &cli()), None);
        }
        assert!(needle("kix diff --old-flag", Kind::Fixed, &cli()).is_some());
    }

    #[test]
    fn a_flag_matches_only_a_kix_command_that_uses_it() {
        let entry = "kix deploy --log-format json";
        assert!(hits("kix deploy prod --log-format json", entry));
        assert!(hits(
            "  run: ./bin/kix deploy prod --log-format=json",
            entry
        ));
        assert!(!hits("kix deploy prod --log-format text", entry));
        assert!(!hits("kix plan prod --log-format json", entry));
        assert!(!hits("kix deploy prod --log-format-v2 json", entry));
        assert!(!hits("kubectl apply --log-format json", entry));
        assert!(hits("kix plan --old-flag", "--old-flag"));
        assert!(!hits("helm template --old-flag", "--old-flag"));
        assert!(hits(
            "nix run .#kix -- plan prod -o json",
            "kix plan -o json"
        ));
    }

    #[test]
    fn a_flag_value_must_match_and_spellings_are_one_flag() {
        assert!(!hits("kix plan prod -o json", "kix plan -o text"));
        assert!(hits("kix plan prod -o=text", "kix plan -o text"));
        assert!(hits("kix plan prod --output json", "kix plan -o json"));
        assert!(hits("kix plan prod -o json", "kix plan --output json"));
        // A placeholder after a flag takes any value.
        assert!(hits(
            "kix snapshot prod --out /backups",
            "kix snapshot CLUSTER --out DIR"
        ));
    }

    #[test]
    fn a_scan_stops_at_the_next_command() {
        let entry = "kix deploy --log-format json";
        assert!(!hits(
            "kix deploy prod && kix plan --log-format json",
            entry
        ));
        assert!(!hits("kix deploy prod; echo --log-format json", entry));
        assert!(!hits("kix deploy prod | tee --log-format json", entry));
        assert!(hits(
            "kix plan prod; kix deploy prod --log-format json",
            entry
        ));
    }

    #[test]
    fn a_name_that_is_not_a_command_matches_as_a_word() {
        assert!(hits("export KIX_OUTPUT=json", "KIX_OUTPUT"));
        assert!(hits("echo ${KIX_OUTPUT}", "KIX_OUTPUT"));
        assert!(!hits("export KIX_OUTPUT_DIR=x", "KIX_OUTPUT"));
    }

    #[test]
    fn search_reads_only_scripts_and_ci_files() {
        let dir = tempfile::tempdir().unwrap();
        let d = dir.path();
        let line = "kix deploy shop --old-flag\nkix diff prod\n";
        let files = [
            "ci/deploy.sh",
            ".github/workflows/deploy.yml",
            "bin/release",
            "NOTES.md",
            "src/main.rs",
            "data.json",
            "big.sh",
            "missing.sh",
        ];
        for f in &files[..6] {
            let path = d.join(f);
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            let text = if *f == "bin/release" {
                format!("#!/usr/bin/env bash\n{line}")
            } else {
                line.to_string()
            };
            std::fs::write(path, text).unwrap();
        }
        std::fs::write(d.join("big.sh"), line.repeat(100_000)).unwrap();
        let files: Vec<String> = files.map(String::from).into();
        let error = needle("kix diff", Kind::Error, &cli()).unwrap();
        let flag = needle("--old-flag", Kind::Fixed, &cli()).unwrap();
        let hits = search(d, &files, &[flag, error]);
        let found: Vec<(&str, usize, &str)> = hits
            .iter()
            .map(|h| (h.file.as_str(), h.line, h.text.as_str()))
            .collect();
        assert_eq!(
            found,
            [
                ("ci/deploy.sh", 1, "--old-flag"),
                ("ci/deploy.sh", 2, "kix diff"),
                (".github/workflows/deploy.yml", 1, "--old-flag"),
                (".github/workflows/deploy.yml", 2, "kix diff"),
                ("bin/release", 2, "--old-flag"),
                ("bin/release", 3, "kix diff"),
            ]
        );
        assert!(needle("kix diff", Kind::Fixed, &cli()).is_none());
        assert!(search(d, &files, &[]).is_empty());
    }

    #[test]
    fn an_envrc_is_searched_for_a_removed_variable() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(dir.path().join(".envrc"), "export KIX_OUTPUT=json\n").unwrap();
        let n = needle("KIX_OUTPUT", Kind::Error, &cli()).unwrap();
        let hits = search(dir.path(), &[".envrc".to_string()], &[n]);
        assert_eq!(hits.len(), 1);
    }

    #[test]
    fn a_continued_line_is_one_command() {
        let dir = tempfile::tempdir().unwrap();
        std::fs::write(
            dir.path().join("d.sh"),
            "set -e\nkix deploy shop \\\n  --old-flag\n",
        )
        .unwrap();
        let n = needle("kix deploy --old-flag", Kind::Error, &cli()).unwrap();
        let hits = search(dir.path(), &["d.sh".to_string()], &[n]);
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].line, 2);
    }
}
