"""Read, check, and render the change records under `changes/`.

Each change is one Markdown file with a TOML header between `+++` lines.
`changes/<name>.md` is not released yet. `changes/<version>/<name>.md` was
released in that version. `changes/README.md` documents the format.

`scripts/change-records.py` is the command line. Other scripts import the
parser from here.
"""

from __future__ import annotations

import collections
import dataclasses
import datetime
import pathlib
import random
import re
import subprocess
import tomllib

SCHEMA = "kix.run/changes/v1"
# A released version, the only name a folder under changes/ may have.
VERSION_RE = re.compile(r"\d+\.\d+\.\d+")
CHANGES_DIR = "changes"
README = "README.md"

# Kind, CHANGELOG heading, and whether it breaks, in CHANGELOG order.
KINDS: list[tuple[str, str, bool]] = [
    ("error", "Breaking (shows an error)", True),
    ("silent", "Breaking (no error)", True),
    ("note", "Upgrade notes", False),
    ("security", "Security", False),
    ("added", "Added", False),
    ("changed", "Changed", False),
    ("fixed", "Fixed", False),
]
KIND_NAMES = [kind for kind, _, _ in KINDS]
BREAKING_KINDS = {kind for kind, _, breaking in KINDS if breaking}

LIST_FIELDS = ("packages", "library", "cli", "cve")
BOOL_FIELDS = (
    "state",
    "touches-data",
    "required-stop",
    "older-cannot-read",
    "removed",
    "permanent",
)
STRING_FIELDS = ("kind", "id", "workaround", "remove-in")
FIELDS = set(LIST_FIELDS) | set(BOOL_FIELDS) | set(STRING_FIELDS)

# How a record names something experimental: a package as
# `experimental/<name>`, a contract as `kix.contracts.experimental.<name>`.
EXPERIMENTAL_PACKAGE = "experimental/"
EXPERIMENTAL_CONTRACT = "kix.contracts.experimental."
EXPERIMENTAL_HEADING = "Breaking in experimental packages and contracts"
# Records with `older-cannot-read = true` decide the order of an upgrade, so
# the CHANGELOG lists them first under this heading, whatever their kind.
BEFORE_UPGRADE_HEADING = "Before you upgrade"

ID_RE = re.compile(r"^K[0-9]{4}$")
# `remove-in` names the minor release that removes the record's refusal or
# compatibility code, such as `0.13`.
REMOVE_IN_RE = re.compile(r"^[0-9]+\.[0-9]+$")
# The fields that track whether and when an `error` record's refusal goes:
# `permanent` for a lasting check, `remove-in` and `removed` for a refusal of
# an old form. They stay out of the JSON asset, so a shipped record may still
# change them.
REMOVAL_FIELDS = ("remove-in", "removed", "permanent")
HEADER_FENCE = "+++"


class RecordError(Exception):
    """A record, or the set of records, breaks the format."""


@dataclasses.dataclass
class Record:
    name: str
    path: pathlib.Path
    version: str | None
    kind: str
    packages: list[str]
    library: list[str]
    cli: list[str]
    state: bool
    touches_data: bool
    required_stop: bool
    id: str | None
    cve: list[str]
    workaround: str | None
    body: str
    remove_in: str | None = None
    removed: bool = False
    permanent: bool = False
    older_cannot_read: bool = False

    @property
    def experimental(self) -> bool:
        """Return whether the record is only about experimental packages and contracts.

        Such a record may break in a patch release.
        """
        named = self.packages + self.library
        return (
            bool(named)
            and not self.cli
            and not self.state
            and all(p.startswith(EXPERIMENTAL_PACKAGE) for p in self.packages)
            and all(s.startswith(EXPERIMENTAL_CONTRACT) for s in self.library)
        )

    @property
    def breaks_stable(self) -> bool:
        """Return whether the record breaks something that is not experimental."""
        return self.kind in BREAKING_KINDS and not self.experimental

    def bullet(self) -> str:
        """Return the CHANGELOG bullet: the body on one line, then the id."""
        paragraphs = re.split(r"\n\s*\n", self.body.strip())
        text = " ".join(" ".join(p.split()) for p in paragraphs)
        if self.workaround:
            text += f" To get the fix without upgrading: {self.workaround.strip()}"
        if self.id:
            text += f" [{self.id}]"
        return f"- {text}"

    def first_sentence(self) -> str:
        """Return the body's first sentence on one line."""
        text = " ".join(self.body.split())
        match = re.match(r"(.+?[.!?])(\s|$)", text)
        return match.group(1) if match else text

    def to_json(self) -> dict:
        return {
            "name": self.name,
            "kind": self.kind,
            "packages": self.packages,
            "library": self.library,
            "cli": self.cli,
            "state": self.state,
            "touchesData": self.touches_data,
            "requiredStop": self.required_stop,
            "olderCannotRead": self.older_cannot_read,
            "id": self.id,
            "cve": self.cve,
            "workaround": self.workaround,
            "body": self.body,
            "experimental": self.experimental,
        }


def split_header(text: str) -> tuple[str, str]:
    """Return the TOML header and the body of a record's text."""
    lines = text.splitlines(keepends=True)
    if not lines or lines[0].strip() != HEADER_FENCE:
        raise RecordError("the file must start with a `+++` line")
    for i, line in enumerate(lines[1:], start=1):
        if line.strip() == HEADER_FENCE:
            return "".join(lines[1:i]), "".join(lines[i + 1 :])
    raise RecordError("the header has no closing `+++` line")


def parse_record(path: pathlib.Path, text: str, version: str | None = None) -> Record:
    """Parse one record and check its fields. Raise RecordError listing every problem."""
    header_text, body = split_header(text)
    try:
        header = tomllib.loads(header_text)
    except tomllib.TOMLDecodeError as e:
        raise RecordError(f"the header is not valid TOML: {e}") from None

    problems: list[str] = []
    for key in sorted(set(header) - FIELDS):
        problems.append(
            f"unknown field `{key}`. The fields are: {', '.join(sorted(FIELDS))}"
        )
    for key in LIST_FIELDS:
        value = header.get(key, [])
        if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
            problems.append(f"`{key}` must be a list of strings")
    for key in BOOL_FIELDS:
        if not isinstance(header.get(key, False), bool):
            problems.append(f"`{key}` must be true or false")
    for key in STRING_FIELDS:
        if key in header and not isinstance(header[key], str):
            problems.append(f"`{key}` must be a string")

    kind = header.get("kind")
    if kind is None:
        problems.append(f"`kind` is required. Use one of: {', '.join(KIND_NAMES)}")
    elif isinstance(kind, str) and kind not in KIND_NAMES:
        problems.append(
            f'`kind = "{kind}"` is unknown. Use one of: {", ".join(KIND_NAMES)}'
        )

    record_id = header.get("id")
    if isinstance(record_id, str) and not ID_RE.match(record_id):
        problems.append(
            f'`id = "{record_id}"` must be K and four digits, such as K0001'
        )
    if kind == "error" and record_id is None:
        problems.append(
            '`kind = "error"` needs an `id`. Run `scripts/change-records.py next-id` to get one'
        )
    if header.get("touches-data") is True and kind != "silent":
        problems.append('`touches-data` is only for `kind = "silent"`')
    if header.get("required-stop") is True and header.get("state") is not True:
        problems.append("`required-stop` needs `state = true`")
    if header.get("older-cannot-read") is True and header.get("state") is not True:
        problems.append("`older-cannot-read` needs `state = true`")
    remove_in = header.get("remove-in")
    if isinstance(remove_in, str) and not REMOVE_IN_RE.match(remove_in):
        problems.append(
            f'`remove-in = "{remove_in}"` must be a minor release, MAJOR.MINOR, such as "0.13"'
        )
    if header.get("removed") is True and remove_in is None:
        problems.append("`removed` needs `remove-in`")
    permanent = header.get("permanent") is True
    if "permanent" in header and kind != "error":
        problems.append('`permanent` is only for `kind = "error"`')
    elif permanent and remove_in is not None:
        problems.append(
            "set either `permanent = true` or `remove-in`, not both. "
            "`permanent` marks a lasting check, and `remove-in` a refusal of an old form"
        )
    elif kind == "error" and version is None and not permanent and remove_in is None:
        problems.append(
            "an `error` record needs `permanent = true` when its check is lasting, "
            'such as a Kubernetes version range, or `remove-in = "<MAJOR.MINOR>"` when '
            "it refuses an old form that a later minor release stops refusing"
        )
    # `kix upgrade` searches the project's files for each `cli` entry. A
    # first word that is not `kix`, a flag, or a variable is searched as a
    # plain word, and a word such as `deploy` matches every line that holds
    # it. Records already released keep what they shipped with.
    if version is None:
        for entry in header.get("cli", []):
            first = entry.split()[0] if isinstance(entry, str) and entry.split() else ""
            if not (
                first == "kix"
                or first.startswith("-")
                or re.fullmatch(r"[A-Z][A-Z0-9_]*", first)
            ):
                problems.append(
                    f'`cli` entry "{entry}" is not a command, flag, or variable as a user types it. '
                    "Write a command with `kix` first (`kix deploy`), a flag with its dashes "
                    "(`--timeout`), or a variable in capitals (`KIX_OUTPUT`)"
                )
    if header.get("cve") and kind != "security":
        problems.append('`cve` is only for `kind = "security"`')
    if kind == "security":
        workaround = header.get("workaround")
        if "workaround" in header and (
            not isinstance(workaround, str) or not workaround.strip()
        ):
            problems.append(
                "`workaround` must say how to get the fix without upgrading. Leave it out when there is no workaround"
            )
    elif "workaround" in header:
        problems.append('`workaround` is only for `kind = "security"`')
    if not body.strip():
        problems.append(
            "the text below the header is empty. Describe the change for users"
        )
    elif any(
        line.lstrip().startswith(("- ", "* ", "```")) for line in body.splitlines()
    ):
        problems.append(
            "the text must be plain paragraphs, with no list or code block. "
            "It becomes one bullet in CHANGELOG.md"
        )

    if problems:
        raise RecordError("; ".join(problems))

    def strings(key: str) -> list[str]:
        return list(header.get(key, []))

    return Record(
        name=path.stem,
        path=path,
        version=version,
        kind=kind,
        packages=strings("packages"),
        library=strings("library"),
        cli=strings("cli"),
        state=header.get("state", False),
        touches_data=header.get("touches-data", False),
        required_stop=header.get("required-stop", False),
        id=record_id,
        cve=strings("cve"),
        workaround=header.get("workaround"),
        body=body.strip() + "\n",
        remove_in=remove_in,
        removed=header.get("removed", False),
        permanent=permanent,
        older_cannot_read=header.get("older-cannot-read", False),
    )


def record_paths(root: pathlib.Path) -> list[tuple[pathlib.Path, str | None]]:
    """Return every record file under `changes/` with its release version, or None."""
    changes = root / CHANGES_DIR
    if not changes.is_dir():
        return []
    found: list[tuple[pathlib.Path, str | None]] = []
    for entry in sorted(changes.iterdir()):
        if entry.is_dir():
            found.extend((p, entry.name) for p in sorted(entry.glob("*.md")))
        elif entry.suffix == ".md" and entry.name != README:
            found.append((entry, None))
    return found


# An id as an error carries it: in brackets in a message, such as `[K0001]`,
# as the `id` field of a `kix.fail` error, such as `id = "K0001";`, or as the
# `id` field of a Rust struct, such as `id: "K0001",`.
ID_IN_SOURCE_RE = re.compile(r'\[(K\d{4})\]|\bid\s*[=:]\s*"\[?(K\d{4})\]?"')


def ids_in_source(root: pathlib.Path) -> set[str]:
    """Return every id an error carries in Nix, Rust, and TOML files under kix/ and cli/."""
    found: set[str] = set()
    for top in ("kix", "cli"):
        for path in (root / top).rglob("*"):
            if path.suffix not in (".nix", ".rs", ".toml") or not path.is_file():
                continue
            try:
                for bracketed, field in ID_IN_SOURCE_RE.findall(path.read_text()):
                    found.add(bracketed or field)
            except (OSError, UnicodeDecodeError):
                continue
    return found


def removed_packages(packages_dir: pathlib.Path) -> set[str]:
    """Return the packages `kix/packages/removed.toml` names, as a record names them."""
    path = packages_dir / "removed.toml"
    if not path.is_file():
        return set()
    return set(tomllib.loads(path.read_text()))


def load(root: pathlib.Path) -> tuple[list[Record], list[str]]:
    """Read every record. Return the records that parse and a list of problems."""
    records: list[Record] = []
    problems: list[str] = []
    changes = root / CHANGES_DIR
    for entry in sorted(changes.iterdir()) if changes.is_dir() else []:
        if entry.is_dir() and not VERSION_RE.fullmatch(entry.name):
            problems.append(
                f"{entry.relative_to(root)}/: a folder under changes/ must be a released "
                "version such as 0.10.0. Put a new record directly in changes/, and "
                "replace any `/` in its name"
            )
    for path, version in record_paths(root):
        rel = path.relative_to(root)
        try:
            records.append(parse_record(path, path.read_text(), version))
        except RecordError as e:
            problems.append(f"{rel}: {e}")
    packages_dir = root / "kix" / "packages"
    if packages_dir.is_dir():
        removed = removed_packages(packages_dir)
        for record in records:
            if record.version is not None:
                continue
            for name in record.packages:
                if name in removed:
                    continue
                level, folder = (
                    ("experimental", name.removeprefix(EXPERIMENTAL_PACKAGE))
                    if name.startswith(EXPERIMENTAL_PACKAGE)
                    else ("stable", name)
                )
                if not (packages_dir / level / folder).is_dir():
                    problems.append(
                        f"{record.path.relative_to(root)}: `{name}` in `packages` is not a "
                        f"folder under kix/packages/{level}/. Use the package's folder name, "
                        f"with `{EXPERIMENTAL_PACKAGE}` before it for an experimental package"
                    )
    # An `error` record describes a refusal, and the refusal prints the id.
    # Released records are not checked: their refusals are removed later.
    pending = [r for r in records if r.version is None and r.kind == "error" and r.id]
    if pending and (root / "kix").is_dir():
        printed = ids_in_source(root)
        for record in pending:
            if record.id not in printed:
                problems.append(
                    f"{record.path.relative_to(root)}: no file under kix/ or cli/ prints "
                    f"[{record.id}]. Give the error that refuses the old form the id: "
                    f'`kix.fail {{ id = "{record.id}"; ... }}`, or start its message with [{record.id}]'
                )
    problems += early_removal_problems(root, records)
    seen: dict[str, pathlib.Path] = {}
    for record in records:
        if record.id is None:
            continue
        if record.id in seen:
            problems.append(
                f"{record.path.relative_to(root)}: id {record.id} is also used by "
                f"{seen[record.id].relative_to(root)}. Run `scripts/change-records.py next-id` "
                "and renumber the newer record"
            )
        else:
            seen[record.id] = record.path
    return records, problems


def early_removal_problems(root: pathlib.Path, records: list[Record]) -> list[str]:
    """Return a problem for each unreleased record whose `remove-in` is the next minor release or earlier.

    Such a record ships in that release at the earliest, so `release` would
    find its removal due in the same release that adds it. The last release
    is the newest `changes/<version>/` folder, not `cli/Cargo.toml`, because a
    release pull request raises the Cargo version before it moves the records.
    """
    shipped = {
        r.version for r in records if r.version and VERSION_RE.fullmatch(r.version)
    }
    if not shipped:
        return []
    current = max(shipped, key=lambda v: tuple(int(n) for n in v.split(".")))
    major, minor = minor_of(current)
    next_minor = f"{major}.{minor + 1}"
    return [
        f'{r.path.relative_to(root)}: `remove-in = "{r.remove_in}"` must be later than '
        f"{next_minor}, the next minor release after {current}, the last release in changes/. "
        "A refusal stays for at least one minor release after the one that adds it"
        for r in records
        if r.version is None
        and r.remove_in
        and not r.removed
        and REMOVE_IN_RE.match(r.remove_in)
        and minor_of(r.remove_in) <= (major, minor + 1)
    ]


def load_valid(root: pathlib.Path) -> list[Record]:
    """Read every record, and raise RecordError when any breaks the format."""
    records, problems = load(root)
    if problems:
        raise RecordError("\n".join(problems))
    return records


def unreleased(records: list[Record]) -> list[Record]:
    return sorted((r for r in records if r.version is None), key=lambda r: r.name)


def released(records: list[Record], version: str) -> list[Record]:
    return sorted((r for r in records if r.version == version), key=lambda r: r.name)


def select(records: list[Record], version: str | None) -> list[Record]:
    """Return the records released in `version` when that folder has any, else the unreleased ones."""
    if version is not None:
        chosen = released(records, version)
        if chosen:
            return chosen
    return unreleased(records)


def minor_of(version: str) -> tuple[int, int]:
    """Return the (major, minor) of a version such as 0.13, 0.13.0, or 0.13.0-rc.1."""
    match = re.match(r"([0-9]+)\.([0-9]+)(\.|-|$)", version)
    if not match:
        raise RecordError(
            f"`{version}` is not a version. Give it as X.Y or X.Y.Z, such as 0.13"
        )
    return int(match.group(1)), int(match.group(2))


def unsorted(record: Record, version: str) -> bool:
    """Return whether a released `error` record still needs `permanent` or `remove-in` by `version`.

    The record needs one once `version` is a later minor release than the one
    that shipped it. A refusal of an old form stays for at least one minor
    release, so by then the record must say whether its check lasts or when
    it goes.
    """
    return (
        record.kind == "error"
        and record.version is not None
        and not record.permanent
        and record.remove_in is None
        and minor_of(version) > minor_of(record.version)
    )


def due(records: list[Record], version: str) -> list[Record]:
    """Return the records due by `version`.

    These are the records whose `remove-in` is `version`'s minor release or
    earlier and not yet `removed`, and the released `error` records that
    `unsorted` finds. The unsorted records come first.
    """
    at = minor_of(version)
    removals = sorted(
        (
            r
            for r in records
            if r.remove_in and not r.removed and minor_of(r.remove_in) <= at
        ),
        key=lambda r: (minor_of(r.remove_in), str(r.path)),
    )
    return (
        sorted((r for r in records if unsorted(r, version)), key=lambda r: str(r.path))
        + removals
    )


def due_line(root: pathlib.Path, record: Record) -> str:
    when = (
        f"remove in {record.remove_in}"
        if record.remove_in
        else "set `permanent = true` or `remove-in`"
    )
    return (
        f"{record.id or '-'}  {record.path.relative_to(root)}  "
        f"({when})  {record.first_sentence()}"
    )


def due_problems(root: pathlib.Path, records: list[Record], version: str) -> list[str]:
    """Return one problem for each record that `due` lists for `version`."""
    return [
        f"{due_line(root, r)}\n  Due for removal by {version}. Remove its refusal or "
        "compatibility code and set `removed = true`, or move `remove-in` to a later "
        "release and give the reason in the pull request"
        if r.remove_in
        else f"{due_line(root, r)}\n  Released in {r.version}, and it does not say "
        "whether its check lasts. Set `permanent = true` if the check stays, or "
        "`remove-in` to the minor release that removes the refusal"
        for r in due(records, version)
    ]


def next_id(records: list[Record]) -> str:
    """Return an id no record uses, picked at random.

    Branches worked on at the same time each pick an id before either
    merges. Counting up would give them the same one.
    """
    used = {r.id for r in records if r.id}
    free = [f"K{n:04d}" for n in range(1, 10000) if f"K{n:04d}" not in used]
    return random.choice(free)


def bump(records: list[Record]) -> str:
    """Return `minor`, `patch`, or `none` for the unreleased records."""
    pending = unreleased(records)
    if not pending:
        return "none"
    if any(r.breaks_stable for r in pending):
        return "minor"
    return "patch"


def changelog(
    records: list[Record], version: str | None = None, date: str | None = None
) -> str:
    """Return the CHANGELOG section for `records`, with a `## ` heading when given a version and date."""
    out: list[str] = []
    if version is not None and date is not None:
        out += [f"## {version} - {date}", ""]
    # A breaking record here leaves its Breaking heading, so its bullet says
    # it breaks for a reader who scans only those headings.
    first = [
        r.bullet().replace("- ", "- Breaking: ", 1)
        if r.kind in BREAKING_KINDS
        else r.bullet()
        for r in records
        if r.older_cannot_read
    ]
    if first:
        out += [f"### {BEFORE_UPGRADE_HEADING}", "", *first, ""]
    records = [r for r in records if not r.older_cannot_read]
    for kind, heading, breaking in KINDS:
        bullets = [
            r.bullet()
            for r in records
            if r.kind == kind and not (breaking and r.experimental)
        ]
        if bullets:
            out += [f"### {heading}", "", *bullets, ""]
        if kind == "silent":
            # After the breaking headings, in the order error then silent.
            bullets = [
                r.bullet()
                for k in ("error", "silent")
                for r in records
                if r.kind == k and r.experimental
            ]
            if bullets:
                out += [f"### {EXPERIMENTAL_HEADING}", "", *bullets, ""]
    return "\n".join(out)


def to_json(records: list[Record], version: str) -> dict:
    return {
        "schema": SCHEMA,
        "version": version,
        "records": [r.to_json() for r in records],
    }


def release(root: pathlib.Path, version: str, date: str | None = None) -> list[Record]:
    """Move the unreleased records into `changes/<version>/` and add their section to CHANGELOG.md."""
    if not VERSION_RE.fullmatch(version):
        raise RecordError(
            f"`{version}` is not a release version. Give it as X.Y.Z, such as 0.10.0. "
            "A prerelease moves no records"
        )
    records = load_valid(root)
    overdue = due_problems(root, records, version)
    if overdue:
        raise RecordError("\n".join(overdue))
    pending = unreleased(records)
    if not pending:
        raise RecordError(
            "there are no unreleased records under changes/, so there is nothing to release"
        )
    target = root / CHANGES_DIR / version
    if target.exists():
        raise RecordError(f"{target.relative_to(root)} already exists")
    date = date or datetime.date.today().isoformat()

    changelog_path = root / "CHANGELOG.md"
    lines = changelog_path.read_text().splitlines(keepends=True)
    at = next((i for i, line in enumerate(lines) if line.startswith("## ")), len(lines))
    section = changelog(pending, version, date)
    lines[at:at] = [section + "\n"]

    target.mkdir()
    for record in pending:
        record.path.rename(target / record.path.name)
        record.path = target / record.path.name
        record.version = version
    changelog_path.write_text("".join(lines))
    return pending


RECORD_EXAMPLE = """\
    +++
    kind = "fixed"            # error, silent, note, security, added, changed, or fixed
    packages = ["caddy"]      # the packages it touches, if any
    +++
    `caddy` now starts when ...
"""


def git(root: pathlib.Path, *args: str) -> str:
    return subprocess.run(
        ["git", *args], cwd=root, check=True, capture_output=True, text=True
    ).stdout


def pr_problems(
    root: pathlib.Path, base: str, head: str, record_required: bool = True
) -> list[str]:
    """Return what a pull request from `base` to `head` is missing for the change-record rules."""
    status = git(root, "diff", "--name-status", "--no-renames", f"{base}...{head}")
    changes = [line.split("\t", 1) for line in status.splitlines() if line]
    paths = [path for _, path in changes]

    unreleased_re = re.compile(rf"^{CHANGES_DIR}/(?!{re.escape(README)}$)[^/]+\.md$")
    released_re = re.compile(rf"^{CHANGES_DIR}/\d+\.\d+\.\d+/[^/]+\.md$")
    adds_record = any(s[0] in "AM" and unreleased_re.match(p) for s, p in changes)
    touches_code = any(p.startswith(("cli/", "kix/")) for p in paths)

    # A version folder that exists at the base is a release that shipped.
    # Its records also went out as kix-<version>-changes.json, so they stay
    # as they are. A folder new in this pull request is the release itself.
    merge_base = git(root, "merge-base", base, head).strip()
    # Only the removal fields of a shipped record may change, because the JSON
    # asset leaves them out.
    shipped: set[str] = set()
    new_folders: set[str] = set()
    for status, path in changes:
        if released_re.match(path):
            folder = path.rsplit("/", 1)[0]
            if not git(root, "ls-tree", merge_base, f"{folder}/").strip():
                new_folders.add(folder)
            elif not (
                status[0] == "M"
                and removal_only(show(root, merge_base, path), show(root, head, path))
            ):
                shipped.add(folder)
    is_release = bool(new_folders)

    problems: list[str] = []
    for folder in sorted(shipped):
        problems.append(
            f"This pull request changes records in {folder}/, a release that has shipped.\n"
            "Released records do not change, except for `remove-in`, `removed`, and `permanent`.\n"
            "Put a new record directly in changes/."
        )
    if record_required and touches_code and not adds_record and not is_release:
        problems.append(
            "This pull request changes cli/ or kix/ and adds no change record.\n"
            "Add a file changes/<name>.md, usually named after the branch, such as:\n\n"
            f"{RECORD_EXAMPLE}\n"
            "changes/README.md lists the kinds and fields. If nothing a Kix user sees changes,\n"
            "label the pull request no-changelog instead."
        )

    if not is_release and "CHANGELOG.md" in paths:
        before = release_lines(show(root, merge_base, "CHANGELOG.md"))
        after = release_lines(show(root, head, "CHANGELOG.md"))
        if after - before:
            problems.append(
                "This pull request adds lines to the release sections of CHANGELOG.md.\n"
                "Kix writes those sections from the change records when it is released.\n"
                "Put the entry in a change record, changes/<name>.md, instead\n"
                "(changes/README.md has the format)."
            )
    return problems


def removal_only(before: str, after: str) -> bool:
    """Return whether two texts of a record differ only in the fields of REMOVAL_FIELDS."""
    try:
        old_header, old_body = split_header(before)
        new_header, new_body = split_header(after)
        old = tomllib.loads(old_header)
        new = tomllib.loads(new_header)
    except (RecordError, tomllib.TOMLDecodeError):
        return False
    for key in REMOVAL_FIELDS:
        old.pop(key, None)
        new.pop(key, None)
    return old == new and old_body == new_body


def show(root: pathlib.Path, rev: str, path: str) -> str:
    """Return a file's text at `rev`, or an empty string when it does not exist there."""
    result = subprocess.run(
        ["git", "show", f"{rev}:{path}"], cwd=root, capture_output=True, text=True
    )
    return result.stdout if result.returncode == 0 else ""


def release_lines(text: str) -> collections.Counter[str]:
    """Count the non-blank lines from the first `## ` heading on. The intro above it is free text."""
    lines = text.splitlines()
    at = next((i for i, line in enumerate(lines) if line.startswith("## ")), len(lines))
    return collections.Counter(line for line in lines[at:] if line.strip())
