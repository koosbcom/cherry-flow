"""Tests for cfn_check.py. Run from this folder: python3 -m unittest -v cfn_check_test"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import cfn_check

HERE = Path(__file__).resolve().parent
TOOL = HERE / "cfn_check.py"
REPO = HERE.parents[2]


def valid_template():
    return {
        "AWSTemplateFormatVersion": "2010-09-09",
        "Description": "Invented template for the checker tests.",
        "Parameters": {"Name": {"Type": "String"}},
        "Resources": {
            "Table": {
                "Type": "AWS::DynamoDB::Table",
                "Properties": {
                    "TableName": {"Fn::Sub": "${Name}-${AWS::Region}-${!Literal}"},
                    "BillingMode": "PAY_PER_REQUEST",
                    "AttributeDefinitions": [{"AttributeName": "id", "AttributeType": "S"}],
                    "KeySchema": [{"AttributeName": "id", "KeyType": "HASH"}],
                },
            },
            "Queue": {
                "Type": "AWS::SQS::Queue",
                "DependsOn": "Table",
                "Properties": {
                    "QueueName": {"Fn::Sub": ["${Prefix}-${Table.Arn}", {"Prefix": {"Ref": "Name"}}]},
                    "Tags": [{"Key": "table", "Value": {"Fn::GetAtt": ["Table", "Arn"]}}],
                },
            },
        },
        "Outputs": {
            "TableName": {"Value": {"Ref": "Table"}, "Export": {"Name": "CherryPreview-TestTable"}},
            "QueueArn": {"Value": {"Fn::GetAtt": "Queue.Arn"}},
        },
    }


class CheckerTestCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        (self.root / "kits" / "test-link").mkdir(parents=True)

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, rel, data):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(data if isinstance(data, str) else json.dumps(data))
        return path

    def problems(self, *paths):
        return cfn_check.check([str(p) for p in paths], root=self.root)

    def run_tool(self, *args):
        return subprocess.run(
            [sys.executable, str(TOOL), "--root", str(self.root), *map(str, args)],
            capture_output=True,
            text=True,
            timeout=60,
        )

    def assertOneProblem(self, problems, *words):
        self.assertEqual(len(problems), 1, problems)
        for word in words:
            self.assertIn(word, problems[0])


class ValidTemplateTests(CheckerTestCase):
    def test_valid_template_passes(self):
        path = self.write("kits/test-link/shared-x.json", valid_template())
        self.assertEqual(self.problems(path), [])
        result = self.run_tool(path)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_import_exported_by_another_kit_template_passes(self):
        self.write("kits/test-link/shared-x.json", valid_template())
        app = valid_template()
        app["Outputs"] = {}
        app["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-TestTable"}
        path = self.write("samples/test-link-app/infra/template.json", app)
        self.assertEqual(self.problems(path), [])

    def test_shared_edge_template_passes(self):
        result = subprocess.run(
            [sys.executable, str(TOOL), str(REPO / "kits" / "test-link" / "shared-edge.json")],
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class BrokenTemplateTests(CheckerTestCase):
    def test_invalid_json_fails(self):
        path = self.write("kits/test-link/bad.json", '{"Resources": {')
        self.assertOneProblem(self.problems(path), "not valid JSON")
        result = self.run_tool(path)
        self.assertEqual(result.returncode, 1)
        self.assertIn("not valid JSON", result.stderr)

    def test_missing_file_fails(self):
        result = self.run_tool(self.root / "nope.json")
        self.assertEqual(result.returncode, 1)
        self.assertIn("cannot read", result.stderr)

    def test_broken_ref_fails(self):
        template = valid_template()
        template["Outputs"]["TableName"]["Value"] = {"Ref": "Tabel"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Ref", "Tabel", "Outputs.TableName")
        result = self.run_tool(path)
        self.assertEqual(result.returncode, 1)
        self.assertIn("Tabel", result.stderr)

    def test_pseudo_parameter_refs_pass(self):
        template = valid_template()
        template["Outputs"]["Region"] = {"Value": {"Ref": "AWS::Region"}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertEqual(self.problems(path), [])

    def test_broken_getatt_fails(self):
        template = valid_template()
        template["Outputs"]["QueueArn"]["Value"] = {"Fn::GetAtt": "Queu.Arn"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::GetAtt", "Queu")

    def test_getatt_on_a_parameter_fails(self):
        template = valid_template()
        template["Outputs"]["QueueArn"]["Value"] = {"Fn::GetAtt": ["Name", "Arn"]}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::GetAtt", "Name")

    def test_broken_sub_fails(self):
        template = valid_template()
        template["Resources"]["Table"]["Properties"]["TableName"] = {"Fn::Sub": "${Nmae}-x"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::Sub", "Nmae")

    def test_broken_depends_on_fails(self):
        template = valid_template()
        template["Resources"]["Queue"]["DependsOn"] = ["Table", "Ghost"]
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "DependsOn", "Ghost")

    def test_unknown_import_fails(self):
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-Nobody"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::ImportValue", "CherryPreview-Nobody")
        self.assertEqual(self.run_tool(path).returncode, 1)

    def test_import_from_outside_the_kit_folders_fails(self):
        self.write("elsewhere/other.json", {"Resources": {}, "Outputs": {
            "X": {"Value": "x", "Export": {"Name": "CherryPreview-Elsewhere"}}}})
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-Elsewhere"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "CherryPreview-Elsewhere")

    def test_import_from_an_outside_exporter_given_on_the_command_line_fails(self):
        outside = self.write("elsewhere/other.json", {"Resources": {}, "Outputs": {
            "X": {"Value": "x", "Export": {"Name": "CherryPreview-Elsewhere"}}}})
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-Elsewhere"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path, outside), "Fn::ImportValue", "CherryPreview-Elsewhere")
        self.assertEqual(self.run_tool(path, outside).returncode, 1)

    def test_import_with_two_exporters_fails(self):
        exporter = {"Resources": {}, "Outputs": {"X": {"Value": "x", "Export": {"Name": "CherryPreview-Twice"}}}}
        self.write("kits/test-link/shared-a.json", exporter)
        self.write("samples/test-link-app/infra/b.json", exporter)
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-Twice"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::ImportValue", "CherryPreview-Twice", "more than one")

    def test_import_through_a_constant_sub_or_join_passes(self):
        self.write("kits/test-link/shared-x.json", valid_template())
        for name in (
            {"Fn::Sub": "CherryPreview-TestTable"},
            {"Fn::Sub": ["CherryPreview-${Kind}", {"Kind": "TestTable"}]},
            {"Fn::Join": ["-", ["CherryPreview", "TestTable"]]},
        ):
            with self.subTest(name=name):
                app = valid_template()
                app["Outputs"] = {}
                app["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": name}
                path = self.write("samples/test-link-app/infra/template.json", app)
                self.assertEqual(self.problems(path), [])

    def test_import_through_a_constant_select_or_split_passes(self):
        self.write("kits/test-link/shared-x.json", valid_template())
        for name in (
            {"Fn::Select": [0, ["CherryPreview-TestTable"]]},
            {"Fn::Select": ["1", ["x", {"Fn::Sub": "CherryPreview-TestTable"}]]},
            {"Fn::Select": [1, {"Fn::Split": [",", "x,CherryPreview-TestTable"]}]},
            {"Fn::Join": ["-", {"Fn::Split": ["/", "CherryPreview/TestTable"]}]},
        ):
            with self.subTest(name=name):
                app = valid_template()
                app["Outputs"] = {}
                app["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": name}
                path = self.write("samples/test-link-app/infra/template.json", app)
                self.assertEqual(self.problems(path), [])

    def test_import_through_a_select_that_is_not_constant_fails(self):
        for name in (
            {"Fn::Select": [5, ["CherryPreview-TestTable"]]},
            {"Fn::Select": [0, {"Fn::GetAZs": ""}]},
            {"Fn::Select": [{"Ref": "Name"}, ["CherryPreview-TestTable"]]},
        ):
            with self.subTest(name=name):
                template = valid_template()
                template["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": name}
                path = self.write("kits/test-link/shared-x.json", template)
                self.assertOneProblem(self.problems(path), "Fn::ImportValue", "literal")

    def test_import_through_a_select_with_a_non_ascii_digit_index_fails_without_a_traceback(self):
        exporter = valid_template()
        exporter["Outputs"]["Vpc"] = {"Value": "x", "Export": {"Name": "CherryPreview-VpcId"}}
        self.write("kits/test-link/shared-edge.json", exporter)
        template = valid_template()
        template["Outputs"] = {}
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {
            "Fn::ImportValue": {"Fn::Select": ["\u00b2", ["CherryPreview-VpcId"]]}}
        path = self.write("samples/test-link-app/infra/template.json", template)
        result = self.run_tool(path)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertNotIn("Traceback", result.stdout + result.stderr)
        self.assertIn("Fn::ImportValue", result.stderr)

    def test_import_from_an_outside_exporter_linked_into_the_kit_fails(self):
        outside = self.write("elsewhere/other.json", {"Resources": {}, "Outputs": {
            "X": {"Value": "x", "Export": {"Name": "CherryPreview-Elsewhere"}}}})
        (self.root / "kits" / "test-link" / "linked.json").symlink_to(outside)
        (self.root / "kits" / "test-link" / "linked-dir").symlink_to(outside.parent, target_is_directory=True)
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-Elsewhere"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::ImportValue", "CherryPreview-Elsewhere", "not exported")

    def test_an_alias_of_a_kit_template_counts_once(self):
        exporter = self.write("kits/test-link/shared-x.json", valid_template())
        (self.root / "kits" / "test-link" / "alias.json").symlink_to(exporter)
        (self.root / "samples" / "test-link-app").mkdir(parents=True)
        (self.root / "samples" / "test-link-app" / "same.json").symlink_to(exporter)
        app = valid_template()
        app["Outputs"] = {}
        app["Resources"]["Queue"]["Properties"]["QueueName"] = {"Fn::ImportValue": "CherryPreview-TestTable"}
        path = self.write("samples/test-link-app/infra/template.json", app)
        self.assertEqual(self.problems(path), [])
        self.assertEqual(self.problems(exporter), [])
        self.assertEqual(self.problems(exporter, self.root / "kits" / "test-link" / "alias.json"), [])

    def test_two_outside_templates_given_together_with_the_same_export_fail(self):
        probe = {"Resources": {}, "Outputs": {"P": {"Value": "x", "Export": {"Name": "CherryPreview-Probe"}}}}
        first = self.write("elsewhere/a.json", probe)
        second = self.write("other/b.json", probe)
        problems = self.problems(first, second)
        self.assertEqual(len(problems), 2, problems)
        for problem in problems:
            self.assertIn("CherryPreview-Probe", problem)
            self.assertIn("more than once", problem)
        self.assertEqual(self.run_tool(first, second).returncode, 1)

    def test_one_outside_template_given_twice_passes(self):
        probe = {"Resources": {}, "Outputs": {"P": {"Value": "x", "Export": {"Name": "CherryPreview-Probe"}}}}
        first = self.write("elsewhere/a.json", probe)
        self.assertEqual(self.problems(first), [])
        self.assertEqual(self.problems(first, first), [])

    def test_import_through_a_constant_sub_of_an_unknown_export_fails(self):
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {
            "Fn::ImportValue": {"Fn::Sub": "CherryPreview-Nobody"}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::ImportValue", "CherryPreview-Nobody")

    def test_computed_import_fails(self):
        template = valid_template()
        template["Resources"]["Queue"]["Properties"]["QueueName"] = {
            "Fn::ImportValue": {"Fn::Sub": "${Name}-Table"}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Fn::ImportValue", "literal")

    def test_broken_ref_in_rules_fails(self):
        template = valid_template()
        template["Rules"] = {"NameSet": {"Assertions": [
            {"Assert": {"Fn::Not": [{"Fn::Equals": [{"Ref": "Nmae"}, ""]}]}}]}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Ref", "Nmae", "Rules.NameSet")
        self.assertEqual(self.run_tool(path).returncode, 1)

    def test_ref_to_a_resource_in_rules_fails(self):
        template = valid_template()
        template["Rules"] = {"NameSet": {"Assertions": [
            {"Assert": {"Fn::Not": [{"Fn::Equals": [{"Ref": "Table"}, ""]}]}}]}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Ref", "Table", "Rules.NameSet")

    def test_valid_rules_pass(self):
        template = valid_template()
        template["Rules"] = {"NameSet": {"Assertions": [
            {"Assert": {"Fn::Not": [{"Fn::Equals": [{"Ref": "Name"}, ""]}]}}]}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertEqual(self.problems(path), [])

    def test_non_standard_json_constants_fail(self):
        for constant in ("NaN", "Infinity", "-Infinity"):
            with self.subTest(constant=constant):
                path = self.write("kits/test-link/bad.json",
                                  '{"Resources": {"Q": {"Type": "AWS::SQS::Queue", '
                                  '"Properties": {"DelaySeconds": %s}}}}' % constant)
                self.assertOneProblem(self.problems(path), "not valid JSON", constant)
                result = self.run_tool(path)
                self.assertEqual(result.returncode, 1)
                self.assertNotIn("Traceback", result.stderr)

    def test_malformed_depends_on_fails_with_a_sentence(self):
        for depends in (None, 3, {"Table": True}, ["Table", None], [["Table"]]):
            with self.subTest(depends=depends):
                template = valid_template()
                template["Resources"]["Queue"]["DependsOn"] = depends
                path = self.write("kits/test-link/shared-x.json", template)
                self.assertOneProblem(self.problems(path), "Resources.Queue.DependsOn")
                result = self.run_tool(path)
                self.assertEqual(result.returncode, 1)
                self.assertNotIn("Traceback", result.stderr)

    def test_retain_fails(self):
        template = valid_template()
        template["Resources"]["Table"]["DeletionPolicy"] = "Retain"
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "DeletionPolicy", "Retain", "Table")
        self.assertEqual(self.run_tool(path).returncode, 1)

    def test_retain_except_on_create_fails(self):
        template = valid_template()
        template["Resources"]["Table"]["DeletionPolicy"] = "RetainExceptOnCreate"
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "DeletionPolicy")

    def test_non_aws_type_fails(self):
        template = valid_template()
        template["Resources"]["Custom"] = {"Type": "Custom::Thing", "Properties": {"ServiceToken": "x"}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Custom::Thing", "AWS::")

    def test_export_without_prefix_fails(self):
        template = valid_template()
        template["Outputs"]["TableName"]["Export"]["Name"] = "Preview-TestTable"
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "Preview-TestTable", "CherryPreview-")

    def test_export_repeated_in_one_template_fails(self):
        template = valid_template()
        template["Outputs"]["Again"] = {"Value": "x", "Export": {"Name": "CherryPreview-TestTable"}}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertOneProblem(self.problems(path), "CherryPreview-TestTable", "more than once")

    def test_export_repeated_across_templates_fails(self):
        self.write("kits/test-link/shared-a.json", valid_template())
        path = self.write("samples/test-link-app/infra/template.json", valid_template())
        self.assertOneProblem(self.problems(path), "CherryPreview-TestTable", "more than once")

    def test_each_problem_is_reported(self):
        template = valid_template()
        template["Resources"]["Table"]["DeletionPolicy"] = "Retain"
        template["Outputs"]["TableName"]["Value"] = {"Ref": "Tabel"}
        path = self.write("kits/test-link/shared-x.json", template)
        self.assertEqual(len(self.problems(path)), 2)

    def test_no_arguments_is_a_usage_error(self):
        result = self.run_tool()
        self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
    unittest.main()
