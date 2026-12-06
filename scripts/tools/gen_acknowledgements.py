"""Builds the Acknowledgements text from license files (see scripts/gen-acknowledgements.sh)."""
import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
out = root / sys.argv[2]
checkout_dirs = [root / "build/DerivedData/SourcePackages/checkouts", root / "Packages/EditorCore/.build/checkouts"]


def checkout(name):
    for d in checkout_dirs:
        if (d / name).is_dir():
            return d / name
    sys.exit(f"missing SwiftPM checkout '{name}': run scripts/build.sh first")


def resolved_versions():
    versions = {}
    files = [root / "Packages/EditorCore/Package.resolved",
             root / "CleanerEdit.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"]
    for f in files:
        if f.exists():
            for pin in json.loads(f.read_text())["pins"]:
                versions[pin["identity"].lower()] = pin["state"].get("version") or pin["state"].get("revision", "")[:12]
    return versions


versions = resolved_versions()
# The app's packages (Sparkle) are pinned in project.yml; its Package.resolved lives in the generated project.
sparkle = re.search(r"Sparkle:\n\s+url: \S+\n\s+exactVersion: \"([^\"]+)\"", (root / "project.yml").read_text())
versions.setdefault("sparkle", sparkle.group(1) if sparkle else "?")
pcre2_tag = re.search(r"tag `pcre2-([\d.]+)`", (root / "Vendor/pcre2/README.md").read_text()).group(1)

# (title, upstream, version, license file)
entries = [
    ("PCRE2", "https://github.com/PCRE2Project/pcre2", pcre2_tag, root / "Vendor/pcre2/LICENCE.md"),
    ("sljit (PCRE2 JIT)", "https://github.com/zherczeg/sljit", "bundled with PCRE2", root / "Vendor/pcre2/deps/sljit/LICENSE"),
    ("tree-sitter", "https://github.com/tree-sitter/tree-sitter", versions.get("tree-sitter", "?"),
     checkout("tree-sitter") / "LICENSE"),
    ("cmark-gfm (swift-cmark)", "https://github.com/swiftlang/swift-cmark", versions.get("swift-cmark", "?"),
     checkout("swift-cmark") / "COPYING"),
    ("Sparkle", "https://github.com/sparkle-project/Sparkle", versions.get("sparkle", "?"), checkout("Sparkle") / "LICENSE"),
]

# Grammars: the table in Vendor/tree-sitter-grammars/README.md names each one's upstream and version.
readme = (root / "Vendor/tree-sitter-grammars/README.md").read_text()
rows = re.findall(r"^\| ([^|]+?) \| ([\w.-]+/[\w.-]+)[^|]*\| ([^|]+?) \|", readme, re.M)
upstream = {repo.split("/")[1]: (lang, repo, ver) for lang, repo, ver in rows if lang != "Language"}
for lic in sorted((root / "Vendor/tree-sitter-grammars/licenses").glob("*.txt")):
    gid = lic.stem
    repo_name = "tree-sitter-" + {"c_sharp": "c-sharp", "markdown_inline": "markdown", "tsx": "typescript",
                                  "cpp": "cpp", "bash": "bash"}.get(gid, gid)
    lang, repo, ver = upstream.get(repo_name, (gid, "", "?"))
    title = f"tree-sitter grammar: {gid}"
    entries.append((title, f"https://github.com/{repo}" if repo else "", ver, lic))

parts = ["CleanerEdit includes the following third-party software. Each component's license follows.\n"]
for title, url, ver, lic in entries:
    if not lic.exists():
        sys.exit(f"missing license file {lic}")
    parts.append("=" * 78 + f"\n{title}\n{url} ({ver})\n" + "=" * 78 + "\n\n" + lic.read_text().strip() + "\n")
out.write_text("\n".join(parts))
print(f"wrote {out.relative_to(root)}: {len(entries)} components")
