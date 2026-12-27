"""Reads infra/template.json and cherry-preview.json and checks the promises of one test-link environment.

Run from this folder: python3 -m unittest -v template_test
It also runs inside a copy made by scripts/make-test-link-sample.sh; the script's own tests run only in the repo.
"""

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
APP = HERE.parent
TEMPLATE = json.loads((HERE / "template.json").read_text(encoding="utf-8"))
RESOURCES = TEMPLATE["Resources"]
PARAMETERS = TEMPLATE.get("Parameters", {})
MANIFEST = json.loads((APP / "cherry-preview.json").read_text(encoding="utf-8"))
REPO = APP.parents[1]
MAKE_SAMPLE = REPO / "scripts" / "make-test-link-sample.sh"

PREFIX = "cherry-preview-${EnvId}"
SIX_PARAMETERS = {"EnvId", "PreviewDomain", "RulePriority", "ServiceImageUri", "ArtifactsBucket", "CodePrefix"}
FRONT_DOOR = {
    "CherryPreview-VpcId", "CherryPreview-PublicSubnetIds", "CherryPreview-AppSecurityGroupId",
    "CherryPreview-AlbListenerArn", "CherryPreview-Domain",
}
# Properties that name an AWS resource; each must start with the environment prefix.
NAME_KEYS = {
    "FunctionName", "QueueName", "TableName", "BucketName", "ClusterName", "ServiceName", "Family", "RoleName",
    "LogGroupName", "ServerlessCacheName", "GroupName", "Name",
}
# Properties that point to a resource named elsewhere in the template, not a name of their own.
NOT_RESOURCE_NAMES = {"AWS::Lambda::Permission": {"FunctionName"}, "AWS::Lambda::EventSourceMapping": {"FunctionName"}}


def of_type(kind):
    return {name: r for name, r in RESOURCES.items() if r["Type"] == kind}


def only(kind):
    found = of_type(kind)
    assert len(found) == 1, f"expected one {kind}, found {sorted(found)}"
    return next(iter(found.items()))


def sub_text(value):
    """The text of a literal or an Fn::Sub string; None for anything else."""
    if isinstance(value, str):
        return value
    if isinstance(value, dict) and set(value) == {"Fn::Sub"}:
        argument = value["Fn::Sub"]
        return argument if isinstance(argument, str) else argument[0]
    return None


def walk(node):
    if isinstance(node, dict):
        yield node
        for value in node.values():
            yield from walk(value)
    elif isinstance(node, list):
        for value in node:
            yield from walk(value)


def imports():
    return {node["Fn::ImportValue"] for node in walk(TEMPLATE) if set(node) == {"Fn::ImportValue"}}


def rules():
    return of_type("AWS::ElasticLoadBalancingV2::ListenerRule")


def conditions(rule, field):
    for condition in rule["Properties"]["Conditions"]:
        if condition["Field"] == field:
            config = condition.get("HostHeaderConfig") or condition.get("PathPatternConfig") or {}
            return [sub_text(v) for v in config.get("Values", condition.get("Values", []))]
    return []


def forward_target(rule):
    (action,) = rule["Properties"]["Actions"]
    assert action["Type"] == "forward", action
    target = action.get("TargetGroupArn") or action["ForwardConfig"]["TargetGroups"][0]["TargetGroupArn"]
    return target["Ref"]


def lambda_target(group):
    (target,) = RESOURCES[group]["Properties"]["Targets"]
    return target["Id"]["Fn::GetAtt"][0]


class ParameterTests(unittest.TestCase):
    def test_the_six_parameters(self):
        self.assertEqual(set(PARAMETERS), SIX_PARAMETERS)

    def test_env_id_keeps_names_under_the_deploy_roles_rule_and_the_32_character_target_groups(self):
        pattern = re.compile(PARAMETERS["EnvId"]["AllowedPattern"])
        self.assertTrue(pattern.fullmatch("env-a1b2c3d4e"))
        for bad in ("a1b2c3", "env-", "env-A1", "env-a1.b", "env-a1b2c3d4e5", "xenv-a1"):
            self.assertIsNone(pattern.fullmatch(bad), bad)
        self.assertLessEqual(PARAMETERS["EnvId"]["MaxLength"], 13)

    def test_rule_priority_leaves_room_for_three_rules_per_environment(self):
        priority = PARAMETERS["RulePriority"]
        self.assertEqual(priority["Type"], "Number")
        self.assertEqual(priority["MinValue"], 1)
        # Each environment uses <RulePriority>1..3; the listener allows priorities up to 50000.
        self.assertLessEqual(int(f"{priority['MaxValue']}3"), 50000)


    def test_code_prefix_is_a_relative_key_prefix_without_an_empty_segment(self):
        pattern = re.compile(PARAMETERS["CodePrefix"]["AllowedPattern"])
        for good in ("env-a1b2/abc123", "build-7"):
            self.assertTrue(pattern.fullmatch(good), good)
        for bad in ("", "/abs", "trailing/", "a//b", "has space", "a/b c"):
            self.assertIsNone(pattern.fullmatch(bad), bad)


class FrontDoorTests(unittest.TestCase):
    def test_imports_the_front_door_exports(self):
        self.assertEqual(imports(), FRONT_DOOR)

    def test_every_listener_rule_matches_the_environment_host_and_uses_its_rule_priority(self):
        found = rules()
        self.assertEqual(len(found), 3)
        priorities = set()
        for name, rule in found.items():
            props = rule["Properties"]
            self.assertEqual(props["ListenerArn"], {"Fn::ImportValue": "CherryPreview-AlbListenerArn"}, name)
            self.assertEqual(conditions(rule, "host-header"), ["${EnvId}.${PreviewDomain}"], name)
            priority = sub_text(props["Priority"])
            self.assertRegex(priority, r"^\$\{RulePriority\}[1-9]$", name)
            priorities.add(priority)
        self.assertEqual(len(priorities), 3, "each rule needs its own priority")

    def test_routes_api_to_the_service_fake_external_to_the_fake_and_the_rest_to_web_fn(self):
        routes = {}
        for rule in rules().values():
            paths = conditions(rule, "path-pattern")
            routes[tuple(paths)] = (sub_text(rule["Properties"]["Priority"]), forward_target(rule))
        self.assertEqual(set(routes), {("/api/*",), ("/fake-external/*",), ()})
        api_group = routes[("/api/*",)][1]
        self.assertEqual(RESOURCES[api_group]["Properties"]["TargetType"], "ip")
        service = only("AWS::ECS::Service")[1]["Properties"]
        self.assertEqual([b["TargetGroupArn"]["Ref"] for b in service["LoadBalancers"]], [api_group])
        self.assertEqual(lambda_target(routes[("/fake-external/*",)][1]), "FakePaymentsFunction")
        self.assertEqual(lambda_target(routes[()][1]), "WebFunction")
        # The catch-all rule must come after both path rules.
        catch_all = routes[()][0]
        self.assertGreater(catch_all, routes[("/api/*",)][0])
        self.assertGreater(catch_all, routes[("/fake-external/*",)][0])

    def test_the_alb_may_invoke_each_lambda_target(self):
        for name, group in of_type("AWS::ElasticLoadBalancingV2::TargetGroup").items():
            if group["Properties"]["TargetType"] != "lambda":
                continue
            function = lambda_target(name)
            allowed = [p for p in of_type("AWS::Lambda::Permission").values()
                       if p["Properties"]["Principal"] == "elasticloadbalancing.amazonaws.com"
                       and p["Properties"]["FunctionName"] in ({"Ref": function}, {"Fn::GetAtt": [function, "Arn"]})]
            self.assertEqual(len(allowed), 1, name)
            permission = [k for k, v in RESOURCES.items() if v in allowed][0]
            self.assertIn(permission, group.get("DependsOn", []), f"{name} must wait for its invoke permission")


class NamingTests(unittest.TestCase):
    def names(self):
        for logical_id, resource in RESOURCES.items():
            for key, value in resource.get("Properties", {}).items():
                if key in NAME_KEYS and key not in NOT_RESOURCE_NAMES.get(resource["Type"], set()):
                    yield logical_id, key, value

    def test_every_name_has_the_environment_prefix(self):
        seen = 0
        for logical_id, key, value in self.names():
            text = sub_text(value)
            self.assertIsNotNone(text, f"{logical_id}.{key} must be a literal or Fn::Sub")
            if key == "LogGroupName":
                text = re.sub(r"^/(aws/lambda|ecs)/", "", text)
            self.assertTrue(text.startswith(PREFIX + "-") or text == PREFIX, f"{logical_id}.{key} = {text}")
            seen += 1
        self.assertGreaterEqual(seen, 15)

    def test_every_named_kind_carries_a_name(self):
        # A missing name would let CloudFormation make one outside cherry-preview-env-*, which the deploy role refuses.
        named = {
            "AWS::Lambda::Function": "FunctionName", "AWS::SQS::Queue": "QueueName",
            "AWS::DynamoDB::Table": "TableName", "AWS::S3::Bucket": "BucketName", "AWS::ECS::Cluster": "ClusterName",
            "AWS::ECS::Service": "ServiceName", "AWS::ECS::TaskDefinition": "Family", "AWS::IAM::Role": "RoleName",
            "AWS::Logs::LogGroup": "LogGroupName", "AWS::ElastiCache::ServerlessCache": "ServerlessCacheName",
            "AWS::EC2::SecurityGroup": "GroupName", "AWS::ElasticLoadBalancingV2::TargetGroup": "Name",
        }
        for logical_id, resource in RESOURCES.items():
            key = named.get(resource["Type"])
            if key:
                self.assertIn(key, resource["Properties"], logical_id)

    def test_target_group_names_fit_32_characters_with_the_longest_env_id(self):
        longest = "e" * PARAMETERS["EnvId"]["MaxLength"]
        for name, group in of_type("AWS::ElasticLoadBalancingV2::TargetGroup").items():
            self.assertLessEqual(len(sub_text(group["Properties"]["Name"]).replace("${EnvId}", longest)), 32, name)

    def test_roles_carry_the_environment_boundary(self):
        for name, role in of_type("AWS::IAM::Role").items():
            boundary = sub_text(role["Properties"].get("PermissionsBoundary"))
            self.assertEqual(boundary, "arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/cherry-preview-env-boundary",
                             name)


class DestroyTests(unittest.TestCase):
    def test_no_nat_gateway(self):
        kinds = {r["Type"] for r in RESOURCES.values()}
        self.assertNotIn("AWS::EC2::NatGateway", kinds)
        self.assertNotIn("AWS::EC2::EIP", kinds)
        self.assertNotIn("NatGateway", json.dumps(TEMPLATE))

    def test_no_lambda_in_a_vpc(self):
        for name, function in of_type("AWS::Lambda::Function").items():
            self.assertNotIn("VpcConfig", function["Properties"], name)

    def test_nothing_is_retained(self):
        self.assertNotIn("Retain", json.dumps(TEMPLATE))
        for name, resource in RESOURCES.items():
            for key in ("DeletionPolicy", "UpdateReplacePolicy"):
                self.assertNotIn(resource.get(key), ("Retain", "RetainExceptOnCreate", "Snapshot"), f"{name}.{key}")

    def test_the_service_runs_in_a_public_subnet_with_a_public_ip(self):
        network = only("AWS::ECS::Service")[1]["Properties"]["NetworkConfiguration"]["AwsvpcConfiguration"]
        self.assertEqual(network["AssignPublicIp"], "ENABLED")
        self.assertIn("CherryPreview-PublicSubnetIds", json.dumps(network["Subnets"]))
        self.assertEqual(network["SecurityGroups"], [{"Fn::ImportValue": "CherryPreview-AppSecurityGroupId"}])

    def test_a_failing_service_rolls_back_instead_of_waiting_for_hours(self):
        breaker = only("AWS::ECS::Service")[1]["Properties"]["DeploymentConfiguration"]["DeploymentCircuitBreaker"]
        self.assertEqual(breaker, {"Enable": True, "Rollback": True})


class ComponentTests(unittest.TestCase):
    def function_named(self, suffix):
        found = [n for n, f in of_type("AWS::Lambda::Function").items()
                 if sub_text(f["Properties"]["FunctionName"]) == f"{PREFIX}-{suffix}"]
        self.assertEqual(len(found), 1, suffix)
        return found[0]

    def test_one_resource_for_each_of_the_eight_components(self):
        self.function_named("web-fn")
        self.function_named("worker")
        self.function_named("fake-payments")
        only("AWS::ECS::Service")
        queues = [q for q in of_type("AWS::SQS::Queue").values()
                  if sub_text(q["Properties"]["QueueName"]) == f"{PREFIX}-orders"]
        self.assertEqual(len(queues), 1)
        only("AWS::DynamoDB::Table")
        only("AWS::ElastiCache::ServerlessCache")
        only("AWS::S3::Bucket")

    def test_service_runs_on_fargate_with_the_image_parameter(self):
        service = only("AWS::ECS::Service")[1]["Properties"]
        self.assertEqual(service["LaunchType"], "FARGATE")
        (container,) = only("AWS::ECS::TaskDefinition")[1]["Properties"]["ContainerDefinitions"]
        self.assertEqual(container["Image"], {"Ref": "ServiceImageUri"})

    def test_the_table_is_on_demand_with_the_pk_key(self):
        table = only("AWS::DynamoDB::Table")[1]["Properties"]
        self.assertEqual(table["BillingMode"], "PAY_PER_REQUEST")
        self.assertEqual(table["KeySchema"], [{"AttributeName": "pk", "KeyType": "HASH"}])

    def test_the_cache_is_valkey_serverless(self):
        cache = only("AWS::ElastiCache::ServerlessCache")[1]["Properties"]
        self.assertEqual(cache["Engine"], "valkey")
        self.assertIn("CherryPreview-PublicSubnetIds", json.dumps(cache["SubnetIds"]))

    def test_the_cache_accepts_the_service_only(self):
        _, group = only("AWS::EC2::SecurityGroup")
        (ingress,) = group["Properties"]["SecurityGroupIngress"]
        self.assertEqual(ingress["SourceSecurityGroupId"], {"Fn::ImportValue": "CherryPreview-AppSecurityGroupId"})
        self.assertEqual((ingress["FromPort"], ingress["ToPort"]), (6379, 6380))

    def test_the_worker_reads_the_orders_queue_with_partial_batch_failures(self):
        worker = self.function_named("worker")
        (mapping,) = of_type("AWS::Lambda::EventSourceMapping").values()
        props = mapping["Properties"]
        self.assertEqual(props["FunctionName"], {"Ref": worker})
        self.assertEqual(props["FunctionResponseTypes"], ["ReportBatchItemFailures"])
        queue = props["EventSourceArn"]["Fn::GetAtt"][0]
        self.assertEqual(sub_text(RESOURCES[queue]["Properties"]["QueueName"]), f"{PREFIX}-orders")
        timeout = RESOURCES[worker]["Properties"]["Timeout"]
        self.assertGreaterEqual(RESOURCES[queue]["Properties"]["VisibilityTimeout"], 6 * timeout)

    def test_the_bucket_blocks_public_access(self):
        block = only("AWS::S3::Bucket")[1]["Properties"]["PublicAccessBlockConfiguration"]
        self.assertEqual(set(block.values()), {True})
        self.assertEqual(len(block), 4)

    def test_service_and_worker_get_every_variable_the_code_reads(self):
        (container,) = only("AWS::ECS::TaskDefinition")[1]["Properties"]["ContainerDefinitions"]
        service_env = {e["Name"] for e in container["Environment"]}
        self.assertLessEqual({"TABLE_NAME", "QUEUE_URL", "BUCKET_NAME", "CACHE_HOST", "CACHE_PORT", "CACHE_TLS",
                              "FAKE_EXTERNAL_URL", "WEB_FUNCTION_NAME", "WORKER_FUNCTION_NAME"}, service_env)
        worker = RESOURCES[self.function_named("worker")]["Properties"]
        self.assertLessEqual({"TABLE_NAME", "FAKE_EXTERNAL_URL"}, set(worker["Environment"]["Variables"]))

    def test_the_fake_external_is_reached_without_the_viewer_gate(self):
        # The worker and /api/health call it from AWS, with no viewer cookie, so they use its function URL.
        fake = self.function_named("fake-payments")
        (url_name, url), = of_type("AWS::Lambda::Url").items()
        self.assertEqual(url["Properties"]["TargetFunctionArn"], {"Fn::GetAtt": [fake, "Arn"]})
        expected = {"Fn::GetAtt": [url_name, "FunctionUrl"]}
        (container,) = only("AWS::ECS::TaskDefinition")[1]["Properties"]["ContainerDefinitions"]
        service_env = {e["Name"]: e["Value"] for e in container["Environment"]}
        self.assertEqual(service_env["FAKE_EXTERNAL_URL"], expected)
        worker = RESOURCES[self.function_named("worker")]["Properties"]
        self.assertEqual(worker["Environment"]["Variables"]["FAKE_EXTERNAL_URL"], expected)

    def test_lambda_code_comes_from_the_artifacts_bucket_under_the_code_prefix(self):
        for item in MANIFEST["functions"]:
            props = RESOURCES[self.function_named(item["name"])]["Properties"]
            self.assertEqual(props["Code"]["S3Bucket"], {"Ref": "ArtifactsBucket"}, item["name"])
            self.assertEqual(sub_text(props["Code"]["S3Key"]), "${CodePrefix}/" + item["name"] + ".zip", item["name"])
            self.assertTrue((APP / item["dir"] / "handler.py").is_file(), item["dir"])
            self.assertEqual(props["Handler"], "handler.handler", item["name"])


class ManifestTests(unittest.TestCase):
    def test_version_1_with_every_field(self):
        self.assertEqual(MANIFEST["version"], 1)
        self.assertLessEqual({"template", "images", "functions", "seed", "health"}, set(MANIFEST))

    def test_template_and_seed_exist_in_the_repo(self):
        self.assertEqual((APP / MANIFEST["template"]).resolve(), (HERE / "template.json").resolve())
        self.assertTrue((APP / MANIFEST["seed"]).is_file())

    def test_health_is_the_services_health_route(self):
        self.assertEqual(MANIFEST["health"]["path"], "/api/health")
        self.assertEqual(MANIFEST["health"]["status"], 200)

    def test_every_context_dir_and_param_exists_in_the_repo_and_the_template(self):
        self.assertEqual([i["name"] for i in MANIFEST["images"]], ["service"])
        self.assertEqual(sorted(f["name"] for f in MANIFEST["functions"]), ["fake-payments", "web-fn", "worker"])
        for item in MANIFEST["images"]:
            self.assertEqual(set(item) - {"dockerfile"}, {"name", "context", "param"})
            self.assertTrue((APP / item["context"]).is_dir(), item)
            self.assertTrue((APP / item["context"] / item.get("dockerfile", "Dockerfile")).is_file(), item)
            self.assertIn(item["param"], PARAMETERS, item)
        for item in MANIFEST["functions"]:
            self.assertEqual(set(item), {"name", "dir", "param"})
            self.assertTrue((APP / item["dir"]).is_dir(), item)
            self.assertIn(item["param"], PARAMETERS, item)

    def test_paths_stay_inside_the_app(self):
        paths = [MANIFEST["template"], MANIFEST["seed"]]
        paths += [i["context"] for i in MANIFEST["images"]] + [i.get("dockerfile", "") for i in MANIFEST["images"]]
        paths += [f["dir"] for f in MANIFEST["functions"]]
        for path in filter(None, paths):
            self.assertFalse(Path(path).is_absolute(), path)
            self.assertTrue((APP / path).resolve().is_relative_to(APP), path)


@unittest.skipUnless(MAKE_SAMPLE.is_file(), "scripts/make-test-link-sample.sh lives in the cherry-flow repo only")
class MakeSampleScriptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_SYSTEM=os.devnull,
                        GIT_CONFIG_NOSYSTEM="1", HOME=str(self.tmp))
        for key in ("GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL", "GIT_DIR",
                    "GIT_WORK_TREE", "GIT_INDEX_FILE"):
            self.env.pop(key, None)

    def run_script(self, *args):
        return subprocess.run(["bash", str(MAKE_SAMPLE), *args], capture_output=True, text=True, env=self.env,
                              timeout=60)

    def git(self, folder, *args):
        return subprocess.run(["git", "-C", str(folder), *args], capture_output=True, text=True, env=self.env,
                              check=True).stdout

    def test_makes_a_repo_with_one_commit_a_clean_status_and_no_remote(self):
        target = self.tmp / "nested" / "horta"
        result = self.run_script(str(target))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git(target, "rev-list", "--count", "HEAD").strip(), "1")
        self.assertEqual(self.git(target, "status", "--porcelain"), "")
        self.assertEqual(self.git(target, "remote").strip(), "")
        files = set(self.git(target, "ls-files").split())
        for path in ("cherry-preview.json", "infra/template.json", "infra/template_test.py", "service/Dockerfile",
                     "web/handler.py", "worker/handler.py", "fake-payments/handler.py", "seed/data.json"):
            self.assertIn(path, files)
        self.assertFalse(any("__pycache__" in f or f.endswith(".pyc") for f in files))
        self.assertEqual((target / "infra" / "template.json").read_bytes(), (HERE / "template.json").read_bytes())

    def test_the_copy_runs_its_own_template_tests(self):
        target = self.tmp / "horta"
        self.assertEqual(self.run_script(str(target)).returncode, 0)
        result = subprocess.run(["python3", "-m", "unittest", "template_test"], cwd=target / "infra",
                                capture_output=True, text=True, env=dict(self.env, PYTHONDONTWRITEBYTECODE="1"),
                                timeout=120)
        self.assertEqual(result.returncode, 0, result.stderr[-2000:])

    def test_refuses_a_folder_that_is_not_empty_and_leaves_it_alone(self):
        target = self.tmp / "horta"
        target.mkdir()
        (target / "mine.txt").write_text("keep", encoding="utf-8")
        result = self.run_script(str(target))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not empty", result.stderr)
        self.assertEqual(sorted(p.name for p in target.iterdir()), ["mine.txt"])

    def test_an_empty_existing_folder_is_used(self):
        target = self.tmp / "horta"
        target.mkdir()
        self.assertEqual(self.run_script(str(target)).returncode, 0)
        self.assertEqual(self.git(target, "rev-list", "--count", "HEAD").strip(), "1")

    def test_needs_exactly_one_folder(self):
        for args in ((), ("a", "b")):
            result = self.run_script(*[str(self.tmp / a) for a in args])
            self.assertEqual(result.returncode, 2, args)
            self.assertIn("usage", result.stderr)
        self.assertEqual(list(self.tmp.iterdir()), [])

    def test_a_failed_commit_removes_the_folder_it_made(self):
        target = self.tmp / "horta"
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir()
        real_git = shutil.which("git")
        fake = fake_bin / "git"
        fake.write_text(f'#!/bin/sh\nfor a in "$@"; do [ "$a" = commit ] && exit 1; done\nexec "{real_git}" "$@"\n',
                        encoding="utf-8")
        fake.chmod(0o755)
        self.env["PATH"] = f"{fake_bin}{os.pathsep}{self.env['PATH']}"
        result = self.run_script(str(target))
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(target.exists())

    def test_a_failed_commit_in_an_empty_existing_folder_empties_it_again(self):
        target = self.tmp / "horta"
        target.mkdir()
        fake_bin = self.tmp / "bin"
        fake_bin.mkdir()
        real_git = shutil.which("git")
        fake = fake_bin / "git"
        fake.write_text(f'#!/bin/sh\nfor a in "$@"; do [ "$a" = commit ] && exit 1; done\nexec "{real_git}" "$@"\n',
                        encoding="utf-8")
        fake.chmod(0o755)
        self.env["PATH"] = f"{fake_bin}{os.pathsep}{self.env['PATH']}"
        self.assertNotEqual(self.run_script(str(target)).returncode, 0)
        self.assertTrue(target.is_dir())
        self.assertEqual(list(target.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
