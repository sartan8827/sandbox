# aws_inventory.py
import csv
import json
import boto3
from botocore.exceptions import ClientError

QUERY = (
    "SELECT accountId, awsRegion, resourceType, resourceId, resourceName, "
    "arn, resourceCreationTime, configurationItemCaptureTime"
)
FIELDS = ["accountId", "awsRegion", "resourceType", "resourceId", "resourceName",
          "arn", "resourceCreationTime", "configurationItemCaptureTime"]

session = boto3.Session()
regions = [r["RegionName"] for r in
           session.client("ec2", region_name="ap-northeast-1").describe_regions()["Regions"]]

# Excelで文字化けしないよう utf-8-sig
with open("aws_resources.csv", "w", newline="", encoding="utf-8-sig") as f:
    writer = csv.DictWriter(f, fieldnames=FIELDS)
    writer.writeheader()
    for region in regions:
        client = session.client("config", region_name=region)
        token = None
        try:
            while True:
                kwargs = {"Expression": QUERY, "Limit": 100}
                if token:
                    kwargs["NextToken"] = token
                resp = client.select_resource_config(**kwargs)
                for row in resp["Results"]:
                    item = json.loads(row)
                    writer.writerow({k: item.get(k, "") for k in FIELDS})
                token = resp.get("NextToken")
                if not token:
                    break
            print(f"[OK] {region}")
        except ClientError as e:
            print(f"[SKIP] {region}: {e.response['Error']['Code']}")