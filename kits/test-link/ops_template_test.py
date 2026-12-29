"""Reads shared-ops.json and checks the promises of the cherry-preview-ops stack.

Run from this folder: python3 -m unittest -v ops_template_test
"""

import fnmatch
import io
import json
import re
import sys
import types
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TEMPLATE_PATH = HERE / "shared-ops.json"
TEMPLATE = json.loads(TEMPLATE_PATH.read_text(encoding="utf-8"))
RESOURCES = TEMPLATE["Resources"]

sys.path.insert(0, str(HERE / "tools"))
import cfn_check  # noqa: E402

CONTRACT_EXPORTS = {
    "CherryPreview-ArtifactsBucket", "CherryPreview-SandboxesTable", "CherryPreview-ReaperArn",
    "CherryPreview-SchedulerRoleArn", "CherryPreview-BuilderProject",
}
# The only actions that may run on Resource "*": reads that IAM cannot scope to a resource.
STAR_ACTIONS = {"cloudformation:ListStacks", "tag:GetResources", "ce:GetCostAndUsage", "ecr:GetAuthorizationToken"}


def of_type(kind):
    return {name: r for name, r in RESOURCES.items() if r["Type"] == kind}


def only(kind):
    found = of_type(kind)
    assert len(found) == 1, f"expected one {kind}, found {sorted(found)}"
    return next(iter(found.items()))


def as_list(value):
    return value if isinstance(value, list) else [value]


def statements():
    """Yields (where, statement) for every statement of every IAM policy in the template."""
    for name, resource in RESOURCES.items():
        props = resource.get("Properties", {})
        if resource["Type"] == "AWS::IAM::Role":
            for policy in props.get("Policies", []):
                for index, statement in enumerate(policy["PolicyDocument"]["Statement"]):
                    yield f"{name}.{policy['PolicyName']}[{index}]", statement
        elif resource["Type"] in ("AWS::IAM::ManagedPolicy", "AWS::IAM::Policy", "AWS::S3::BucketPolicy"):
            for index, statement in enumerate(props["PolicyDocument"]["Statement"]):
                yield f"{name}[{index}]", statement


def role_statements(role):
    return [s for p in RESOURCES[role]["Properties"]["Policies"] for s in p["PolicyDocument"]["Statement"]]


def actions_of(role):
    return {a for s in role_statements(role) if s["Effect"] == "Allow" for a in as_list(s["Action"])}


# Invented account, region and ids, used to resolve ARN patterns for the shared-resource checks.
PSEUDO = {"AWS::Partition": "aws", "AWS::Region": "us-east-1", "AWS::AccountId": "111111111111"}
SHARED_ARNS = {
    "reaper": "arn:aws:lambda:us-east-1:111111111111:function:cherry-preview-reaper",
    "counter seed": "arn:aws:lambda:us-east-1:111111111111:function:cherry-preview-counter-seed",
    "sandboxes table": "arn:aws:dynamodb:us-east-1:111111111111:table/cherry-preview-sandboxes",
    "edge access table": "arn:aws:dynamodb:us-east-1:111111111111:table/cherry-preview-edge-AccessTable-1A2B3C4D5E6F",
    "artifacts bucket": "arn:aws:s3:::cherry-preview-artifacts-111111111111-us-east-1",
    "artifact": "arn:aws:s3:::cherry-preview-artifacts-111111111111-us-east-1/env1/owner-repo.zip",
    "reaper logs": "arn:aws:logs:us-east-1:111111111111:log-group:/aws/lambda/cherry-preview-reaper:*",
    "builder logs": "arn:aws:logs:us-east-1:111111111111:log-group:/aws/codebuild/cherry-preview-builder:*",
    "image repository": "arn:aws:ecr:us-east-1:111111111111:repository/cherry-preview",
    "edge stack": "arn:aws:cloudformation:us-east-1:111111111111:stack/cherry-preview-edge/1",
    "ops stack": "arn:aws:cloudformation:us-east-1:111111111111:stack/cherry-preview-ops/1",
}


# The builder's one grant on the reaper, and the denies that keep shared functions out of reach.
REAPER_INVOKE = {"Effect": "Allow", "Action": ["lambda:InvokeFunction"],
                 "Resource": [{"Fn::GetAtt": ["ReaperFunction", "Arn"]}]}
COUNTER_SEED_DENY = {"Effect": "Deny", "Action": ["lambda:InvokeFunction"],
                     "Resource": [{"Fn::GetAtt": ["CounterSeedFunction", "Arn"]}]}
REAPER_DENY = {"Effect": "Deny", "Action": ["lambda:*"], "Resource": [
    {"Fn::Sub": "arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:function:cherry-preview-reaper"},
    {"Fn::Sub": "arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:function:cherry-preview-counter-seed"},
]}


# Invented values for the parameters and for the edge exports this stack imports.
PARAMETERS = {"KitBucket": "kit-bucket", "BuilderCodeKey": "builder.zip", "ReaperCodeKey": "reaper.zip"}
IMPORTS = {
    "CherryPreview-AccessTableName": "cherry-preview-edge-AccessTable-1A2B3C4D5E6F",
    "CherryPreview-AccessKvsArn": "arn:aws:cloudfront::111111111111:key-value-store/0a1b2c3d",
    "CherryPreview-AlbListenerArn":
        "arn:aws:elasticloadbalancing:us-east-1:111111111111:listener/app/cherry-preview-edge/50dc6c495c0c9188/f2f7dc8efc522ab2",
}


class Unresolved(Exception):
    pass


def own_ref(name):
    """What Ref returns for a resource of this stack, filled with the invented account and region."""
    resource = RESOURCES[name]
    props, kind = resource.get("Properties", {}), resource["Type"]
    named = {"AWS::DynamoDB::Table": "TableName", "AWS::ECR::Repository": "RepositoryName",
             "AWS::Lambda::Function": "FunctionName", "AWS::IAM::Role": "RoleName",
             "AWS::Logs::LogGroup": "LogGroupName", "AWS::Scheduler::ScheduleGroup": "Name",
             "AWS::CodeBuild::Project": "Name", "AWS::S3::Bucket": "BucketName"}
    if kind in named:
        return resolve(props[named[kind]])
    if kind == "AWS::IAM::ManagedPolicy":
        return f"arn:aws:iam::111111111111:policy/{props['ManagedPolicyName']}"
    raise Unresolved(f"Ref {name}")


def own_arn(name):
    """What Fn::GetAtt <name>.Arn returns."""
    kind, ref = RESOURCES[name]["Type"], own_ref(name)
    arns = {
        "AWS::DynamoDB::Table": f"arn:aws:dynamodb:us-east-1:111111111111:table/{ref}",
        "AWS::S3::Bucket": f"arn:aws:s3:::{ref}",
        "AWS::ECR::Repository": f"arn:aws:ecr:us-east-1:111111111111:repository/{ref}",
        "AWS::Lambda::Function": f"arn:aws:lambda:us-east-1:111111111111:function:{ref}",
        "AWS::IAM::Role": f"arn:aws:iam::111111111111:role/{ref}",
        "AWS::Logs::LogGroup": f"arn:aws:logs:us-east-1:111111111111:log-group:{ref}:*",
    }
    if kind not in arns:
        raise Unresolved(f"Fn::GetAtt {name}.Arn")
    return arns[kind]


def resolve(node):
    """The string a value becomes once deployed in the invented account; raises Unresolved for anything else."""
    if isinstance(node, str):
        return node
    if not (isinstance(node, dict) and len(node) == 1):
        raise Unresolved(repr(node))
    (function, argument), = node.items()
    if function == "Ref":
        if argument in PSEUDO:
            return PSEUDO[argument]
        if argument in PARAMETERS:
            return PARAMETERS[argument]
        return own_ref(argument)
    if function == "Fn::GetAtt":
        name, attribute = argument if isinstance(argument, list) else argument.split(".", 1)
        if attribute != "Arn":
            raise Unresolved(f"Fn::GetAtt {name}.{attribute}")
        return own_arn(name)
    if function == "Fn::ImportValue":
        return IMPORTS[resolve(argument)]
    if function == "Fn::Split":
        return resolve(argument[1]).split(argument[0])
    if function == "Fn::Select":
        items = argument[1] if isinstance(argument[1], list) else resolve(argument[1])
        return resolve(items[int(argument[0])])
    if function == "Fn::Join":
        return argument[0].join(resolve(item) for item in argument[1])
    if function == "Fn::Sub":
        text, variables = (argument, {}) if isinstance(argument, str) else argument

        def value(match):
            variable = match.group(1)
            if variable in variables:
                return resolve(variables[variable])
            if "." in variable:
                return resolve({"Fn::GetAtt": variable})
            return resolve({"Ref": variable})
        return re.sub(r"\$\{([^}!]*)\}", value, text)
    raise Unresolved(function)


def resolved_patterns(resources):
    """Every resource pattern of a statement, resolved; nothing is skipped."""
    for resource in as_list(resources):
        yield resolve(resource)


ECR_PULL = {"ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:BatchCheckLayerAvailability"}


def shared_reach(policy):
    """(shared resource, pattern) for every Allow in the policy that reaches a shared resource."""
    found = []
    for statement in policy:
        actions = set(as_list(statement["Action"]))
        # The listed reads on "*" touch no resource; test_no_resource_star covers them.
        if statement["Effect"] != "Allow" or actions <= STAR_ACTIONS:
            continue
        for pattern in resolved_patterns(statement["Resource"]):
            for name, arn in SHARED_ARNS.items():
                # Environment tasks pull their image from the shared repository; that read is the one exception.
                if name == "image repository" and actions <= ECR_PULL:
                    continue
                if fnmatch.fnmatchcase(arn, pattern):
                    found.append((name, pattern))
    return found


INVOKE_ACTIONS = ("lambda:invokefunction", "lambda:invokeasync")


def reaches_function(arn, pattern):
    """True when the pattern grants the function itself or any version or alias of it (ARN plus :qualifier).
    IAM fills the fields an incomplete ARN leaves out with *, so a pattern with fewer than 7 fields is padded first."""
    fields = pattern.split(":")
    if fields[0] == "arn" and len(fields) < 7:
        pattern = ":".join(fields + ["*"] * (7 - len(fields)))
    unqualified = ":".join(pattern.split(":")[:7])
    return any(fnmatch.fnmatchcase(candidate, pattern) for candidate in (arn, arn + ":1", arn + ":$LATEST")) \
        or (pattern.count(":") == 7 and fnmatch.fnmatchcase(arn, unqualified))


def invoked_functions(statement):
    """The shared functions an Allow statement lets its holder invoke. IAM reads actions in any letter case."""
    actions = [action.lower() for action in as_list(statement["Action"])]
    if statement["Effect"] != "Allow" or not any(fnmatch.fnmatchcase(invoke, action)
                                                 for invoke in INVOKE_ACTIONS for action in actions):
        return set()
    return {name for pattern in resolved_patterns(statement["Resource"])
            for name in ("reaper", "counter seed") if reaches_function(SHARED_ARNS[name], pattern)}


def builder_shared_function_problems(policy):
    """What is wrong with a builder policy's reach into the shared functions: empty when the one grant is REAPER_INVOKE."""
    problems, reaper_grants = [], []
    for statement in policy:
        reached = invoked_functions(statement)
        if "counter seed" in reached:
            problems.append(("grant on the counter seed", statement))
        if "reaper" in reached:
            if statement == REAPER_INVOKE:
                reaper_grants.append(statement)
            else:
                problems.append(("other grant on the reaper", statement))
    if reaper_grants != [REAPER_INVOKE]:
        problems.append(("reaper grants", reaper_grants))
    if COUNTER_SEED_DENY not in policy:
        problems.append(("counter seed deny missing", COUNTER_SEED_DENY))
    return problems


def reaper_callers(found):
    """The resources whose policies (given as (where, statement) pairs) let someone invoke the reaper."""
    return {re.split(r"[.\[]", where)[0] for where, statement in found if "reaper" in invoked_functions(statement)}


# Grants on a shared function that a check must catch: any letter case, wildcards and qualified ARNs (version, alias).
FUNCTION_ARN = "arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:function:"
SNEAKY_GRANTS = {
    "lower-case action on the reaper": {"Effect": "Allow", "Action": ["lambda:invokefunction"],
                                        "Resource": [{"Fn::GetAtt": ["ReaperFunction", "Arn"]}]},
    "lambda:Invoke* on the reaper": {"Effect": "Allow", "Action": "lambda:Invoke*",
                                     "Resource": [{"Fn::GetAtt": ["ReaperFunction", "Arn"]}]},
    "every version of the reaper": {"Effect": "Allow", "Action": ["lambda:InvokeFunction"],
                                    "Resource": [{"Fn::Sub": "${ReaperFunction.Arn}:*"}]},
    "reaper version 1": {"Effect": "Allow", "Action": ["lambda:InvokeFunction"],
                         "Resource": [{"Fn::Sub": FUNCTION_ARN + "cherry-preview-reaper:1"}]},
    "reaper alias, upper-case action": {"Effect": "Allow", "Action": ["LAMBDA:INVOKEFUNCTION"],
                                        "Resource": [{"Fn::Sub": FUNCTION_ARN + "cherry-preview-reaper:live"}]},
    "counter seed $LATEST": {"Effect": "Allow", "Action": ["lambda:InvokeFunction"],
                             "Resource": [{"Fn::Sub": "${CounterSeedFunction.Arn}:$LATEST"}]},
    "every version of the counter seed": {"Effect": "Allow", "Action": ["lambda:InvokeFunction"],
                                          "Resource": [{"Fn::Sub": FUNCTION_ARN + "cherry-preview-counter-seed:*"}]},
    "lambda:invokeasync on the counter seed": {"Effect": "Allow", "Action": ["lambda:invokeasync"],
                                               "Resource": [{"Fn::GetAtt": ["CounterSeedFunction", "Arn"]}]},
    # IAM fills the fields an incomplete ARN leaves out with *, so these cover the reaper and the counter seed.
    "incomplete ARN up to the account (reaches the reaper)": {
        "Effect": "Allow", "Action": ["lambda:InvokeFunction"],
        "Resource": [{"Fn::Sub": "arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}"}]},
    "incomplete ARN up to function (reaches the reaper)": {
        "Effect": "Allow", "Action": ["lambda:InvokeFunction"],
        "Resource": [{"Fn::Sub": "arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:function"}]},
    "incomplete ARN with only the service (reaches the reaper)": {
        "Effect": "Allow", "Action": ["lambda:InvokeFunction"], "Resource": ["arn:aws:lambda"]},
}


def environment_policies():
    return {
        "DeployRole": role_statements("DeployRole"),
        "EnvironmentBoundary": RESOURCES["EnvironmentBoundary"]["Properties"]["PolicyDocument"]["Statement"],
    }


def strings_outside_sub(node):
    """Yields every string that is not the text of an Fn::Sub."""
    if isinstance(node, dict):
        for key, value in node.items():
            if key == "Fn::Sub":
                # The text of the Sub may hold ${...}; its variable map may not.
                yield from ([] if isinstance(value, str) else strings_outside_sub(value[1:]))
            else:
                yield from strings_outside_sub(value)
    elif isinstance(node, list):
        for value in node:
            yield from strings_outside_sub(value)
    elif isinstance(node, str):
        yield node


def trusted_services(role):
    statement, = RESOURCES[role]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
    return set(as_list(statement["Principal"]["Service"]))


class OpsTemplateTests(unittest.TestCase):
    def test_cfn_check_passes_with_imports_resolved_against_the_edge(self):
        self.assertEqual(cfn_check.check([str(TEMPLATE_PATH)]), [])
        imports = {cfn_check.constant_string(arg) for _, fn, arg in cfn_check.walk(RESOURCES, "") if fn == "Fn::ImportValue"}
        self.assertEqual(imports, {"CherryPreview-AccessKvsArn", "CherryPreview-AccessTableName",
                                   "CherryPreview-AlbListenerArn"})

    def test_description_names_the_stack(self):
        self.assertTrue(TEMPLATE["Description"].startswith("cherry-preview-ops:"))

    def test_parameters(self):
        self.assertEqual(set(TEMPLATE["Parameters"]), {"KitBucket", "BuilderCodeKey", "ReaperCodeKey"})

    def test_resources_name_no_fixed_region_or_account(self):
        text = json.dumps(RESOURCES)
        self.assertNotIn("us-east-1", text)
        self.assertIsNone(re.search(r"\b\d{12}\b", text))

    def test_resources_form_no_dependency_cycle(self):
        # cfn_check does not look for cycles; CloudFormation rejects the template when there is one.
        def needs(name):
            found = set(as_list(RESOURCES[name].get("DependsOn", [])))
            for _, function, argument in cfn_check.walk(RESOURCES[name], ""):
                if function == "Ref" and argument in RESOURCES:
                    found.add(argument)
                elif function == "Fn::GetAtt":
                    found.add(argument[0] if isinstance(argument, list) else argument.split(".")[0])
                elif function == "Fn::Sub":
                    text = argument if isinstance(argument, str) else argument[0]
                    found |= {v.split(".")[0] for v in re.findall(r"\$\{([^}!]*)\}", text)} & set(RESOURCES)
            return found
        graph = {name: needs(name) for name in RESOURCES}
        done, path = set(), []

        def visit(name):
            if name in path:
                self.fail("dependency cycle: " + " -> ".join(path[path.index(name):] + [name]))
            if name in done:
                return
            path.append(name)
            for target in sorted(graph[name]):
                visit(target)
            path.pop()
            done.add(name)
        for name in sorted(graph):
            visit(name)

    def test_nothing_is_retained(self):
        for name, resource in RESOURCES.items():
            self.assertNotIn("DeletionPolicy", resource, name)
            self.assertNotIn("UpdateReplacePolicy", resource, name)

    # Contract names

    def test_sandboxes_table(self):
        _, table = only("AWS::DynamoDB::Table")
        props = table["Properties"]
        self.assertEqual(props["TableName"], "cherry-preview-sandboxes")
        self.assertEqual(props["KeySchema"], [{"AttributeName": "id", "KeyType": "HASH"}])
        self.assertEqual(props["AttributeDefinitions"], [{"AttributeName": "id", "AttributeType": "S"}])
        self.assertEqual(props["BillingMode"], "PAY_PER_REQUEST")

    def test_rule_priority_counter_item_is_seeded_in_the_table(self):
        name, counter = only("AWS::CloudFormation::CustomResource")
        props = counter["Properties"]
        table_name, _ = only("AWS::DynamoDB::Table")
        self.assertEqual(props["TableName"], {"Ref": table_name})
        self.assertEqual(props["CounterId"], "counter#rulePriority")
        self.assertEqual(props["ServiceToken"], {"Fn::GetAtt": ["CounterSeedFunction", "Arn"]})
        self.assertLessEqual(props["ServiceTimeout"], 600)

    def test_ecr_repository(self):
        _, repo = only("AWS::ECR::Repository")
        self.assertEqual(repo["Properties"]["RepositoryName"], "cherry-preview")
        self.assertTrue(repo["Properties"]["EmptyOnDelete"])

    def test_builder_project_runs_build_py_from_the_kit_bucket(self):
        _, project = only("AWS::CodeBuild::Project")
        props = project["Properties"]
        self.assertEqual(props["Name"], "cherry-preview-builder")
        self.assertEqual(props["Source"]["Type"], "NO_SOURCE")
        self.assertEqual(props["Artifacts"], {"Type": "NO_ARTIFACTS"})
        variables = {v["Name"]: v for v in props["Environment"]["EnvironmentVariables"]}
        self.assertTrue({"ENV_ID", "PINS"} <= set(variables))
        self.assertEqual(variables["KIT_BUCKET"]["Value"], {"Ref": "KitBucket"})
        self.assertEqual(variables["BUILDER_CODE_KEY"]["Value"], {"Ref": "BuilderCodeKey"})
        buildspec = props["Source"]["BuildSpec"]
        self.assertIn('aws s3 cp "s3://$KIT_BUCKET/$BUILDER_CODE_KEY"', buildspec)
        self.assertIn("python3 build.py", buildspec)

    def test_builder_is_privileged(self):
        _, project = only("AWS::CodeBuild::Project")
        self.assertIs(project["Properties"]["Environment"]["PrivilegedMode"], True)

    def test_reaper_runs_the_kit_bucket_code(self):
        functions = of_type("AWS::Lambda::Function")
        reaper = functions["ReaperFunction"]["Properties"]
        self.assertEqual(reaper["FunctionName"], "cherry-preview-reaper")
        self.assertEqual(reaper["Code"], {"S3Bucket": {"Ref": "KitBucket"}, "S3Key": {"Ref": "ReaperCodeKey"}})

    def test_schedule_group(self):
        _, group = only("AWS::Scheduler::ScheduleGroup")
        self.assertEqual(group["Properties"]["Name"], "cherry-preview")

    # Sweep schedule

    def test_sweep_every_15_minutes_with_sweep_input(self):
        _, schedule = only("AWS::Scheduler::Schedule")
        props = schedule["Properties"]
        self.assertEqual(props["ScheduleExpression"], "rate(15 minutes)")
        self.assertEqual(props["State"], "ENABLED")
        self.assertEqual(props["GroupName"], {"Ref": "ScheduleGroup"})
        target = props["Target"]
        self.assertEqual(json.loads(target["Input"]), {"sweep": True})
        self.assertEqual(target["Arn"], {"Fn::GetAtt": ["ReaperFunction", "Arn"]})
        self.assertEqual(target["RoleArn"], {"Fn::GetAtt": ["SchedulerRole", "Arn"]})

    def test_scheduler_role_only_invokes_the_reaper(self):
        self.assertEqual(trusted_services("SchedulerRole"), {"scheduler.amazonaws.com"})
        statement, = role_statements("SchedulerRole")
        self.assertEqual(as_list(statement["Action"]), ["lambda:InvokeFunction"])
        self.assertEqual(statement["Resource"], [{"Fn::GetAtt": ["ReaperFunction", "Arn"]},
                                                 {"Fn::Sub": "${ReaperFunction.Arn}:*"}])

    # Lifecycles

    def test_artifacts_expire_after_8_days_and_stay_private(self):
        _, bucket = only("AWS::S3::Bucket")
        props = bucket["Properties"]
        rules = props["LifecycleConfiguration"]["Rules"]
        self.assertIn(8, [r.get("ExpirationInDays") for r in rules if r["Status"] == "Enabled"])
        self.assertEqual(props["PublicAccessBlockConfiguration"], {
            "BlockPublicAcls": True, "BlockPublicPolicy": True, "IgnorePublicAcls": True,
            "RestrictPublicBuckets": True})
        self.assertTrue(props["BucketName"]["Fn::Sub"].startswith("cherry-preview-"))

    def test_ecr_lifecycle_rules(self):
        _, repo = only("AWS::ECR::Repository")
        policy = json.loads(repo["Properties"]["LifecyclePolicy"]["LifecyclePolicyText"])
        self.assertEqual(policy["rules"], [
            {"rulePriority": 1, "description": "Expire untagged images after 1 day",
             "selection": {"tagStatus": "untagged", "countType": "sinceImagePushed", "countUnit": "days",
                           "countNumber": 1},
             "action": {"type": "expire"}},
            {"rulePriority": 2, "description": "Keep the newest 50 images",
             "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 50},
             "action": {"type": "expire"}},
        ])

    # IAM

    def test_no_resource_star_outside_the_listed_reads(self):
        found = 0
        for where, statement in statements():
            if "*" in as_list(statement.get("Resource", [])):
                found += 1
                self.assertEqual(statement["Effect"], "Allow", where)
                self.assertTrue(set(as_list(statement["Action"])) <= STAR_ACTIONS, where)
                self.assertEqual(as_list(statement["Resource"]), ["*"], where)
            self.assertNotIn("NotResource", statement, where)
            self.assertNotIn("NotAction", statement, where)
        self.assertGreater(found, 0)

    def test_no_action_is_a_bare_star(self):
        for where, statement in statements():
            for action in as_list(statement["Action"]):
                self.assertNotEqual(action, "*", where)
                self.assertFalse(action.startswith("iam:*"), where)

    def test_wildcard_resources_stay_inside_cherry_preview(self):
        # A pattern with * must name cherry-preview or hang off a resource of this stack or an imported one.
        own = set(RESOURCES) | {"ListenerPath", "AccessTableName"}
        for where, statement in statements():
            for resource in as_list(statement.get("Resource", [])):
                if resource == "*":
                    continue
                text = resource["Fn::Sub"] if isinstance(resource, dict) and "Fn::Sub" in resource else resource
                if isinstance(text, list):
                    text = text[0]
                if not isinstance(text, str) or "*" not in text:
                    continue
                variables = {v.split(".")[0] for v in re.findall(r"\$\{([^}]*)\}", text)}
                self.assertTrue("cherry-preview" in text or variables & own, f"{where}: {text}")

    def test_scheduler_trust_names_this_account_resolved(self):
        # A ${AWS::AccountId} outside Fn::Sub reaches IAM as literal text and no account ever matches it.
        statement, = RESOURCES["SchedulerRole"]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(statement["Condition"], {"StringEquals": {"aws:SourceAccount": {"Ref": "AWS::AccountId"}}})

    def test_no_substitution_text_outside_fn_sub(self):
        for text in strings_outside_sub(RESOURCES):
            self.assertNotIn("${AWS::", text)
        for text in strings_outside_sub(TEMPLATE["Outputs"]):
            self.assertNotIn("${AWS::", text)

    def test_schedule_role_trusts_only_the_scheduler_in_this_account(self):
        _, schedule = only("AWS::Scheduler::Schedule")
        role_arn = schedule["Properties"]["Target"]["RoleArn"]
        self.assertEqual(list(role_arn), ["Fn::GetAtt"])
        role_name, attribute = role_arn["Fn::GetAtt"]
        self.assertEqual(attribute, "Arn")
        self.assertEqual(RESOURCES[role_name]["Type"], "AWS::IAM::Role")
        statements_ = RESOURCES[role_name]["Properties"]["AssumeRolePolicyDocument"]["Statement"]
        self.assertEqual(len(statements_), 1)
        statement = statements_[0]
        self.assertEqual(statement["Effect"], "Allow")
        self.assertEqual(statement["Principal"], {"Service": "scheduler.amazonaws.com"})
        self.assertEqual(as_list(statement["Action"]), ["sts:AssumeRole"])
        self.assertEqual(statement["Condition"], {"StringEquals": {"aws:SourceAccount": {"Ref": "AWS::AccountId"}}})

    def test_every_substitution_sits_directly_inside_fn_sub(self):
        # A ${...} anywhere else reaches AWS as literal text: walk the whole template, not just Resources.
        def walk(node, where):
            if isinstance(node, dict):
                for key, value in node.items():
                    if key == "Fn::Sub" and isinstance(value, str):
                        continue
                    if key == "Fn::Sub" and isinstance(value, list) and value and isinstance(value[0], str):
                        yield from walk(value[1:], f"{where}.Fn::Sub[1:]")
                        continue
                    yield from walk(value, f"{where}.{key}")
            elif isinstance(node, list):
                for index, value in enumerate(node):
                    yield from walk(value, f"{where}[{index}]")
            elif isinstance(node, str) and "${" in node:
                yield f"{where}: {node}"
        self.assertEqual(list(walk(TEMPLATE, "")), [])

    def test_bucket_policy_is_part_of_the_policy_scan(self):
        self.assertTrue(any(where.startswith("ArtifactsBucketPolicy") for where, _ in statements()))

    def test_environment_permissions_exclude_shared_resources(self):
        # What an environment stack (deploy role) or an environment role (boundary) may touch: its own resources only.
        for where, policy in environment_policies().items():
            self.assertEqual(shared_reach(policy), [], where)

    def test_every_policy_resource_resolves(self):
        # A pattern the check cannot resolve would be skipped silently, so every one must resolve.
        for where, statement in statements():
            for pattern in resolved_patterns(statement["Resource"]):
                self.assertNotIn("${", pattern, where)

    def test_shared_reach_sees_imports_variable_maps_and_getatt(self):
        partition = "arn:${AWS::Partition}:dynamodb:${AWS::Region}:${AWS::AccountId}"
        grants = {
            "edge access table": {"Fn::Sub": [partition + ":table/${Table}",
                                              {"Table": {"Fn::ImportValue": "CherryPreview-AccessTableName"}}]},
            "reaper": {"Fn::GetAtt": ["ReaperFunction", "Arn"]},
            "sandboxes table": {"Fn::Sub": "${SandboxesTable.Arn}"},
            "artifact": {"Fn::Sub": "${ArtifactsBucket.Arn}/*"},
        }
        for name, resource in grants.items():
            for where, policy in environment_policies().items():
                grant = {"Effect": "Allow", "Action": ["dynamodb:PutItem", "lambda:InvokeFunction", "s3:PutObject"],
                         "Resource": [resource]}
                self.assertIn(name, [n for n, _ in shared_reach(policy + [grant])], f"{where} + {name}")

    def test_an_unresolvable_resource_fails_the_check(self):
        grant = {"Effect": "Allow", "Action": ["dynamodb:PutItem"], "Resource": [{"Fn::ImportValue": "Unknown"}]}
        with self.assertRaises(KeyError):
            shared_reach([grant])
        grant["Resource"] = [{"Fn::Sub": "${NoSuchResource.Arn}"}]
        with self.assertRaises(KeyError):
            shared_reach([grant])

    def test_builder_may_invoke_the_reaper_in_its_own_statement(self):
        # A failed build hands its leftovers to the reaper; this statement is all the builder gets for it.
        self.assertIn(REAPER_INVOKE, role_statements("BuilderRole"))

    def test_builder_seed_data_stays_off_shared_functions(self):
        # The only Allow of the builder that reaches a shared function is the exact reaper statement.
        self.assertEqual(builder_shared_function_problems(role_statements("BuilderRole")), [])

    def test_builder_check_rejects_any_other_grant_on_a_shared_function(self):
        policy = role_statements("BuilderRole")
        for name, grant in SNEAKY_GRANTS.items():
            self.assertNotEqual(builder_shared_function_problems(policy + [grant]), [], name)
        self.assertNotEqual(builder_shared_function_problems(policy + [REAPER_INVOKE]), [], "a second exact grant")
        self.assertNotEqual(builder_shared_function_problems([s for s in policy if s != COUNTER_SEED_DENY]), [],
                            "counter seed deny removed")

    def test_only_the_scheduler_and_the_builder_invoke_the_reaper(self):
        # The environment roles (deploy role and boundary) stay off the reaper; who may call it is a closed list.
        self.assertEqual(reaper_callers(statements()), {"SchedulerRole", "BuilderRole"})
        for where, policy in environment_policies().items():
            self.assertNotIn("reaper", [name for name, _ in shared_reach(policy)], where)
        self.assertIn(REAPER_DENY, role_statements("DeployRole"))

    def test_reaper_check_catches_environment_grants_in_any_case_or_on_a_qualified_arn(self):
        found = list(statements())
        for name, grant in SNEAKY_GRANTS.items():
            if "reaper" not in name:
                continue
            for where in ("DeployRole.deploy-environment[99]", "EnvironmentBoundary[99]"):
                callers = reaper_callers(found + [(where, grant)])
                self.assertIn(re.split(r"[.\[]", where)[0], callers, f"{where} + {name}")

    def test_roles_are_named_cherry_preview(self):
        for name, role in of_type("AWS::IAM::Role").items():
            self.assertTrue(role["Properties"]["RoleName"].startswith("cherry-preview-"), name)

    def test_builder_role(self):
        self.assertEqual(trusted_services("BuilderRole"), {"codebuild.amazonaws.com"})
        _, project = only("AWS::CodeBuild::Project")
        self.assertEqual(project["Properties"]["ServiceRole"], {"Fn::GetAtt": ["BuilderRole", "Arn"]})
        actions = actions_of("BuilderRole")
        for action in ("ecr:GetAuthorizationToken", "ecr:PutImage", "s3:PutObject", "dynamodb:UpdateItem",
                       "cloudformation:CreateStack", "elasticloadbalancing:CreateRule", "scheduler:CreateSchedule",
                       "cloudfront-keyvaluestore:PutKey", "iam:PassRole"):
            self.assertIn(action, actions)

    def test_reaper_role(self):
        self.assertEqual(trusted_services("ReaperRole"), {"lambda.amazonaws.com"})
        actions = actions_of("ReaperRole")
        for action in ("cloudformation:DeleteStack", "cloudformation:ListStacks", "tag:GetResources",
                       "ce:GetCostAndUsage", "dynamodb:Scan", "scheduler:DeleteSchedule", "s3:DeleteObject",
                       "ecr:BatchDeleteImage", "cloudfront-keyvaluestore:DeleteKey"):
            self.assertIn(action, actions)

    def test_pass_role_goes_only_to_the_named_service(self):
        for where, statement in statements():
            if "iam:PassRole" in as_list(statement["Action"]):
                self.assertEqual(as_list(statement["Action"]), ["iam:PassRole"], where)
                self.assertIn("iam:PassedToService", statement["Condition"]["StringEquals"], where)

    def test_environment_roles_need_the_boundary(self):
        # The deploy role may create roles for an environment only with the boundary attached.
        boundary, _ = only("AWS::IAM::ManagedPolicy")
        for where, statement in statements():
            actions = set(as_list(statement["Action"]))
            if actions & {"iam:CreateRole", "iam:PutRolePolicy", "iam:AttachRolePolicy", "iam:PutRolePermissionsBoundary"}:
                self.assertEqual(statement["Condition"]["StringEquals"]["iam:PermissionsBoundary"], {"Ref": boundary},
                                 where)
            self.assertNotIn("iam:DeleteRolePermissionsBoundary", actions, where)

    # Exports

    def test_exports_are_exactly_the_contract(self):
        names = [o["Export"]["Name"] for o in TEMPLATE["Outputs"].values() if "Export" in o]
        self.assertEqual(len(names), 5)
        self.assertEqual(set(names), CONTRACT_EXPORTS)

    def test_exports_point_at_the_right_resources(self):
        outputs = {o["Export"]["Name"]: o["Value"] for o in TEMPLATE["Outputs"].values()}
        self.assertEqual(outputs["CherryPreview-ArtifactsBucket"], {"Ref": "ArtifactsBucket"})
        self.assertEqual(outputs["CherryPreview-SandboxesTable"], {"Ref": "SandboxesTable"})
        self.assertEqual(outputs["CherryPreview-ReaperArn"], {"Fn::GetAtt": ["ReaperFunction", "Arn"]})
        self.assertEqual(outputs["CherryPreview-SchedulerRoleArn"], {"Fn::GetAtt": ["SchedulerRole", "Arn"]})
        self.assertEqual(outputs["CherryPreview-BuilderProject"], {"Ref": "BuilderProject"})


class FakeClientError(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.response = {"Error": {"Code": code}}


class CounterSeedTests(unittest.TestCase):
    """Runs the inline counter-seed code with boto3 and urllib faked, so no AWS call is made."""

    def load(self, put_item):
        self.sent = []
        boto3 = types.ModuleType("boto3")
        boto3.client = lambda service: types.SimpleNamespace(put_item=put_item)
        botocore = types.ModuleType("botocore")
        exceptions = types.ModuleType("botocore.exceptions")
        exceptions.ClientError = FakeClientError
        botocore.exceptions = exceptions
        saved = {k: sys.modules.get(k) for k in ("boto3", "botocore", "botocore.exceptions")}
        sys.modules.update({"boto3": boto3, "botocore": botocore, "botocore.exceptions": exceptions})
        try:
            namespace = {}
            code = RESOURCES["CounterSeedFunction"]["Properties"]["Code"]["ZipFile"]
            exec(compile(code, "counter_seed", "exec"), namespace)
            # Keep the handler's log line out of the test output.
            namespace["print"] = lambda *args, **kwargs: None
        finally:
            for key, value in saved.items():
                if value is None:
                    sys.modules.pop(key, None)
                else:
                    sys.modules[key] = value

        def urlopen(request, timeout):
            self.sent.append((request.get_method(), request.full_url, json.loads(request.data)))
            return io.BytesIO(b"")
        namespace["urllib"].request.urlopen = urlopen
        self.addCleanup(lambda: setattr(namespace["urllib"].request, "urlopen", ORIGINAL_URLOPEN))
        return namespace["handler"]

    def event(self, kind):
        return {"RequestType": kind, "ResponseURL": "https://example.invalid/r", "StackId": "stack",
                "RequestId": "req", "LogicalResourceId": "RulePriorityCounter",
                "ResourceProperties": {"TableName": "cherry-preview-sandboxes", "CounterId": "counter#rulePriority"}}

    def test_create_puts_the_counter_once(self):
        calls = []
        handler = self.load(lambda **kw: calls.append(kw))
        handler(self.event("Create"), None)
        self.assertEqual(calls, [{"TableName": "cherry-preview-sandboxes",
                                  "Item": {"id": {"S": "counter#rulePriority"}, "rulePriority": {"N": "0"}},
                                  "ConditionExpression": "attribute_not_exists(id)"}])
        method, url, body = self.sent[0]
        self.assertEqual((method, url, body["Status"], body["PhysicalResourceId"]),
                         ("PUT", "https://example.invalid/r", "SUCCESS", "counter#rulePriority"))

    def test_an_existing_counter_is_kept(self):
        def put_item(**_):
            raise FakeClientError("ConditionalCheckFailedException")
        handler = self.load(put_item)
        handler(self.event("Update"), None)
        self.assertEqual(self.sent[0][2]["Status"], "SUCCESS")

    def test_a_failed_write_still_answers_cloudformation(self):
        def put_item(**_):
            raise FakeClientError("AccessDeniedException")
        handler = self.load(put_item)
        handler(self.event("Create"), None)
        self.assertEqual(len(self.sent), 1)
        self.assertEqual(self.sent[0][2]["Status"], "FAILED")
        self.assertIn("AccessDeniedException", self.sent[0][2]["Reason"])

    def test_a_bad_event_still_answers_cloudformation(self):
        handler = self.load(lambda **kw: None)
        event = self.event("Create")
        del event["ResourceProperties"]["TableName"]
        handler(event, None)
        self.assertEqual(self.sent[0][2]["Status"], "FAILED")

    def test_delete_leaves_the_table_alone(self):
        calls = []
        handler = self.load(lambda **kw: calls.append(kw))
        handler(self.event("Delete"), None)
        self.assertEqual(calls, [])
        self.assertEqual(self.sent[0][2]["Status"], "SUCCESS")


import urllib.request  # noqa: E402

ORIGINAL_URLOPEN = urllib.request.urlopen


if __name__ == "__main__":
    unittest.main()
