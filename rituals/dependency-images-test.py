"""Local, network-free fixtures. Run with Python 3 and yq-go on PATH."""

import os
from pathlib import Path
import runpy
import subprocess as sp
import tempfile
import unittest


gate = runpy.run_path(str(Path(__file__).with_name("dependency-images.py")))


class DependencyImagesTest(unittest.TestCase):
    def test_extracts_only_structured_image_fields_across_yaml_documents(self):
        blob = b"""kind: Deployment
x-image: &migrate ghcr.io/example/migrate:2
spec:
  template:
    spec:
      initContainers:
        - {name: migrate, image: *migrate}
---
kind: Cluster
spec:
  imageName: 'postgres:17'
---
kind: CustomResourceDefinition
spec:
  schema:
    example: {image: ghcr.io/example/not-deployed:1}
---
kind: ConfigMap
note: |
  image: ghcr.io/example/only-text:1
"""
        self.assertEqual(gate["manifest_images"](blob), {"ghcr.io/example/migrate:2", "postgres:17"})

    def test_diff_ignores_a_rename_but_checks_new_uses_of_existing_refs(self):
        def git(*args):
            return sp.check_output(("git", *args), text=True).strip()

        original = Path.cwd()
        with tempfile.TemporaryDirectory() as repo:
            os.chdir(repo)
            try:
                git("init", "--quiet")
                git("config", "user.name", "Dependency fixtures")
                git("config", "user.email", "fixtures@localhost")
                git("config", "commit.gpgsign", "false")
                manifests = Path(gate["MANIFESTS"], "fixture")
                manifests.mkdir(parents=True)
                moved, updated, deleted = (manifests / f"{name}.yaml" for name in ("moved", "updated", "deleted"))
                moved.write_text("kind: Pod\nspec: {containers: [{image: example/moved:1}]}\n")
                updated.write_text("kind: Pod\nspec: {containers: [{image: example/updated:1}]}\n")
                deleted.write_text("kind: Pod\nspec: {containers: [{image: example/reused:2}]}\n")
                git("add", ".")
                git("commit", "--quiet", "-m", "base")
                base = git("rev-parse", "HEAD")
                moved.rename(manifests / "new name.yaml")
                updated.write_text("kind: Pod\nspec: {containers: [{image: example/reused:2}]}\n")
                deleted.unlink()
                git("add", "-A")
                git("commit", "--quiet", "-m", "merge result")
                self.assertEqual(set(gate["changed_manifests"](base)), {("example/reused:2", ("linux", "amd64"))})
            finally:
                os.chdir(original)

    def test_digest_only_ref_does_not_confuse_registry_port_for_a_tag(self):
        digest = "sha256:" + "a" * 64
        ref = f"registry.example:5000/project/image@{digest}"
        self.assertEqual(gate["split_ref"](ref), ("registry.example:5000/project/image", None, digest))


if __name__ == "__main__":
    unittest.main()
