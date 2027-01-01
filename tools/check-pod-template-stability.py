#!/usr/bin/env python3
"""Fail when a chart release alone would restart pods.

The apps release pushes appVersion straight to main, and Argo CD syncs every
environment that reads the chart, including one pinned to an older image. So
changing appVersion or version in Chart.yaml must leave every pod template as it
was. Each chart is rendered with each of its values-<env>.yaml files, then again
with both fields changed.

Where image.tag is empty it is held fixed in both renders, because a test
environment follows appVersion on purpose. Production never does, so for a chart
deployed there nothing is held and a missing pin fails.

Exit codes: 0 pass, 1 a pod template changed, 2 nothing could be compared.
"""

import argparse
import difflib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

HELD_TAG = "held"
RELEASED = {"version": "999.0.0", "appVersion": "999.0.0"}


class RenderError(Exception):
    pass


def pod_templates(documents):
    """Map "<kind>/<name>" to the pod template of every workload."""
    found = {}
    for document in documents:
        spec = document.get("spec") if isinstance(document, dict) else None
        if not isinstance(spec, dict):
            continue
        # A CronJob keeps its template one level further down.
        template = spec.get("template") or spec.get("jobTemplate", {}).get("spec", {}).get("template")
        if isinstance(template, dict) and "containers" in template.get("spec", {}):
            found[f"{document.get('kind')}/{document['metadata']['name']}"] = template
    return found


def follows_releases(repo, chart, values_files):
    """Say whether this environment takes its image from appVersion on purpose."""
    tag = ""
    for values_file in values_files:
        image = (yaml.safe_load(values_file.read_text()) or {}).get("image") or {}
        tag = image.get("tag", tag)
    if tag:
        return False
    config = repo / "argocd" / "prd" / "config.yaml"
    apps = yaml.safe_load(config.read_text())["apps"] if config.is_file() else []
    return not any(
        app["chartPath"] == f"charts/{chart.name}" and values_files[-1].name in app["valueFiles"] for app in apps or []
    )


def render(chart, values_files, hold_tag):
    command = ["helm", "template", chart.name, str(chart)]
    if hold_tag:
        command += ["--set-string", f"image.tag={HELD_TAG}"]
    for values_file in values_files:
        command += ["-f", str(values_file)]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        raise RenderError(result.stderr.strip())
    templates = pod_templates(yaml.safe_load_all(result.stdout))
    if not templates:
        raise RenderError("no pod template in the output, so there is nothing to compare")
    return templates


def release(chart, directory):
    """Copy the chart as it would look after its next release."""
    copy = Path(directory) / chart.name
    shutil.copytree(chart, copy)
    metadata = yaml.safe_load((copy / "Chart.yaml").read_text())
    (copy / "Chart.yaml").write_text(yaml.safe_dump({**metadata, **RELEASED}))
    return copy


def dump(template):
    return [] if template is None else yaml.safe_dump(template).splitlines()


def check(repo, chart):
    """Print the outcome per environment and say whether every one held."""
    held = True
    with tempfile.TemporaryDirectory() as directory:
        released = release(chart, directory)
        for env_file in sorted(chart.glob("values-*.yaml")) or [None]:
            values_files = [f for f in (chart / "values.yaml", env_file) if f and f.is_file()]
            name = f"{chart.name} ({env_file.name if env_file else 'values.yaml'})"
            hold_tag = bool(values_files) and follows_releases(repo, chart, values_files)
            before, after = render(chart, values_files, hold_tag), render(released, values_files, hold_tag)
            changed = [key for key in sorted(before.keys() | after.keys()) if before.get(key) != after.get(key)]
            for key in changed:
                held = False
                print(f"::error::{name}: a chart release changes the pod template of {key}, which restarts its pods")
                for line in difflib.unified_diff(
                    dump(before.get(key)), dump(after.get(key)), "current", "released", lineterm=""
                ):
                    print(line)
            if not changed:
                print(f"{name}: {len(before)} pod template(s) unchanged by a release")
    return held


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repo", type=Path, default=Path("."))
    args = parser.parse_args(argv)
    charts = sorted(path.parent for path in args.repo.glob("charts/*/Chart.yaml"))
    if not charts:
        print(f"::error::no charts under {args.repo / 'charts'}")
        return 2
    held, unrendered = True, False
    for chart in charts:
        try:
            held = check(args.repo, chart) and held
        except RenderError as exc:
            unrendered = True
            print(f"::error::cannot render {chart.name}:\n{exc}")
    if unrendered:
        return 2
    return 0 if held else 1


if __name__ == "__main__":
    sys.exit(main())
