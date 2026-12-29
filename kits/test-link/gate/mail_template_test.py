"""Reads shared-edge.json and checks the e-mail side of the stack: the gate Lambda, SES identities, the inbox MX,
the receipt rule into the inbox bucket, that bucket's policy and the three new exports.

Run from this folder: python3 -m unittest -v mail_template_test
"""

import json
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
TEMPLATE = json.loads((HERE.parent / "shared-edge.json").read_text(encoding="utf-8"))
RESOURCES = TEMPLATE["Resources"]

CACHING_DISABLED = "4135ea2d-6df8-44a3-9df3-4b5a84be39ad"
ALL_VIEWER_EXCEPT_HOST = "b689b0a8-53d0-40ab-baf2-68738e2966ac"


def of_type(kind):
    return {name: r for name, r in RESOURCES.items() if r["Type"] == kind}


def only(kind):
    found = of_type(kind)
    assert len(found) == 1, f"expected one {kind}, found {sorted(found)}"
    return next(iter(found.items()))


def records(kind):
    return [r["Properties"] for r in of_type("AWS::Route53::RecordSet").values() if r["Properties"]["Type"] == kind]


def exports():
    return {o["Export"]["Name"]: o["Value"] for o in TEMPLATE["Outputs"].values() if "Export" in o}


def statements(policy_document):
    found = policy_document["Statement"]
    return found if isinstance(found, list) else [found]


def as_list(value):
    return value if isinstance(value, list) else [value]


class InboxTests(unittest.TestCase):
    def test_mx_of_the_inbox_points_to_ses_inbound(self):
        mx = records("MX")
        self.assertEqual(len(mx), 1)
        self.assertEqual(mx[0]["Name"], {"Fn::Sub": "inbox.${PreviewDomain}"})
        self.assertEqual(mx[0]["ResourceRecords"], [{"Fn::Sub": "10 inbound-smtp.${AWS::Region}.amazonaws.com"}])
        self.assertEqual(mx[0]["HostedZoneId"], {"Ref": "HostedZoneId"})
        self.assertIn("TTL", mx[0])

    def test_receipt_rule_set_is_cherry_preview(self):
        name, rule_set = only("AWS::SES::ReceiptRuleSet")
        self.assertEqual(rule_set["Properties"]["RuleSetName"], "cherry-preview")

    def test_rule_sends_the_inbox_recipient_to_the_inbox_bucket(self):
        set_name, _ = only("AWS::SES::ReceiptRuleSet")
        bucket_name, _ = only("AWS::S3::Bucket")
        _, rule = only("AWS::SES::ReceiptRule")
        props = rule["Properties"]
        self.assertEqual(props["RuleSetName"], {"Ref": set_name})
        self.assertTrue(props["Rule"]["Enabled"])
        self.assertEqual(props["Rule"]["Recipients"], [{"Fn::Sub": "inbox.${PreviewDomain}"}])
        actions = props["Rule"]["Actions"]
        self.assertEqual(len(actions), 1)
        self.assertEqual(actions[0]["S3Action"]["BucketName"], {"Ref": bucket_name})
        # SES checks that it may write before it saves the rule, so the policy must exist first.
        policy_name, _ = only("AWS::S3::BucketPolicy")
        self.assertIn(policy_name, as_list(rule.get("DependsOn", [])))

    def test_inbox_bucket_keeps_mail_one_day_and_is_private(self):
        _, bucket = only("AWS::S3::Bucket")
        props = bucket["Properties"]
        rules = props["LifecycleConfiguration"]["Rules"]
        self.assertEqual(len(rules), 1)
        self.assertEqual(rules[0]["Status"], "Enabled")
        self.assertEqual(rules[0]["ExpirationInDays"], 1)
        self.assertEqual(props["PublicAccessBlockConfiguration"], {
            "BlockPublicAcls": True, "BlockPublicPolicy": True, "IgnorePublicAcls": True, "RestrictPublicBuckets": True,
        })

    def test_bucket_policy_only_lets_ses_of_this_account_write(self):
        bucket_name, _ = only("AWS::S3::Bucket")
        _, policy = only("AWS::S3::BucketPolicy")
        props = policy["Properties"]
        self.assertEqual(props["Bucket"], {"Ref": bucket_name})
        found = statements(props["PolicyDocument"])
        allows = [s for s in found if s["Effect"] == "Allow"]
        self.assertEqual(len(allows), 1)
        allow = allows[0]
        self.assertEqual(allow["Principal"], {"Service": "ses.amazonaws.com"})
        self.assertEqual(as_list(allow["Action"]), ["s3:PutObject"])
        self.assertEqual(as_list(allow["Resource"]), [{"Fn::Sub": "arn:${AWS::Partition}:s3:::${" + bucket_name + "}/*"}])
        condition = allow["Condition"]
        self.assertEqual(condition["StringEquals"]["AWS:SourceAccount"], {"Ref": "AWS::AccountId"})
        self.assertEqual(condition["ArnLike"]["AWS:SourceArn"], {"Fn::Sub": (
            "arn:${AWS::Partition}:ses:${AWS::Region}:${AWS::AccountId}:receipt-rule-set/cherry-preview:receipt-rule/*")})

    def test_bucket_has_no_retain(self):
        for name, resource in of_type("AWS::S3::Bucket").items():
            self.assertNotIn("DeletionPolicy", resource, name)


class SesIdentityTests(unittest.TestCase):
    def identities(self):
        return {json.dumps(r["Properties"]["EmailIdentity"]): (name, r) for name, r in
                of_type("AWS::SES::EmailIdentity").items()}

    def test_identities_for_the_domain_and_the_inbox(self):
        found = self.identities()
        self.assertEqual(set(found), {json.dumps({"Ref": "PreviewDomain"}),
                                      json.dumps({"Fn::Sub": "inbox.${PreviewDomain}"})})

    def test_each_identity_publishes_its_three_dkim_records(self):
        cnames = records("CNAME")
        for name, _ in self.identities().values():
            for n in (1, 2, 3):
                self.assertIn({
                    "HostedZoneId": {"Ref": "HostedZoneId"},
                    "Name": {"Fn::GetAtt": [name, f"DkimDNSTokenName{n}"]},
                    "Type": "CNAME",
                    "TTL": "1800",
                    "ResourceRecords": [{"Fn::GetAtt": [name, f"DkimDNSTokenValue{n}"]}],
                }, cnames, f"{name} DKIM {n}")


class GateTests(unittest.TestCase):
    def gate(self):
        return only("AWS::Lambda::Function")

    def test_gate_runs_python_312_from_the_kit_bucket(self):
        _, function = self.gate()
        props = function["Properties"]
        self.assertEqual(props["Runtime"], "python3.12")
        self.assertEqual(props["Handler"], "handler.handler")
        self.assertEqual(props["Code"], {"S3Bucket": {"Ref": "KitBucket"}, "S3Key": {"Ref": "GateCodeKey"}})
        self.assertIn("GateCodeKey", TEMPLATE["Parameters"])

    def test_gate_sends_from_no_reply_of_the_preview_domain(self):
        _, function = self.gate()
        variables = function["Properties"]["Environment"]["Variables"]
        self.assertEqual(variables["SENDER"], {"Fn::Sub": "no-reply@${PreviewDomain}"})
        for key in ("ACCESS_TABLE", "KVS_ARN", "SECRET_ARN"):
            self.assertIn(key, variables)

    def test_send_permission_is_limited_to_the_preview_domain_identity(self):
        _, function = self.gate()
        role_name = function["Properties"]["Role"]["Fn::GetAtt"][0]
        role = RESOURCES[role_name]
        sends = [s for p in role["Properties"]["Policies"] for s in statements(p["PolicyDocument"])
                 if any(a.startswith("ses:") for a in as_list(s["Action"]))]
        self.assertEqual(len(sends), 1)
        self.assertEqual(sorted(as_list(sends[0]["Action"])), ["ses:SendEmail", "ses:SendRawEmail"])
        domain_identity = [n for n, r in of_type("AWS::SES::EmailIdentity").items()
                           if r["Properties"]["EmailIdentity"] == {"Ref": "PreviewDomain"}][0]
        self.assertEqual(as_list(sends[0]["Resource"]), [{"Fn::Sub": (
            "arn:${AWS::Partition}:ses:${AWS::Region}:${AWS::AccountId}:identity/${PreviewDomain}")}])
        self.assertTrue(domain_identity)

    def test_gate_hands_code_requests_to_itself_asynchronously(self):
        # F1: the POST answers after the same handoff for every address; the lookup and SES run in an async
        # self-invoke. One attempt only, so a failed send never mails a second code.
        gate_name, function = self.gate()
        name = {"Fn::Sub": "${AWS::StackName}-gate"}
        self.assertEqual(function["Properties"]["FunctionName"], name)
        role = RESOURCES[function["Properties"]["Role"]["Fn::GetAtt"][0]]
        invokes = [s for p in role["Properties"]["Policies"] for s in statements(p["PolicyDocument"])
                   if "lambda:InvokeFunction" in as_list(s["Action"])]
        self.assertEqual(len(invokes), 1)
        self.assertEqual(as_list(invokes[0]["Resource"]), [{"Fn::Sub": (
            "arn:${AWS::Partition}:lambda:${AWS::Region}:${AWS::AccountId}:function:${AWS::StackName}-gate")}])
        _, config = only("AWS::Lambda::EventInvokeConfig")
        props = config["Properties"]
        self.assertEqual(props["FunctionName"], {"Ref": gate_name})
        self.assertEqual(props["Qualifier"], "$LATEST")
        self.assertEqual(props["MaximumRetryAttempts"], 0)
        self.assertLessEqual(props["MaximumEventAgeInSeconds"], 300)
        # The gate drops tasks older than its own limit, which must cover Lambda's.
        import sys
        sys.path.insert(0, str(HERE))
        import handler
        self.assertGreaterEqual(handler.MAX_TASK_AGE, props["MaximumEventAgeInSeconds"])

    def test_function_url_uses_iam_behind_cloudfront_oac(self):
        gate_name, _ = self.gate()
        _, url = only("AWS::Lambda::Url")
        self.assertEqual(url["Properties"]["AuthType"], "AWS_IAM")
        self.assertEqual(url["Properties"]["TargetFunctionArn"], {"Fn::GetAtt": [gate_name, "Arn"]})
        oac_name, oac = only("AWS::CloudFront::OriginAccessControl")
        config = oac["Properties"]["OriginAccessControlConfig"]
        self.assertEqual(config["OriginAccessControlOriginType"], "lambda")
        self.assertEqual(config["SigningBehavior"], "always")
        self.assertEqual(config["SigningProtocol"], "sigv4")
        permissions = [p["Properties"] for p in of_type("AWS::Lambda::Permission").values()]
        self.assertTrue(permissions)
        for props in permissions:
            self.assertEqual(props["Principal"], "cloudfront.amazonaws.com")
            self.assertEqual(props["SourceArn"], {"Fn::Sub": (
                "arn:${AWS::Partition}:cloudfront::${AWS::AccountId}:distribution/${Distribution}")})
        self.assertIn("lambda:InvokeFunctionUrl", [p["Action"] for p in permissions])

    def test_cherry_behavior_goes_to_the_gate_without_cache(self):
        _, oac = only("AWS::CloudFront::OriginAccessControl")
        config = only("AWS::CloudFront::Distribution")[1]["Properties"]["DistributionConfig"]
        origins = {o["Id"]: o for o in config["Origins"]}
        behaviors = [b for b in config.get("CacheBehaviors", []) if b["PathPattern"] == "/_cherry/*"]
        self.assertEqual(len(behaviors), 1)
        behavior = behaviors[0]
        origin = origins[behavior["TargetOriginId"]]
        self.assertEqual(origin["OriginAccessControlId"], {"Fn::GetAtt": [only("AWS::CloudFront::OriginAccessControl")[0], "Id"]})
        _, url = only("AWS::Lambda::Url")
        url_name = only("AWS::Lambda::Url")[0]
        self.assertIn(json.dumps({"Fn::GetAtt": [url_name, "FunctionUrl"]}), json.dumps(origin["DomainName"]))
        self.assertEqual(behavior["CachePolicyId"], CACHING_DISABLED)
        # A function URL refuses a Host that is not its own.
        self.assertEqual(behavior["OriginRequestPolicyId"], ALL_VIEWER_EXCEPT_HOST)
        self.assertIn("POST", behavior["AllowedMethods"])
        # The viewer function still runs first: 404 for unknown ids, and it hands the id to the gate.
        default = config["DefaultCacheBehavior"]
        self.assertEqual(behavior["FunctionAssociations"], default["FunctionAssociations"])
        self.assertEqual(behavior["ResponseHeadersPolicyId"], default["ResponseHeadersPolicyId"])

    def test_hmac_secret_is_generated(self):
        _, secret = only("AWS::SecretsManager::Secret")
        generate = secret["Properties"]["GenerateSecretString"]
        self.assertGreaterEqual(generate["PasswordLength"], 32)
        self.assertTrue(generate["ExcludePunctuation"])
        self.assertNotIn("SecretString", secret["Properties"])


class ExportTests(unittest.TestCase):
    def test_three_new_exports(self):
        found = exports()
        bucket_name, _ = only("AWS::S3::Bucket")
        gate_name, _ = only("AWS::Lambda::Function")
        set_name, _ = only("AWS::SES::ReceiptRuleSet")
        self.assertEqual(found["CherryPreview-InboxBucket"], {"Ref": bucket_name})
        self.assertEqual(found["CherryPreview-GateFunctionName"], {"Ref": gate_name})
        self.assertEqual(found["CherryPreview-ReceiptRuleSet"], {"Ref": set_name})


if __name__ == "__main__":
    unittest.main()
