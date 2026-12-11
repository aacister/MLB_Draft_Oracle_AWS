"""Start/Stop the app: RDS on/off, site bucket open/closed, API throttle high/low.

Replaces the old StartDraft/StopDraft functions. Differences: names come from
environment variables, and the API step uses apigatewayv2 (the old code used the
REST API client against an HTTP API id, so that step always failed).
No database cleanup is performed.
"""
import json
import os

import boto3

rds = boto3.client("rds")
apigw = boto3.client("apigatewayv2")
s3 = boto3.client("s3")

DB = os.environ["RDS_INSTANCE_ID"]
API_ID = os.environ["API_ID"]
BUCKET = os.environ["SITE_BUCKET"]


def _rds(action):
    try:
        if action == "start":
            rds.start_db_instance(DBInstanceIdentifier=DB)
            return "STARTING"
        rds.stop_db_instance(DBInstanceIdentifier=DB)
        return "STOPPING"
    except rds.exceptions.InvalidDBInstanceStateFault as e:
        return "NO-OP: " + str(e)[:150]
    except Exception as e:  # keep going so the other steps still run
        return "ERROR: " + str(e)[:200]


def _throttle(rate, burst):
    try:
        apigw.update_stage(
            ApiId=API_ID,
            StageName="$default",
            DefaultRouteSettings={
                "ThrottlingRateLimit": rate,
                "ThrottlingBurstLimit": burst,
            },
        )
        return f"rate={rate} burst={burst}"
    except Exception as e:
        return "ERROR: " + str(e)[:200]


def _bucket(effect):
    policy = {
        "Version": "2012-10-17",
        "Statement": [{
            "Sid": "PublicReadGetObject" if effect == "Allow" else "DenyAllAccess",
            "Effect": effect,
            "Principal": "*",
            "Action": "s3:GetObject",
            "Resource": f"arn:aws:s3:::{BUCKET}/*",
        }],
    }
    try:
        s3.put_bucket_policy(Bucket=BUCKET, Policy=json.dumps(policy))
        return effect
    except Exception as e:
        return "ERROR: " + str(e)[:200]


def _result(action, results):
    print(json.dumps({"action": action, "results": results}))
    return {"statusCode": 200, "body": json.dumps({"action": action, "results": results})}


def start(event, context):
    return _result("START", {
        "rds": _rds("start"),
        "api": _throttle(100, 200),
        "bucket": _bucket("Allow"),
    })


def stop(event, context):
    return _result("STOP", {
        "rds": _rds("stop"),
        "api": _throttle(1, 1),
        "bucket": _bucket("Deny"),
    })
