#!/usr/bin/env python3
"""Records what fbt makes of the manifests in test/manifests.

This package reads application.fam with an interpreter of its own, and
test/app_manifest_test.dart holds it to these answers. They come from the
loader of a firmware checkout, and the defines from SCons, so run it with a
Python that has SCons. The checkout's toolchain brings one; on Windows:

    <firmware>/toolchain/current/python/python tool/record_manifests.py <firmware>

A manifest fbt refuses is recorded as its reason.
"""

import json
import sys
from pathlib import Path

MANIFESTS = Path(__file__).resolve().parent.parent / "test" / "manifests"

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(sys.argv[1]) / "scripts"))

from fbt.appmanifest import AppManager, FlipperManifestException  # noqa: E402
from SCons.Defaults import processDefines  # noqa: E402
from SCons.Environment import Environment  # noqa: E402
from SCons.Errors import UserError  # noqa: E402
from SCons.Node.FS import get_default_fs  # noqa: E402


class Refused(Exception):
    pass


def defines(value):
    """What the compiler gets, added to an environment the way fbt adds it."""
    env = Environment(tools=[], CPPDEFINES=["FAP_VERSION"])
    try:
        env.AppendUnique(CPPDEFINES=value)
        return processDefines(env["CPPDEFINES"])[1:]
    # The ValueError is SCons unpacking an empty pair.
    except (UserError, ValueError) as e:
        raise Refused(e) from e


def library(lib):
    return {
        "name": lib.name,
        "fap_include_paths": lib.fap_include_paths,
        "sources": lib.sources,
        "cflags": lib.cflags,
        "cdefines": defines(lib.cdefines),
        "cincludes": lib.cincludes,
    }


def application(app):
    return {
        "appid": app.appid,
        "apptype": app.apptype.value,
        "name": app.name,
        "entry_point": app.entry_point,
        "stack_size": app.stack_size,
        "sources": app.sources,
        "fap_version": app.fap_version,
        "fap_icon": app.fap_icon,
        "fap_libs": app.fap_libs,
        "fap_category": app.fap_category,
        "fap_author": app.fap_author,
        "fap_description": app.fap_description,
        "fap_weburl": app.fap_weburl,
        "cdefines": defines([*app.cdefines]),
        "fap_icon_assets": app.fap_icon_assets,
        "fap_icon_assets_symbol": app.fap_icon_assets_symbol,
        "fap_private_libs": [library(lib) for lib in app.fap_private_libs],
        "fap_file_assets": app.fap_file_assets,
        "targets": app.targets,
        "requires": app.requires,
        "fal_embedded": app.fal_embedded,
    }


def load(manifest):
    manager = AppManager()
    try:
        manager.load_manifest(str(manifest), get_default_fs().Dir(str(manifest.parent)))
    except FlipperManifestException as e:
        # The loader wraps everything a manifest raises, a fault of this script
        # included. These two are what its own checks raise there.
        cause = e.__context__
        if cause and not isinstance(cause, (FlipperManifestException, ValueError)):
            raise
        # Without its preamble, which names the path on this computer.
        return {"refused": str(e).split("' : ", 1)[-1]}
    try:
        return [application(app) for app in manager.known_apps.values()]
    except Refused as e:
        return {"refused": str(e)}


recorded = {
    manifest.parent.name: load(manifest)
    for manifest in sorted(MANIFESTS.glob("*/application.fam"))
}
with open(MANIFESTS / "expected.json", "w", encoding="utf-8", newline="\n") as out:
    json.dump(recorded, out, indent=2)
    out.write("\n")
