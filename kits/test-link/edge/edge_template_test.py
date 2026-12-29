"""Reads shared-edge.json and checks the promises of the cherry-preview-edge stack.

Run from this folder: python3 -m unittest -v edge_template_test
"""

import json
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TEMPLATE = json.loads((HERE.parent / "shared-edge.json").read_text(encoding="utf-8"))
RESOURCES = TEMPLATE["Resources"]

CONTRACT = {
    "CherryPreview-VpcId", "CherryPreview-PublicSubnetIds", "CherryPreview-AppSecurityGroupId",
    "CherryPreview-AlbListenerArn", "CherryPreview-Domain", "CherryPreview-AccessKvsArn",
    "CherryPreview-AccessTableName", "CherryPreview-DistributionId",
    # CF-624: the e-mail gate and its inbox.
    "CherryPreview-InboxBucket", "CherryPreview-GateFunctionName", "CherryPreview-ReceiptRuleSet",
}


def of_type(kind):
    return {name: r for name, r in RESOURCES.items() if r["Type"] == kind}


def only(kind):
    found = of_type(kind)
    assert len(found) == 1, f"expected one {kind}, found {sorted(found)}"
    return next(iter(found.items()))


def distribution_config():
    return only("AWS::CloudFront::Distribution")[1]["Properties"]["DistributionConfig"]


class EdgeTemplateTests(unittest.TestCase):
    def test_description_says_deploy_in_us_east_1(self):
        self.assertIn("Deploy in us-east-1", TEMPLATE["Description"])

    def test_resources_name_no_fixed_region(self):
        # The region comes from AWS::Region; only the prefix-list mapping is keyed by it.
        self.assertNotIn("us-east-1", json.dumps(RESOURCES))

    def test_parameters(self):
        self.assertEqual(set(TEMPLATE["Parameters"]), {"PreviewDomain", "HostedZoneId", "KitBucket", "GateCodeKey"})

    def test_noindex_header_is_on_every_response(self):
        name, policy = only("AWS::CloudFront::ResponseHeadersPolicy")
        headers = policy["Properties"]["ResponseHeadersPolicyConfig"]["CustomHeadersConfig"]["Items"]
        self.assertIn({"Header": "X-Robots-Tag", "Value": "noindex", "Override": True}, headers)
        behavior = distribution_config()["DefaultCacheBehavior"]
        self.assertEqual(behavior["ResponseHeadersPolicyId"], {"Ref": name})
        for extra in distribution_config().get("CacheBehaviors", []):
            self.assertEqual(extra["ResponseHeadersPolicyId"], {"Ref": name}, extra["PathPattern"])

    def test_alb_default_action_is_a_fixed_404(self):
        _, listener = only("AWS::ElasticLoadBalancingV2::Listener")
        props = listener["Properties"]
        self.assertEqual(props["Protocol"], "HTTPS")
        self.assertEqual(len(props["DefaultActions"]), 1)
        action = props["DefaultActions"][0]
        self.assertEqual(action["Type"], "fixed-response")
        self.assertEqual(action["FixedResponseConfig"]["StatusCode"], "404")

    def test_cloudfront_has_no_access_logging(self):
        self.assertNotIn("Logging", distribution_config())

    def test_alb_has_no_access_logs(self):
        _, alb = only("AWS::ElasticLoadBalancingV2::LoadBalancer")
        for attribute in alb["Properties"].get("LoadBalancerAttributes", []):
            self.assertFalse(attribute["Key"].startswith("access_logs") and attribute["Value"] == "true")

    def test_alb_waits_for_the_internet_gateway(self):
        _, alb = only("AWS::ElasticLoadBalancingV2::LoadBalancer")
        depends = alb.get("DependsOn", [])
        self.assertIn("GatewayAttachment", [depends] if isinstance(depends, str) else depends)

    def test_no_nat(self):
        self.assertEqual(of_type("AWS::EC2::NatGateway"), {})
        for route in of_type("AWS::EC2::Route").values():
            self.assertNotIn("NatGatewayId", route["Properties"])
            self.assertIn("GatewayId", route["Properties"])

    def test_two_public_subnets(self):
        subnets = of_type("AWS::EC2::Subnet")
        self.assertEqual(len(subnets), 2)
        for subnet in subnets.values():
            self.assertTrue(subnet["Properties"]["MapPublicIpOnLaunch"])

    def test_app_security_group_accepts_only_the_alb(self):
        rules = RESOURCES["AppSecurityGroup"]["Properties"]["SecurityGroupIngress"]
        for rule in rules:
            self.assertEqual(set(rule) & {"CidrIp", "CidrIpv6", "SourcePrefixListId"}, set())
            self.assertEqual(rule["SourceSecurityGroupId"], {"Fn::GetAtt": ["AlbSecurityGroup", "GroupId"]})

    def test_exports_are_exactly_the_contract(self):
        names = [o["Export"]["Name"] for o in TEMPLATE["Outputs"].values() if "Export" in o]
        self.assertEqual(len(names), len(CONTRACT))
        self.assertEqual(set(names), CONTRACT)

    def test_wildcard_alias_certificate_and_records(self):
        _, cert = only("AWS::CertificateManager::Certificate")
        self.assertEqual(cert["Properties"]["DomainName"], {"Fn::Sub": "*.${PreviewDomain}"})
        self.assertEqual(cert["Properties"]["ValidationMethod"], "DNS")
        self.assertEqual(distribution_config()["Aliases"], [{"Fn::Sub": "*.${PreviewDomain}"}])
        names = {json.dumps(r["Properties"]["Name"]) for r in of_type("AWS::Route53::RecordSet").values()}
        self.assertIn(json.dumps({"Fn::Sub": "*.${PreviewDomain}"}), names)
        self.assertIn(json.dumps({"Fn::Sub": "origin.${PreviewDomain}"}), names)

    def test_origin_forwards_the_host(self):
        config = distribution_config()
        self.assertEqual(config["Origins"][0]["DomainName"], {"Fn::Sub": "origin.${PreviewDomain}"})
        # Managed policy AllViewer forwards every viewer header, Host included.
        self.assertEqual(config["DefaultCacheBehavior"]["OriginRequestPolicyId"], "216adef6-5c7f-47e4-b989-5492eafa07d3")

    def test_viewer_function_is_viewer_js_with_the_kvs(self):
        name, function = only("AWS::CloudFront::Function")
        props = function["Properties"]
        self.assertEqual(props["FunctionCode"], (HERE / "viewer.js").read_text(encoding="utf-8"),
                         "shared-edge.json FunctionCode is out of date with edge/viewer.js")
        self.assertEqual(props["FunctionConfig"]["Runtime"], "cloudfront-js-2.0")
        kvs_name, _ = only("AWS::CloudFront::KeyValueStore")
        self.assertEqual(props["FunctionConfig"]["KeyValueStoreAssociations"],
                         [{"KeyValueStoreARN": {"Fn::GetAtt": [kvs_name, "Arn"]}}])
        associations = distribution_config()["DefaultCacheBehavior"]["FunctionAssociations"]
        self.assertEqual(associations, [{"EventType": "viewer-request", "FunctionARN": {"Fn::GetAtt": [name, "FunctionARN"]}}])

    def test_access_table_key_and_ttl(self):
        _, table = only("AWS::DynamoDB::Table")
        props = table["Properties"]
        self.assertEqual(props["KeySchema"], [{"AttributeName": "id", "KeyType": "HASH"}])
        self.assertEqual(props["TimeToLiveSpecification"], {"AttributeName": "exp", "Enabled": True})

    def test_nothing_is_retained(self):
        for name, resource in RESOURCES.items():
            self.assertNotIn("DeletionPolicy", resource, name)


if __name__ == "__main__":
    unittest.main()
