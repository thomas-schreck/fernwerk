#!/usr/bin/env python3
"""SPDX 2.3 SBOM of a Fernwerk release (JSON).

The third-party code is the Swift packages pinned in Package.resolved. A
package without an entry in PACKAGES stops the script, so a new dependency
cannot slip into a release without its license. The system frameworks
(AppKit, FileProvider, Foundation, SQLite) and /usr/bin/ssh, which Fernwerk
runs but does not ship, are part of macOS and not listed. SOURCE_DATE_EPOCH sets the creation time (the release workflow
passes the tag commit's time), so the same commit gives the same SBOM.

    scripts/sbom.py VERSION -o dist/Fernwerk-VERSION.spdx.json
"""
import argparse
import datetime
import hashlib
import json
import os
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


# License and supplier of each Swift package in Package.resolved.
PACKAGES = {
    "sparkle": {
        "name": "Sparkle",
        "supplier": "Organization: sparkle-project",
        "license": "MIT AND BSD-2-Clause AND Zlib",
        "copyright": "Copyright (c) 2006-2013 Andy Matuschak and others (see THIRD_PARTY_NOTICES.md)",
        "comment": "Sparkle.framework with its XPC services, embedded in the app for updates; includes "
        "bsdiff (BSD-2-Clause), sais-lite (MIT) and Ed25519 (Zlib).",
    },
    "swift-argument-parser": {
        "name": "swift-argument-parser",
        "supplier": "Organization: Apple Inc.",
        "license": "Apache-2.0 WITH Swift-exception",
        "copyright": "Copyright (c) 2020 Apple Inc. and the Swift project authors",
        "comment": "Linked into the command line tool (Contents/Helpers/fernwerk).",
    },
}


def resolved_packages():
    pins = json.loads((ROOT / "Package.resolved").read_text())["pins"]
    out = []
    for pin in sorted(pins, key=lambda p: p["identity"]):
        meta = PACKAGES.get(pin["identity"])
        if meta is None:
            sys.exit(f"error: no license entry for Swift package {pin['identity']} in scripts/sbom.py")
        url = pin["location"].removesuffix(".git")
        owner_repo = url.split("github.com/", 1)[1]
        version = pin["state"].get("version") or pin["state"]["revision"]
        out.append(
            {
                "SPDXID": f"SPDXRef-{pin['identity']}",
                "name": meta["name"],
                "versionInfo": version,
                "supplier": meta["supplier"],
                "downloadLocation": f"git+{url}@{pin['state']['revision']}",
                "licenseConcluded": meta["license"],
                "licenseDeclared": meta["license"],
                "copyrightText": meta["copyright"],
                "filesAnalyzed": False,
                **({"comment": meta["comment"]} if "comment" in meta else {}),
                "primaryPackagePurpose": "LIBRARY",
                "externalRefs": [
                    {
                        "referenceCategory": "PACKAGE-MANAGER",
                        "referenceType": "purl",
                        "referenceLocator": f"pkg:swift/github.com/{owner_repo}@{version}",
                    }
                ],
            }
        )
    return out


def build(version):
    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", "0")) or int(datetime.datetime.now().timestamp())
    created = datetime.datetime.fromtimestamp(epoch, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    packages = resolved_packages()
    pins = ",".join(p["downloadLocation"] for p in packages)
    namespace_seed = f"fernwerk-{version}-{pins}"
    return {
        "spdxVersion": "SPDX-2.3",
        "dataLicense": "CC0-1.0",
        "SPDXID": "SPDXRef-DOCUMENT",
        "name": f"Fernwerk-{version}",
        "documentNamespace": "https://github.com/thomas-schreck/fernwerk/sbom/"
        + hashlib.sha256(namespace_seed.encode()).hexdigest(),
        "creationInfo": {"created": created, "creators": ["Tool: Fernwerk scripts/sbom.py"]},
        "packages": [
            {
                "SPDXID": "SPDXRef-fernwerk",
                "name": "Fernwerk",
                "versionInfo": version,
                "supplier": "Person: Thomas Schreck",
                "downloadLocation": "https://github.com/thomas-schreck/fernwerk",
                "licenseConcluded": "MIT",
                "licenseDeclared": "MIT",
                "copyrightText": "Copyright (c) 2026 Thomas Schreck",
                "filesAnalyzed": False,
                "primaryPackagePurpose": "APPLICATION",
                "externalRefs": [
                    {
                        "referenceCategory": "PACKAGE-MANAGER",
                        "referenceType": "purl",
                        "referenceLocator": f"pkg:github/thomas-schreck/fernwerk@v{version}",
                    }
                ],
            },
            *packages,
        ],
        "relationships": [
            {"spdxElementId": "SPDXRef-DOCUMENT", "relationshipType": "DESCRIBES", "relatedSpdxElement": "SPDXRef-fernwerk"},
            *(
                {"spdxElementId": "SPDXRef-fernwerk", "relationshipType": "CONTAINS", "relatedSpdxElement": p["SPDXID"]}
                for p in packages
            ),
        ],
    }


def validate(doc):
    ids = {p["SPDXID"] for p in doc["packages"]} | {doc["SPDXID"]}
    for rel in doc["relationships"]:
        assert rel["spdxElementId"] in ids and rel["relatedSpdxElement"] in ids, rel
    for p in doc["packages"]:
        for key in ("name", "versionInfo", "downloadLocation", "licenseConcluded"):
            assert p.get(key), f"{p['SPDXID']}: {key} missing"


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("version")
    parser.add_argument("-o", "--output", required=True)
    args = parser.parse_args()
    doc = build(args.version)
    validate(doc)
    pathlib.Path(args.output).write_text(json.dumps(doc, indent=2) + "\n")
    print(f"→ {args.output}", file=sys.stderr)


if __name__ == "__main__":
    main()
