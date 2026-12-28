#!/usr/bin/env python3
"""Static validator for locked podman-rspamd OCI archives.

Reads a tar archive without extracting it and verifies, against the image lock
(images/unbound/image.lock or images/rspamd/image.lock):
  - OCI image layout and a single-image index;
  - index annotation org.opencontainers.image.ref.name == locked tag;
  - manifest blob SHA-256 == locked manifest digest (byte-identical manifest);
  - config blob SHA-256 == locked Image ID;
  - architecture/OS, Created timestamp, labels and base-image annotations;
  - every layer blob exists with the declared digest/size, uses the
    UNCOMPRESSED OCI layer media type (application/vnd.oci.image.layer.v1.tar)
    and its digest equals the config rootfs diff_id. Compressed (+gzip)
    layers mean Podman rewrote the manifest and the digest pin was lost.

No network, no Podman call, no secret. Exit 0 only when every check passes.
Usage: scripts/oci-archive-check.py --archive FILE --lock images/<image>/image.lock
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import tarfile

OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
OCI_CONFIG = "application/vnd.oci.image.config.v1+json"
OCI_LAYER_UNCOMPRESSED = "application/vnd.oci.image.layer.v1.tar"
REF_ANNOTATION = "org.opencontainers.image.ref.name"

UNBOUND_REQUIRED = (
    "UNBOUND_IMAGE_TAG",
    "UNBOUND_IMAGE_DIGEST",
    "UNBOUND_IMAGE_ID",
    "UNBOUND_RECIPE_SHA256",
    "UNBOUND_CONF_SHA256",
    "UNBOUND_CONTAINERFILE_SHA256",
    "UNBOUND_BASE_IMAGE",
    "UNBOUND_PACKAGE_UNBOUND",
    "UNBOUND_PACKAGE_DNS_ROOT_DATA",
    "UNBOUND_BUILD_TIMESTAMP",
    "UNBOUND_BUILD_TIME_UTC",
    "UNBOUND_BUILDAH_VERSION",
    "UNBOUND_IMAGE_SIZE_BYTES",
)

RSPAMD_REQUIRED = (
    "PODMAN_RSPAMD_IMAGE_TAG",
    "PODMAN_RSPAMD_IMAGE_DIGEST",
    "PODMAN_RSPAMD_IMAGE_ID",
    "PODMAN_RSPAMD_IMAGE_SIZE_BYTES",
    "PODMAN_RSPAMD_IMAGE_CREATED_UTC",
    "PODMAN_RSPAMD_IMAGE_VERSION",
    "PODMAN_RSPAMD_APP_VERSION",
    "PODMAN_RSPAMD_REVISION",
    "PODMAN_RSPAMD_BASE_IMAGE",
    "PODMAN_RSPAMD_BASE_ANNOTATION_NAME",
    "PODMAN_RSPAMD_BASE_ANNOTATION_DIGEST",
    "PODMAN_RSPAMD_RECIPE_SHA256",
    "PODMAN_RSPAMD_CONTAINERFILE_SHA256",
    "PODMAN_RSPAMD_BUILDAH_VERSION",
    "PODMAN_RSPAMD_BUILD_TIMESTAMP",
    "PODMAN_RSPAMD_ROOTFS_DIFF_IDS_SHA256",
    "PODMAN_RSPAMD_TITLE",
    "PODMAN_RSPAMD_DESCRIPTION",
    "PODMAN_RSPAMD_SOURCE_URL",
    "PODMAN_RSPAMD_DOCS_URL",
    "PODMAN_RSPAMD_VENDOR",
    "PODMAN_RSPAMD_LICENSES",
)


class CheckError(Exception):
    pass


def parse_lock(path: str) -> dict:
    values = {}
    with open(path, "r", encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if "=" not in line:
                raise CheckError(f"malformed lock line: {line!r}")
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip()
    if "UNBOUND_IMAGE_DIGEST" in values:
        kind, required = "unbound", UNBOUND_REQUIRED
    elif "PODMAN_RSPAMD_IMAGE_DIGEST" in values:
        kind, required = "rspamd", RSPAMD_REQUIRED
    else:
        raise CheckError("unrecognised lock: neither Unbound nor podman-rspamd keys found")
    missing = [k for k in required if not values.get(k)]
    if missing:
        raise CheckError(f"lock missing keys: {', '.join(missing)}")
    return {"kind": kind, **values}


def sha256_file(path: str) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with open(path, "rb") as fh:
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
            size += len(chunk)
    return digest.hexdigest(), size


def blob_name(digest: str) -> str:
    if not digest.startswith("sha256:") or len(digest) != 71:
        raise CheckError(f"unsupported or malformed digest: {digest!r}")
    return "blobs/sha256/" + digest.split(":", 1)[1]


class Archive:
    def __init__(self, tf: tarfile.TarFile):
        self.tf = tf
        self.members = {m.name: m for m in tf.getmembers()}

    def read(self, name: str) -> bytes:
        member = self.members.get(name)
        if member is None or not member.isfile():
            raise CheckError(f"archive member missing or not a regular file: {name}")
        handle = self.tf.extractfile(member)
        if handle is None:
            raise CheckError(f"cannot read archive member: {name}")
        with handle:
            return handle.read()

    def hash_blob(self, name: str) -> tuple[str, int]:
        member = self.members.get(name)
        if member is None or not member.isfile():
            raise CheckError(f"missing blob: {name}")
        handle = self.tf.extractfile(member)
        if handle is None:
            raise CheckError(f"cannot read blob: {name}")
        digest = hashlib.sha256()
        size = 0
        with handle:
            while True:
                chunk = handle.read(1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
                size += len(chunk)
        return digest.hexdigest(), size


def expectations(lock: dict) -> dict:
    if lock["kind"] == "unbound":
        base_ref = lock["UNBOUND_BASE_IMAGE"]
        if "@" not in base_ref:
            raise CheckError(f"UNBOUND_BASE_IMAGE has no digest: {base_ref}")
        base_name, base_digest = base_ref.rsplit("@", 1)
        return {
            "tag": lock["UNBOUND_IMAGE_TAG"],
            "digest": lock["UNBOUND_IMAGE_DIGEST"],
            "image_id": lock["UNBOUND_IMAGE_ID"],
            "created": lock["UNBOUND_BUILD_TIME_UTC"],
            "base_name": base_name,
            "base_digest": base_digest,
            "diff_ids_sha256": None,
            "labels": {
                "io.rspamd-lab.recipe-sha256": lock["UNBOUND_RECIPE_SHA256"],
                "io.rspamd-lab.unbound-conf-sha256": lock["UNBOUND_CONF_SHA256"],
                "io.rspamd-lab.revision": "R02",
                "org.opencontainers.image.revision": "R02",
                "org.opencontainers.image.version": lock["UNBOUND_PACKAGE_UNBOUND"],
                "org.opencontainers.image.title": "rspamd-lab-unbound",
                "org.opencontainers.image.licenses": "BSD-3-Clause AND Debian",
                "io.buildah.version": lock["UNBOUND_BUILDAH_VERSION"],
            },
        }
    app_version = lock["PODMAN_RSPAMD_APP_VERSION"]
    return {
        "tag": lock["PODMAN_RSPAMD_IMAGE_TAG"],
        "digest": lock["PODMAN_RSPAMD_IMAGE_DIGEST"],
        "image_id": lock["PODMAN_RSPAMD_IMAGE_ID"],
        "created": lock["PODMAN_RSPAMD_IMAGE_CREATED_UTC"],
        "base_name": lock["PODMAN_RSPAMD_BASE_ANNOTATION_NAME"],
        "base_digest": lock["PODMAN_RSPAMD_BASE_ANNOTATION_DIGEST"],
        "diff_ids_sha256": lock["PODMAN_RSPAMD_ROOTFS_DIFF_IDS_SHA256"],
        "labels": {
            "org.opencontainers.image.title": lock["PODMAN_RSPAMD_TITLE"],
            "org.opencontainers.image.description": lock["PODMAN_RSPAMD_DESCRIPTION"],
            "org.opencontainers.image.version": lock["PODMAN_RSPAMD_IMAGE_VERSION"],
            "org.opencontainers.image.revision": lock["PODMAN_RSPAMD_REVISION"],
            "org.opencontainers.image.created": lock["PODMAN_RSPAMD_IMAGE_CREATED_UTC"],
            "org.opencontainers.image.source": lock["PODMAN_RSPAMD_SOURCE_URL"],
            "org.opencontainers.image.documentation": lock["PODMAN_RSPAMD_DOCS_URL"],
            "org.opencontainers.image.vendor": lock["PODMAN_RSPAMD_VENDOR"],
            "org.opencontainers.image.licenses": lock["PODMAN_RSPAMD_LICENSES"],
            "io.github.thiagopedro.podman-rspamd.revision": lock["PODMAN_RSPAMD_REVISION"],
            "io.github.thiagopedro.podman-rspamd.base-image": lock["PODMAN_RSPAMD_BASE_IMAGE"],
            "io.github.thiagopedro.podman-rspamd.recipe-sha256": lock["PODMAN_RSPAMD_RECIPE_SHA256"],
            "io.buildah.version": lock["PODMAN_RSPAMD_BUILDAH_VERSION"],
            "com.rspamd.pkg-tag": f"pkg-{app_version}-0-amd64",
        },
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--archive", required=True, help="OCI archive tar file")
    parser.add_argument("--lock", required=True, help="images/<image>/image.lock")
    args = parser.parse_args()

    passed = 0

    def ok(message: str) -> None:
        nonlocal passed
        passed += 1
        print(f"OK   {message}")

    try:
        lock = parse_lock(args.lock)
        exp = expectations(lock)
        if not os.path.isfile(args.archive):
            raise CheckError(f"archive not found: {args.archive}")
        archive_sha, archive_size = sha256_file(args.archive)
        print(f"kind={lock['kind']}")
        print(f"archive={args.archive}")
        print(f"archive_sha256={archive_sha}")
        print(f"archive_size_bytes={archive_size}")

        expected_digest = exp["digest"]
        expected_hex = expected_digest.split(":", 1)[1]
        expected_id = exp["image_id"]
        expected_id_hex = expected_id.split(":", 1)[1]

        with tarfile.open(args.archive, "r:") as tf:
            arc = Archive(tf)

            layout = json.loads(arc.read("oci-layout"))
            if layout.get("imageLayoutVersion") != "1.0.0":
                raise CheckError(f"unexpected oci-layout: {layout}")
            ok("oci-layout imageLayoutVersion=1.0.0")

            index = json.loads(arc.read("index.json"))
            manifests = index.get("manifests") or []
            if len(manifests) != 1:
                raise CheckError(f"expected exactly 1 manifest in index.json, got {len(manifests)}")
            desc = manifests[0]
            if desc.get("mediaType") != OCI_MANIFEST:
                raise CheckError(f"index manifest mediaType {desc.get('mediaType')!r} != {OCI_MANIFEST}")
            ref = (desc.get("annotations") or {}).get(REF_ANNOTATION)
            if ref != exp["tag"]:
                raise CheckError(f"index ref annotation {ref!r} != locked tag {exp['tag']!r}")
            ok(f"index ref annotation={ref}")

            if desc.get("digest") != expected_digest:
                raise CheckError(f"index manifest digest {desc.get('digest')!r} != locked {expected_digest}")
            manifest_bytes = arc.read(blob_name(expected_digest))
            manifest_hex = hashlib.sha256(manifest_bytes).hexdigest()
            if manifest_hex != expected_hex:
                raise CheckError(f"manifest blob SHA-256 {manifest_hex} != locked {expected_hex}")
            if desc.get("size") != len(manifest_bytes):
                raise CheckError(f"index manifest size {desc.get('size')} != actual {len(manifest_bytes)}")
            ok(f"manifest digest={expected_digest} (byte-identical, {len(manifest_bytes)} bytes)")

            manifest = json.loads(manifest_bytes)
            if manifest.get("schemaVersion") != 2 or manifest.get("mediaType") != OCI_MANIFEST:
                raise CheckError("manifest schemaVersion/mediaType unexpected")

            cfg_desc = manifest.get("config") or {}
            if cfg_desc.get("mediaType") != OCI_CONFIG or cfg_desc.get("digest") != expected_id:
                raise CheckError(f"config descriptor {cfg_desc!r} does not match locked config/Image ID {expected_id}")
            config_bytes = arc.read(blob_name(expected_id))
            cfg_hex = hashlib.sha256(config_bytes).hexdigest()
            if cfg_hex != expected_id_hex:
                raise CheckError(f"config blob SHA-256 {cfg_hex} != locked Image ID {expected_id_hex}")
            if cfg_desc.get("size") != len(config_bytes):
                raise CheckError(f"config descriptor size {cfg_desc.get('size')} != actual {len(config_bytes)}")
            ok(f"config digest={expected_id} (Image ID, {len(config_bytes)} bytes)")

            config = json.loads(config_bytes)
            if config.get("architecture") != "amd64" or config.get("os") != "linux":
                raise CheckError(
                    f"config architecture/os {config.get('architecture')}/{config.get('os')} != amd64/linux"
                )
            ok("config architecture=amd64 os=linux")

            if config.get("created") != exp["created"]:
                raise CheckError(f"config created {config.get('created')!r} != locked {exp['created']!r}")
            ok(f"config created={config.get('created')}")

            labels = ((config.get("config") or {}).get("Labels") or {})
            for key, expected in exp["labels"].items():
                actual = labels.get(key)
                if actual != expected:
                    raise CheckError(f"label {key}={actual!r} != expected {expected!r}")
                ok(f"label {key}={actual}")

            annotations = manifest.get("annotations") or {}
            if annotations.get("org.opencontainers.image.base.digest") != exp["base_digest"]:
                raise CheckError(
                    "manifest annotation org.opencontainers.image.base.digest "
                    f"{annotations.get('org.opencontainers.image.base.digest')!r} != {exp['base_digest']!r}"
                )
            if annotations.get("org.opencontainers.image.base.name") != exp["base_name"]:
                raise CheckError(
                    "manifest annotation org.opencontainers.image.base.name "
                    f"{annotations.get('org.opencontainers.image.base.name')!r} != {exp['base_name']!r}"
                )
            ok(f"base image annotation={exp['base_name']}@{exp['base_digest'][:19]}...")

            layers = manifest.get("layers") or []
            if not layers:
                raise CheckError("manifest has no layers")
            rootfs = config.get("rootfs") or {}
            diff_ids = rootfs.get("diff_ids") or []
            if rootfs.get("type") != "layers" or len(diff_ids) != len(layers):
                raise CheckError("config rootfs type/diff_ids do not match manifest layers")
            if exp["diff_ids_sha256"] is not None:
                diff_sha = hashlib.sha256("\n".join(diff_ids).encode()).hexdigest()
                if diff_sha != exp["diff_ids_sha256"]:
                    raise CheckError(f"rootfs diff_ids SHA-256 {diff_sha} != locked {exp['diff_ids_sha256']}")
                ok(f"rootfs diff_ids sha256={diff_sha} (layers identical to locked base)")
            for i, layer in enumerate(layers):
                media_type = layer.get("mediaType")
                digest = layer.get("digest", "")
                size = layer.get("size")
                if media_type != OCI_LAYER_UNCOMPRESSED:
                    raise CheckError(
                        f"layer[{i}] mediaType {media_type!r} != {OCI_LAYER_UNCOMPRESSED!r}; "
                        "compressed layers mean the manifest was rewritten and the digest pin was lost"
                    )
                hex_digest, actual_size = arc.hash_blob(blob_name(digest))
                if "sha256:" + hex_digest != digest or actual_size != size:
                    raise CheckError(
                        f"layer[{i}] blob {digest} mismatch (actual sha256:{hex_digest}, size {actual_size} vs {size})"
                    )
                if diff_ids[i] != digest:
                    raise CheckError(f"layer[{i}] diff_id {diff_ids[i]} != manifest digest {digest}")
                ok(f"layer[{i}] uncompressed tar digest={digest} size={size} (blob verified, diff_id match)")

        print(f"RESULT=PASS checks={passed} archive_sha256={archive_sha}")
        return 0
    except (CheckError, OSError, ValueError, KeyError, json.JSONDecodeError, tarfile.TarError) as exc:
        print(f"FAIL {exc}", file=sys.stderr)
        print("RESULT=FAIL")
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
