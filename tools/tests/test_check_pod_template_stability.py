#!/usr/bin/env python3
"""Tests for tools/check-pod-template-stability.py against real Helm renders."""

import contextlib
import importlib.util
import io
import tempfile
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "check_pod_template_stability", Path(__file__).resolve().parents[1] / "check-pod-template-stability.py"
)
cpt = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(cpt)

CHART = 'apiVersion: v2\nname: {name}\nversion: 0.1.0\nappVersion: "1.0.0"\n'
IMAGE = '"bot:{{ .Values.image.tag | default .Chart.AppVersion }}"'


def deployment(labels="app: bot", image=IMAGE):
    return f"""apiVersion: apps/v1
kind: Deployment
metadata:
  name: bot
  labels:
    app.kubernetes.io/version: {{{{ .Chart.AppVersion | quote }}}}
spec:
  selector:
    matchLabels:
      app: bot
  template:
    metadata:
      labels:
        {labels}
    spec:
      containers:
        - name: bot
          image: {image}
"""


VERSION_LABEL = "app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}"


class ChartCase(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)

    def chart(self, name, template, **envs):
        chart = self.repo / "charts" / name
        (chart / "templates").mkdir(parents=True)
        (chart / "Chart.yaml").write_text(CHART.format(name=name))
        (chart / "values.yaml").write_text('image:\n  tag: ""\n')
        (chart / "templates" / "workload.yaml").write_text(template)
        for env, text in envs.items():
            (chart / f"values-{env}.yaml").write_text(text)

    def run_check(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = cpt.main(["--repo", str(self.repo)])
        return code, out.getvalue()

    def assert_fails(self, text):
        code, out = self.run_check()
        self.assertEqual(code, 1, out)
        self.assertIn(text, out)


class PodTemplates(ChartCase):
    def test_release_labels_outside_the_pod_template_pass(self):
        # Also covers an image that follows appVersion because no tag is pinned.
        self.chart("bot", deployment(), non='image:\n  tag: ""\n')
        code, out = self.run_check()
        self.assertEqual(code, 0, out)
        self.assertIn("bot (values-non.yaml): 1 pod template(s) unchanged", out)

    def test_app_version_on_the_pod_fails(self):
        self.chart("bot", deployment(labels=VERSION_LABEL))
        self.assert_fails("+    app.kubernetes.io/version: 999.0.0")

    def test_chart_version_on_the_pod_fails(self):
        self.chart("bot", deployment(labels="helm.sh/chart: bot-{{ .Chart.Version }}"))
        self.assert_fails("+    helm.sh/chart: bot-999.0.0")

    def test_image_that_ignores_the_pinned_tag_fails(self):
        self.chart("bot", deployment(image='"bot:{{ .Chart.AppVersion }}"'))
        self.assert_fails("+  - image: bot:999.0.0")

    def deploy_to_prd(self, name):
        config = self.repo / "argocd" / "prd" / "config.yaml"
        config.parent.mkdir(parents=True)
        config.write_text(f"apps:\n  - chartPath: charts/{name}\n    valueFiles: [values.yaml, values-prd.yaml]\n")

    def test_production_without_a_pinned_image_fails(self):
        self.chart("bot", deployment(), non='image:\n  tag: ""\n', prd='image:\n  tag: ""\n')
        self.deploy_to_prd("bot")
        code, out = self.run_check()
        self.assertEqual(code, 1, out)
        self.assertIn("bot (values-non.yaml): 1 pod template(s) unchanged", out)
        self.assertIn("+  - image: bot:999.0.0", out)

    def test_production_with_a_pinned_image_passes(self):
        self.chart("bot", deployment(), prd='image:\n  tag: "1.0.0"\n')
        self.deploy_to_prd("bot")
        code, out = self.run_check()
        self.assertEqual(code, 0, out)

    def test_app_version_mixed_into_a_pinned_image_fails(self):
        image = '"bot:{{ .Chart.AppVersion }}@{{ .Values.image.tag | splitList "@" | last }}"'
        self.chart("bot", deployment(image=image), prd='image:\n  tag: "1.0.0@sha256:ab"\n')
        self.assert_fails("+  - image: bot:999.0.0@sha256:ab")

    def test_each_environment_is_rendered_with_its_own_values(self):
        labels = "app: bot\n        {{- if .Values.stamp }}\n        v: {{ .Chart.Version }}\n        {{- end }}"
        self.chart("bot", deployment(labels=labels), non="stamp: false\n", prd="stamp: true\n")
        code, out = self.run_check()
        self.assertEqual(code, 1, out)
        self.assertIn("bot (values-non.yaml): 1 pod template(s) unchanged", out)
        self.assertIn("::error::bot (values-prd.yaml)", out)

    def test_one_bad_chart_among_good_ones_fails(self):
        self.chart("a", deployment(labels=VERSION_LABEL))
        self.chart("b", deployment())
        self.assert_fails("::error::a (values.yaml)")

    def test_cronjob_pod_template_is_compared(self):
        self.chart("job", """apiVersion: batch/v1
kind: CronJob
metadata:
  name: job
spec:
  schedule: "0 0 * * *"
  jobTemplate:
    spec:
      template:
        metadata:
          labels:
            version: {{ .Chart.AppVersion | quote }}
        spec:
          containers:
            - name: job
              image: job
""")
        self.assert_fails("pod template of CronJob/job")

    def test_chart_that_does_not_render_is_not_a_pass(self):
        self.chart("bot", "{{ fail \"broken\" }}")
        code, out = self.run_check()
        self.assertEqual(code, 2, out)
        self.assertIn("cannot render bot", out)

    def test_chart_without_a_workload_is_not_a_pass(self):
        self.chart("bot", "{{- if .Values.off }}\n" + deployment() + "{{- end }}\n")
        code, out = self.run_check()
        self.assertEqual(code, 2, out)
        self.assertIn("nothing to compare", out)

    def test_no_charts_is_not_a_pass(self):
        code, out = self.run_check()
        self.assertEqual(code, 2, out)


if __name__ == "__main__":
    unittest.main()
