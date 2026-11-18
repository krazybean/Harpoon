"""Regression coverage for `teardown` (2026-11-18). Evidence: a dry run listed bare ids because `ps -aq` ignores --format, and `--yes` would
have crashed on the first container (it indexed fields that were never printed). Dry run and --yes now resolve the same plan, by full id,
verified against the container's own labels and name; nothing is selected by name alone.
Run: python3 tools/deploy-acceptance/test_teardown.py   (no Docker, no Harpoon engine)"""
import argparse, json, pathlib, sys, tempfile, unittest

HERE = pathlib.Path(__file__).parent
sys.path.insert(0, str(HERE))
import real_docker_acceptance as h

APP, DEP1, DEP2 = "app_01TEST", "dep_01AAA", "dep_01BBB"
COLLECTIV_APP = "app_01COLLECTIV"


def cid(n): return f"{n:064x}"
def iid(n): return f"sha256:{n:064x}"


class Fake:
    """Just enough of the Docker CLI: ps, images, inspect, image inspect, stop, rm, rmi. Records every call."""
    def __init__(self):
        self.containers, self.images, self.calls = [], [], []
    def container(self, n, name, app, dep, image, running=False, managed="true", mounts=()):
        labels = {k: v for k, v in {"io.harpoon.app": app, "io.harpoon.deployment": dep, "io.harpoon.managed": managed}.items() if v}
        self.containers.append({"Id": cid(n), "Name": "/" + name, "Image": iid(image), "Config": {"Labels": labels}, "State": {"Running": running}, "Mounts": list(mounts)})
        return cid(n)
    def image(self, n, tags, app, digests=()):
        self.images.append({"Id": iid(n), "RepoTags": tags, "RepoDigests": list(digests), "Config": {"Labels": {"io.harpoon.app": app} if app else {}}})
    def __call__(self, *a):
        self.calls.append(a)
        if a[:2] == ("ps", "-aq"): return 0, "\n".join(c["Id"] for c in self.containers) + "\n"
        if a[:2] == ("images", "-aq"): return 0, "\n".join(i["Id"] for i in self.images) + "\n"
        if a[0] == "inspect": return 0, json.dumps([c for c in self.containers if c["Id"] in a[1:]])
        if a[:2] == ("image", "inspect"): return 0, json.dumps([i for i in self.images if i["Id"] in a[2:]])
        if a[0] == "stop":
            for c in self.containers:
                if c["Id"] == a[-1]: c["State"]["Running"] = False
            return 0, ""
        if a[0] == "rm":
            before = len(self.containers); self.containers = [c for c in self.containers if c["Id"] != a[-1]]
            return (0 if len(self.containers) < before else 1), ""
        if a[0] == "rmi":
            if any(c["Image"] == a[-1] for c in self.containers): return 1, ""
            self.images = [i for i in self.images if i["Id"] != a[-1]]; return 0, ""
        raise AssertionError(f"unexpected docker call {a}")


def world():
    f = Fake()
    f.container(1, f"hp-{DEP1}", APP, DEP1, 10, running=True)
    f.container(2, f"hp-{DEP2}-restored", APP, DEP2, 11)
    f.container(3, "hp-dep_01COL", COLLECTIV_APP, "dep_01COL", 20, running=True)
    f.container(4, "collectiv-harpoon-test-db-1", "", "", 30, running=True, managed="")
    f.image(10, [f"harpoon/{APP.lower()}:{DEP1}-x"], APP)
    f.image(11, [f"harpoon/{APP.lower()}:{DEP2}-y"], APP)
    f.image(20, ["harpoon/app_01collectiv:dep_01COL-z"], COLLECTIV_APP)
    f.image(30, ["postgres:16"], "")
    return f


def evidence(tmp):
    d = pathlib.Path(tmp); (d / "report.json").write_text(json.dumps([{"app": APP}])); return d


def run(f, yes):
    lines = []
    with tempfile.TemporaryDirectory() as t:
        rc = h.teardown(argparse.Namespace(out=str(evidence(t)), yes=yes), run=f, out=lines.append)
    return rc, lines


class Teardown(unittest.TestCase):
    def test_the_plan_is_exactly_the_applications_resources_by_full_id(self):
        c, i, p = h.plan_teardown(APP, world())
        self.assertEqual({x["id"] for x in c}, {cid(1), cid(2)})
        self.assertEqual({x["id"] for x in i}, {iid(10), iid(11)})
        self.assertEqual(p, [])
        self.assertTrue(all(len(x["id"]) == 64 for x in c))

    def test_ps_is_never_asked_to_format_output_it_cannot_format(self):
        f = world(); h.plan_teardown(APP, f)
        self.assertTrue(all("--format" not in a and "--filter" not in a for a in f.calls), f.calls)

    def test_dry_run_and_yes_resolve_the_same_resources(self):
        rc, dry = run(world(), False)
        f = world(); rc2, real = run(f, True)
        self.assertEqual((rc, rc2), (0, 0))
        listed = lambda ls: [l for l in ls if l.startswith(("application", "  container", "  image"))]
        self.assertEqual(listed(dry), listed(real))
        self.assertEqual({c["Id"] for c in f.containers}, {cid(3), cid(4)})
        self.assertEqual({i["Id"] for i in f.images}, {iid(20), iid(30)})

    def test_dry_run_changes_nothing(self):
        f = world(); run(f, False)
        self.assertEqual([a[0] for a in f.calls if a[0] in ("stop", "rm", "rmi")], [])

    def test_only_full_ids_are_ever_passed_to_a_destructive_call_and_never_force(self):
        f = world(); run(f, True)
        for a in f.calls:
            if a[0] in ("stop", "rm", "rmi"):
                self.assertRegex(a[-1], r"^(sha256:)?[0-9a-f]{64}$")
                self.assertFalse({"-f", "--force"} & set(a), a)

    def test_a_running_container_is_stopped_before_it_is_removed(self):
        f = world(); run(f, True)
        order = [a[0] for a in f.calls if a[0] in ("stop", "rm")]
        self.assertEqual(order[:2], ["stop", "rm"])

    def test_a_name_alone_selects_nothing(self):
        f = world()
        f.container(5, f"hp-{DEP1}-pre", "", "", 40)               # right-looking name, no labels
        f.container(6, f"hp-{DEP2}", "app_01OTHER", DEP2, 40)       # right-looking name, another application
        c, _, p = h.plan_teardown(APP, f)
        self.assertEqual({x["id"] for x in c}, {cid(1), cid(2)})
        self.assertEqual(p, [])

    def test_a_container_with_the_applications_label_but_a_foreign_name_refuses_everything(self):
        f = world(); f.container(7, "some-other-name", APP, DEP1, 10)
        rc, lines = run(f, True)
        self.assertEqual(rc, 3)
        self.assertTrue(any("PROBLEM" in l for l in lines))
        self.assertEqual([a[0] for a in f.calls if a[0] in ("stop", "rm", "rmi")], [])

    def test_a_container_that_stops_verifying_after_the_plan_stops_the_run(self):
        f = world(); real = f.__call__
        state = {"n": 0}
        def flaky(*a):
            r = real(*a)
            if a[0] == "rm":
                f.container(8, "intruder", APP, DEP1, 10)          # appears after the first removal
            return r
        rc, lines = run_with(flaky, f)
        self.assertEqual(rc, 3)
        self.assertEqual(len([a for a in f.calls if a[0] == "rm"]), 1)

    def test_an_image_used_by_another_container_is_never_removed(self):
        f = world(); f.container(9, "unrelated", COLLECTIV_APP, "dep_01COL", 10)
        rc, lines = run(f, True)
        self.assertEqual(rc, 3)
        self.assertIn(iid(10), {i["Id"] for i in f.images})

    def test_an_image_with_a_foreign_tag_or_digest_is_not_ours(self):
        f = world(); f.image(12, [f"harpoon/{APP.lower()}:t", "other:latest"], APP)
        f.image(13, [f"harpoon/{APP.lower()}:u"], APP, digests=["x@sha256:1"])
        _, i, p = h.plan_teardown(APP, f)
        self.assertEqual({x["id"] for x in i}, {iid(10), iid(11)})
        self.assertEqual(len(p), 2)


def run_with(runner, fake):
    lines = []
    with tempfile.TemporaryDirectory() as t:
        rc = h.teardown(argparse.Namespace(out=str(evidence(t)), yes=True), run=runner, out=lines.append)
    return rc, lines


if __name__ == "__main__":
    unittest.main()
