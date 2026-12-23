#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Assemble the sources of the statically linked TIFF, zlib and RapidJSON.

The packager (collect-runtime-sources.py) compares this directory with the vcpkg
packages the plug-in was built against, so it has to be assembled again whenever
those versions change. Nothing is downloaded: the upstream archives and port
recipes are the ones vcpkg already fetched for the build, and the versions, port
trees and checksums come from the SBOM vcpkg writes beside each package.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import tarfile

LINKED = {"tiff": "LICENSE.md", "zlib": "LICENSE", "rapidjson": "license.txt"}
BUILD_PORTS = ("vcpkg-cmake", "vcpkg-cmake-config")
TRIPLET = "x64-windows-static"


def digest(path, algorithm="sha256"):
    result = hashlib.new(algorithm)
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def sbom(installed, name, triplets):
    for triplet in triplets:
        path = installed / triplet / "share" / name / "vcpkg.spdx.json"
        if path.is_file():
            return json.loads(path.read_text(encoding="utf-8"))
    raise ValueError("No vcpkg SBOM for " + name + ": build the plug-in first")


def port_record(document, name):
    for package in document["packages"]:
        if package["SPDXID"] == "SPDXRef-port":
            version, _, revision = package["versionInfo"].partition("#")
            return version, int(revision or 0), package["downloadLocation"].rsplit("@", 1)[1]
    raise ValueError("SBOM has no port entry: " + name)


def upstream(document, name):
    resources = [package for package in document["packages"]
                 if package["SPDXID"].startswith("SPDXRef-resource-")]
    if len(resources) != 1:
        raise ValueError("Expected one upstream archive for " + name)
    location = resources[0]["downloadLocation"]
    match = re.fullmatch(r"git\+(https://[^@]+)@(.+)", location)
    if not match:
        raise ValueError("Unrecognised upstream location for " + name + ": " + location)
    repository, reference = match.groups()
    if repository.startswith("https://github.com/"):
        url = repository + "/archive/" + reference + ".tar.gz"
    else:
        project = repository.rsplit("/", 1)[1]
        url = repository + "/-/archive/" + reference + "/" + project + "-" + reference + ".tar.gz"
    checksum = next(item["checksumValue"] for item in resources[0]["checksums"]
                    if item["algorithm"] == "SHA512")
    return url, checksum.lower()


def copy_port(document, candidates, destination):
    recorded = {
        item["fileName"].removeprefix("./"): item["checksums"][0]["checksumValue"].lower()
        for item in document["files"] if item["SPDXID"].startswith("SPDXRef-port-file")
    }
    for source in candidates:
        if all((source / name).is_file() and digest(source / name) == checksum
               for name, checksum in recorded.items()):
            break
    else:
        raise ValueError("The recipe the package was built with is in none of: "
                         + ", ".join(str(path) for path in candidates))
    for name in recorded:
        (destination / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source / name, destination / name)


def find_archive(downloads, checksum, name):
    for directory in downloads:
        for path in sorted(directory.glob("*.tar.*")):
            if digest(path, "sha512") == checksum:
                return path
    raise ValueError("vcpkg has not kept the upstream archive of " + name + " in: "
                     + ", ".join(str(path) for path in downloads))


def collect(installed, downloads, recipes, previous, output, baseline):
    """`downloads` lists directories of fetched archives; `recipes(name, tree)` lists
    directories that may hold a port. Recipes are accepted only when their files match
    the checksums recorded in the SBOM."""
    if output.exists() and any(output.iterdir()):
        raise ValueError("The output directory is not empty: " + str(output))
    (output / "upstream").mkdir(parents=True, exist_ok=True)

    packages = []
    for name, license_name in LINKED.items():
        document = sbom(installed, name, [TRIPLET])
        version, revision, tree = port_record(document, name)
        url, checksum = upstream(document, name)
        archive = find_archive(downloads, checksum, name)
        with tarfile.open(archive) as contents:
            licenses = [member for member in contents.getnames()
                        if member.count("/") == 1 and member.endswith("/" + license_name)]
        if len(licenses) != 1:
            raise ValueError("License text not found in the archive of " + name)
        shutil.copyfile(archive, output / "upstream" / archive.name)
        copy_port(document, recipes(name, tree), output / "ports" / name)
        packages.append({
            "name": name, "version": version, "source_url": url,
            "source_path": "upstream/" + archive.name, "sha512": checksum,
            "port_tree": tree, "port_version": revision, "license_members": licenses,
        })

    # The build helper ports run on the host, so they are installed for its triplet.
    host_triplets = [path.name for path in installed.iterdir() if path.name not in (TRIPLET, "vcpkg")]
    for name in BUILD_PORTS:
        document = sbom(installed, name, host_triplets)
        copy_port(document, recipes(name, port_record(document, name)[2]), output / "ports" / name)

    manifest = {"recorded_baseline": baseline, "packages": packages}
    previous_manifest = json.loads((previous / "sources.json").read_text(encoding="utf-8"))
    installer = previous_manifest.get("installer")
    if installer:
        source = previous / installer["source_path"]
        if digest(source) != installer["source_sha256"]:
            raise ValueError("The NSIS source archive in the previous directory is damaged")
        (output / installer["source_path"]).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, output / installer["source_path"])
        manifest["installer"] = installer
    manifest["files_sha256"] = {
        path.relative_to(output).as_posix(): digest(path)
        for path in sorted(output.rglob("*")) if path.is_file()
    }
    (output / "sources.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def main():
    local = Path(os.environ.get("LOCALAPPDATA", Path.home() / ".cache")) / "vcpkg"
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--installed", type=Path, required=True,
                        help="the vcpkg_installed directory of the plug-in build")
    parser.add_argument("--previous", type=Path, required=True,
                        help="the previous plugin-dependencies directory, for the NSIS source")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--downloads", type=Path, help="where vcpkg keeps fetched archives")
    parser.add_argument("--git-trees", type=Path,
                        help="where vcpkg keeps the port recipes it checked out")
    args = parser.parse_args()
    root = os.environ.get("VCPKG_ROOT") or os.environ.get("VCPKG_INSTALLATION_ROOT")
    downloads = [args.downloads] if args.downloads else [
        Path(path) for path in (os.environ.get("VCPKG_DOWNLOADS"),
                                root and Path(root) / "downloads", local / "downloads") if path]
    git_trees = args.git_trees or local / "registries" / "git-trees"

    def recipes(name, tree):
        return [git_trees / tree] + ([Path(root) / "ports" / name] if root else [])
    manifest_path = Path(__file__).resolve().parents[1] / "vcpkg.json"
    baseline = json.loads(manifest_path.read_text(encoding="utf-8"))["builtin-baseline"]
    manifest = collect(args.installed, downloads, recipes, args.previous, args.output, baseline)
    for package in manifest["packages"]:
        print(package["name"], package["version"], "port", package["port_version"])


if __name__ == "__main__":
    main()
